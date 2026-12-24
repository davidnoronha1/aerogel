//! Work that native code schedules on a poll loop, so that it needs no threads,
//! locks or queues of its own. An app's loop has one (`App.tasks()`), and
//! `worker()` is a second, on a thread aerogel runs, for work that takes a while.
//!
//! A source waits for descriptors and deadlines. `post`, `postOnce` and
//! `postWith` hand the loop one call. All of it works from any thread. Nothing
//! on the app's loop may wait for long, because it also serves its pages.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const PollFd = platform.event.PollFd;

/// The most descriptors one source may wait on.
pub const max_source_fds = 8;

/// Something the loop runs when its descriptors are ready or its time has come.
/// Built from a pointer with `deadline()` (in `now()`'s milliseconds, or null),
/// `step(fds, now_ms)`, and, to wait on descriptors, `pollfds()` returning an
/// array of at most `max_source_fds`. A negative descriptor is ignored.
pub const Source = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        pollfds: *const fn (ctx: *anyopaque, out: *[max_source_fds]PollFd) usize,
        deadline: *const fn (ctx: *anyopaque) ?i64,
        step: *const fn (ctx: *anyopaque, fds: []const PollFd, now_ms: i64) void,
    };

    pub fn init(pointer: anytype) Source {
        const T = @typeInfo(@TypeOf(pointer)).pointer.child;
        const Adapter = struct {
            fn pollfds(ctx: *anyopaque, out: *[max_source_fds]PollFd) usize {
                if (!@hasDecl(T, "pollfds")) return 0;
                const self: *T = @ptrCast(@alignCast(ctx));
                const fds = self.pollfds();
                comptime std.debug.assert(fds.len <= max_source_fds);
                @memcpy(out[0..fds.len], &fds);
                return fds.len;
            }
            fn deadline(ctx: *anyopaque) ?i64 {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.deadline();
            }
            fn step(ctx: *anyopaque, fds: []const PollFd, now_ms: i64) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.step(fds, now_ms);
            }
            const vtable: VTable = .{ .pollfds = pollfds, .deadline = deadline, .step = step };
        };
        return .{ .ctx = pointer, .vtable = &Adapter.vtable };
    }
};

const Entry = struct {
    source: Source,
    /// Where its descriptors are in the list `append` filled; null if it was
    /// added since.
    fds: ?struct { start: usize, len: usize } = null,
};

const Posted = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, value: ?*const anyopaque) void,
    /// Holds what `value` points to.
    arena: std.heap.ArenaAllocator.State = .{},
    value: ?*const anyopaque = null,
    /// In `now()`'s milliseconds.
    at: i64 = 0,
};

