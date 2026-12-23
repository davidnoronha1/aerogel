//! Work that native code schedules on a poll loop. An app's own loop has one
//! (`App.tasks()`), and `start` runs another on a thread of its own for work
//! that takes a while.
//!
//! A source waits for descriptors and deadlines; `post` hands the loop one call
//! from any thread. Nothing run here may wait for long: the app's loop also
//! serves its pages.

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
    /// Where its descriptors are in the list `append` filled.
    start: usize = 0,
    len: usize = 0,
};

const Posted = struct { ctx: *anyopaque, run: *const fn (ctx: *anyopaque) void };

pub const Tasks = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    wake: platform.event.WakeSignal,
    sources: std.ArrayList(Entry) = .empty,
    /// Guards `posted`, and is only ever held briefly.
    mutex: std.Io.Mutex = .init,
    posted: std.ArrayList(Posted) = .empty,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Tasks {
        return .{ .allocator = allocator, .io = io, .wake = try .init() };
    }

    pub fn deinit(self: *Tasks) void {
        self.stop();
        self.sources.deinit(self.allocator);
        self.posted.deinit(self.allocator);
        self.wake.deinit();
    }

    /// Call `run(ctx)` on the loop, soon. From any thread.
    pub fn post(self: *Tasks, ctx: anytype, comptime run: fn (@TypeOf(ctx)) void) !void {
        const Adapter = struct {
            fn call(erased: *anyopaque) void {
                run(@ptrCast(@alignCast(erased)));
            }
        };
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try self.posted.append(self.allocator, .{ .ctx = ctx, .run = Adapter.call });
        }
        self.wake.signal();
    }

    /// Only on the loop's thread, or while the loop isn't running.
    pub fn add(self: *Tasks, source: Source) !void {
        try self.sources.append(self.allocator, .{ .source = source });
        self.wake.signal();
    }

    /// Like `add`, but not from inside a source's `step`. Also drops what was
    /// posted for `ctx`.
    pub fn remove(self: *Tasks, ctx: *anyopaque) void {
        var i: usize = self.sources.items.len;
        while (i > 0) {
            i -= 1;
            if (self.sources.items[i].source.ctx == ctx) _ = self.sources.orderedRemove(i);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var j: usize = self.posted.items.len;
        while (j > 0) {
            j -= 1;
            if (self.posted.items[j].ctx == ctx) _ = self.posted.orderedRemove(j);
        }
    }

    /// The clock deadlines are given in.
    pub fn now(self: *const Tasks) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    /// For the loop: add what to wait for to `fds`.
    pub fn append(self: *Tasks, fds: *std.ArrayList(PollFd)) !void {
        const first = fds.items.len;
        try fds.append(self.allocator, platform.event.pollFd(self.wake.pollHandle(), platform.event.POLL.IN));
        for (self.sources.items) |*entry| {
            var own: [max_source_fds]PollFd = undefined;
            entry.start = fds.items.len - first;
            entry.len = entry.source.vtable.pollfds(entry.source.ctx, &own);
            try fds.appendSlice(self.allocator, own[0..entry.len]);
        }
    }

    /// For the loop: how long it may sleep, no longer than `max` (-1: forever).
    pub fn timeout(self: *const Tasks, max: i32) i32 {
        var earliest: ?i64 = null;
        for (self.sources.items) |entry| {
            const at = entry.source.vtable.deadline(entry.source.ctx) orelse continue;
            earliest = if (earliest) |e| @min(e, at) else at;
        }
        const at = earliest orelse return max;
        const left: i32 = @intCast(std.math.clamp(at - self.now(), 0, std.math.maxInt(i32)));
        return if (max < 0) left else @min(max, left);
    }

    /// For the loop: run what is due. `fds` is what `append` added, after polling.
    pub fn dispatch(self: *Tasks, fds: []const PollFd) void {
        if (fds[0].revents != 0) self.wake.drain();
        const at = self.now();
        // By index: a step may add a source, which has no descriptors yet.
        var i: usize = 0;
        while (i < self.sources.items.len) : (i += 1) {
            const entry = self.sources.items[i];
            entry.source.vtable.step(entry.source.ctx, fds[entry.start..][0..entry.len], at);
        }
        // Last: a posted call can open descriptors that `fds` says nothing about.
        var posted = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const taken = self.posted;
            self.posted = .empty;
            break :blk taken;
        };
        defer posted.deinit(self.allocator);
        for (posted.items) |call| call.run(call.ctx);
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