pub const Tasks = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    wake: platform.event.WakeSignal,
    /// Held while sources are looked at or run, by the thread `owner`.
    busy: std.Io.Mutex = .init,
    owner: std.atomic.Value(std.Thread.Id) = .init(no_thread),
    sources: std.ArrayList(Entry) = .empty,
    /// Guards `posted` and `second`, and is only ever held briefly.
    mutex: std.Io.Mutex = .init,
    posted: std.ArrayList(Posted) = .empty,
    second: ?*Tasks = null,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const no_thread = std.math.maxInt(std.Thread.Id);

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Tasks {
        return .{ .allocator = allocator, .io = io, .wake = try .init() };
    }

    /// What is still posted is dropped.
    pub fn deinit(self: *Tasks) void {
        // First: it may still post here.
        if (self.second) |second| {
            second.deinit();
            self.allocator.destroy(second);
        }
        self.stop();
        for (self.posted.items) |call| self.drop(call);
        self.posted.deinit(self.allocator);
        self.sources.deinit(self.allocator);
        self.wake.deinit();
    }

    /// The loop for work that takes a while, on one thread shared by everything
    /// that uses this loop. Started when first asked for, and ended by `deinit`.
    pub fn worker(self: *Tasks) !*Tasks {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.second) |second| return second;
        const second = try self.allocator.create(Tasks);
        errdefer self.allocator.destroy(second);
        second.* = try .init(self.allocator, self.io);
        errdefer second.deinit();
        try second.start();
        self.second = second;
        return second;
    }

    /// Call `run(ctx)` on the loop, soon.
    pub fn post(self: *Tasks, ctx: anytype, comptime run: fn (@TypeOf(ctx)) void) !void {
        try self.queue(.{ .ctx = ctx, .run = Plain(@TypeOf(ctx), run).call }, false);
    }

    /// Call `run(ctx)` on the loop in `delay_ms`, once for all the times this is
    /// asked for until then.
    pub fn postOnce(self: *Tasks, ctx: anytype, comptime run: fn (@TypeOf(ctx)) void, delay_ms: u32) !void {
        try self.queue(.{ .ctx = ctx, .run = Plain(@TypeOf(ctx), run).call, .at = self.now() + delay_ms }, true);
    }

    /// Call `run(ctx, value)` on the loop, soon, with a copy of `value`. If it is
    /// a struct, its strings are copied too. They last until `run` returns.
    pub fn postWith(self: *Tasks, ctx: anytype, comptime run: anytype, value: @typeInfo(@TypeOf(run)).@"fn".param_types[1].?) !void {
        const Value = @TypeOf(value);
        const Adapter = struct {
            fn call(erased: *anyopaque, copy: ?*const anyopaque) void {
                run(@ptrCast(@alignCast(erased)), @as(*const Value, @ptrCast(@alignCast(copy.?))).*);
            }
        };
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const copy = try arena.allocator().create(Value);
        copy.* = value;
        if (@typeInfo(Value) == .@"struct") {
            inline for (comptime std.meta.fieldNames(Value)) |name| {
                if (@FieldType(Value, name) == []const u8) {
                    @field(copy, name) = try arena.allocator().dupe(u8, @field(value, name));
                }
            }
        }
        try self.queue(.{ .ctx = ctx, .run = Adapter.call, .arena = arena.state, .value = copy }, false);
    }

    fn Plain(Ctx: type, comptime run: fn (Ctx) void) type {
        return struct {
            fn call(erased: *anyopaque, _: ?*const anyopaque) void {
                run(@ptrCast(@alignCast(erased)));
            }
        };
    }

    fn queue(self: *Tasks, call: Posted, once: bool) !void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (once) for (self.posted.items) |other| {
                if (other.ctx == call.ctx and other.run == call.run) return;
            };
            try self.posted.append(self.allocator, call);
        }
        self.wake.signal();
    }

    fn drop(self: *Tasks, call: Posted) void {
        call.arena.promote(self.allocator).deinit();
    }

    /// Returns false if this thread is already at it, further up the stack.
    fn enter(self: *Tasks) bool {
        const id = std.Thread.getCurrentId();
        if (self.owner.load(.monotonic) == id) return false;
        self.busy.lockUncancelable(self.io);
        self.owner.store(id, .monotonic);
        return true;
    }

    fn leave(self: *Tasks, entered: bool) void {
        if (!entered) return;
        self.owner.store(no_thread, .monotonic);
        self.busy.unlock(self.io);
    }

    pub fn add(self: *Tasks, source: Source) !void {
        const entered = self.enter();
        defer self.leave(entered);
        try self.sources.append(self.allocator, .{ .source = source });
        self.wake.signal();
    }

    /// Forget the source built from `ctx`, and what was posted for it. Nothing of
    /// it is running any more once this returns, unless it is what calls this.
    /// Not from inside a source's `step`.
    pub fn remove(self: *Tasks, ctx: *anyopaque) void {
        // Before waiting, so that none of it begins meanwhile.
        self.dropPosted(ctx);
        const entered = self.enter();
        defer self.leave(entered);
        var i: usize = self.sources.items.len;
        while (i > 0) {
            i -= 1;
            if (self.sources.items[i].source.ctx == ctx) _ = self.sources.orderedRemove(i);
        }
        // What was running may have posted more.
        self.dropPosted(ctx);
    }

    fn dropPosted(self: *Tasks, ctx: *anyopaque) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = self.posted.items.len;
        while (i > 0) {
            i -= 1;
            if (self.posted.items[i].ctx == ctx) self.drop(self.posted.orderedRemove(i));
        }
    }

    /// The clock deadlines are given in.
    pub fn now(self: *const Tasks) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    /// For the loop: add what to wait for to `fds`.
    pub fn append(self: *Tasks, fds: *std.ArrayList(PollFd)) !void {
        const entered = self.enter();
        defer self.leave(entered);
        const first = fds.items.len;
        try fds.append(self.allocator, platform.event.pollFd(self.wake.pollHandle(), platform.event.POLL.IN));
        for (self.sources.items) |*entry| {
            var own: [max_source_fds]PollFd = undefined;
            const len = entry.source.vtable.pollfds(entry.source.ctx, &own);
            entry.fds = .{ .start = fds.items.len - first, .len = len };
            try fds.appendSlice(self.allocator, own[0..len]);
        }
    }

    /// For the loop: how long it may sleep, no longer than `max` (-1: forever).
    pub fn timeout(self: *Tasks, max: i32) i32 {
        var earliest: i64 = std.math.maxInt(i64);
        {
            const entered = self.enter();
            defer self.leave(entered);
            for (self.sources.items) |entry| {
                earliest = @min(earliest, entry.source.vtable.deadline(entry.source.ctx) orelse continue);
            }
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.posted.items) |call| earliest = @min(earliest, call.at);
        }
        if (earliest == std.math.maxInt(i64)) return max;
        const left: i32 = @intCast(std.math.clamp(earliest -| self.now(), 0, std.math.maxInt(i32)));
        return if (max < 0) left else @min(max, left);
    }

    /// For the loop: run what is due. `fds` is what `append` added, after polling.
    pub fn dispatch(self: *Tasks, fds: []const PollFd) void {
        if (fds[0].revents != 0) self.wake.drain();
        const at = self.now();
        const entered = self.enter();
        defer self.leave(entered);
        // By index: a step may add a source.
        var i: usize = 0;
        while (i < self.sources.items.len) : (i += 1) {
            const entry = self.sources.items[i];
            const own = entry.fds orelse continue;
            entry.source.vtable.step(entry.source.ctx, fds[own.start..][0..own.len], at);
        }
        // Last: a posted call can open descriptors that `fds` says nothing about.
        // What those calls post in turn waits for the next round.
        var left = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.posted.items.len;
        };
        while (left > 0) : (left -= 1) {
            const call = self.takeDue(at) orelse break;
            defer self.drop(call);
            call.run(call.ctx, call.value);
        }
    }

    fn takeDue(self: *Tasks, at: i64) ?Posted {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.posted.items, 0..) |call, i| {
            if (call.at <= at) return self.posted.orderedRemove(i);
        }
        return null;
    }

    /// Run on a thread of its own, until `stop`.
    pub fn start(self: *Tasks) !void {
        if (self.thread != null) return;
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, runThread, .{self});
    }

    /// Returns once the call in progress has finished.
    pub fn stop(self: *Tasks) void {
        const thread = self.thread orelse return;
        self.stopping.store(true, .release);
        self.wake.signal();
        thread.join();
        self.thread = null;
    }

    fn runThread(self: *Tasks) void {
        var fds: std.ArrayList(PollFd) = .empty;
        defer fds.deinit(self.allocator);
        while (!self.stopping.load(.acquire)) {
            fds.clearRetainingCapacity();
            self.append(&fds) catch return;
            _ = platform.event.poll(fds.items, self.timeout(-1)) catch |err| {
                if (err == error.Interrupted) continue;
                return;
            };
            self.dispatch(fds.items);
        }
    }
};

test "tasks: sources run on their deadlines and posted calls on the loop's thread" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Probe = struct {
        at: ?i64 = 0,
        steps: std.atomic.Value(u32) = .init(0),
        posts: std.atomic.Value(u32) = .init(0),

        fn deadline(self: *@This()) ?i64 {
            return self.at;
        }
        fn step(self: *@This(), _: []const PollFd, _: i64) void {
            if (self.at == null) return;
            self.at = null;
            _ = self.steps.fetchAdd(1, .acq_rel);
        }
        fn posted(self: *@This()) void {
            _ = self.posts.fetchAdd(1, .acq_rel);
        }
    };
    const io = std.testing.io;
    var tasks: Tasks = try .init(std.testing.allocator, io);
    defer tasks.deinit();
    var probe: Probe = .{};
    try tasks.add(.init(&probe));
    try tasks.start();
    try tasks.post(&probe, Probe.posted);
    var waited: u32 = 0;
    while ((probe.steps.load(.acquire) == 0 or probe.posts.load(.acquire) == 0) and waited < 400) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    tasks.stop();
    try std.testing.expectEqual(@as(u32, 1), probe.steps.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), probe.posts.load(.acquire));

    // Nothing posted for a removed source survives it.
    try tasks.post(&probe, Probe.posted);
    tasks.remove(&probe);
    try std.testing.expectEqual(@as(usize, 0), tasks.sources.items.len);
    try std.testing.expectEqual(@as(usize, 0), tasks.posted.items.len);
}

test "tasks: the worker is shared, and calls are delayed, merged and carry copies" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Asked = struct { name: []const u8, count: u32 };
    const Probe = struct {
        merged: std.atomic.Value(u32) = .init(0),
        total: std.atomic.Value(u32) = .init(0),

        fn merge(self: *@This()) void {
            _ = self.merged.fetchAdd(1, .acq_rel);
        }
        fn addUp(self: *@This(), asked: Asked) void {
            if (std.mem.eql(u8, asked.name, "sum")) _ = self.total.fetchAdd(asked.count, .acq_rel);
        }
        fn slow(self: *@This()) void {
            std.Io.sleep(std.testing.io, .fromMilliseconds(30), .awake) catch {};
            self.merge();
        }
    };
    const io = std.testing.io;
    var tasks: Tasks = try .init(std.testing.allocator, io);
    defer tasks.deinit();
    const worker = try tasks.worker();
    try std.testing.expectEqual(worker, try tasks.worker());

    var probe: Probe = .{};
    for (0..5) |_| try worker.postOnce(&probe, Probe.merge, 20);
    var name = "sum".*;
    try worker.postWith(&probe, Probe.addUp, .{ .name = &name, .count = 3 });
    name = "xxx".*;
    try worker.postWith(&probe, Probe.addUp, .{ .name = "sum", .count = 4 });
    var waited: u32 = 0;
    while (probe.merged.load(.acquire) == 0 and waited < 400) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 1), probe.merged.load(.acquire));
    try std.testing.expectEqual(@as(u32, 7), probe.total.load(.acquire));

    // `remove` waits for a call in progress and drops the ones not begun.
    try worker.post(&probe, Probe.slow);
    std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    try worker.postOnce(&probe, Probe.merge, 10_000);
    try worker.postWith(&probe, Probe.addUp, .{ .name = "sum", .count = 1 });
    worker.remove(&probe);
    const merged = probe.merged.load(.acquire);
    std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    try std.testing.expectEqual(merged, probe.merged.load(.acquire));
    try std.testing.expectEqual(@as(u32, 7), probe.total.load(.acquire));
}
