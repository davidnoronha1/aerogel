//! The daemon's single on-demand worker: runs what would block the event loop:
//! upload chunk writes, the slow tail of a file save (fsync, atomic replace,
//! append copy and verification) and first-time gzip of static files.
//!
//! - At most one thread, with an explicit small stack (`stack_size`).
//! - Started by the first `submit`, exits after `idle_exit_ms` with no work,
//!   restarted by the next `submit`. An idle daemon has no save thread.
//! - Short jobs (`urgent`) run before queued long ones, otherwise in submission
//!   order. A long job that has already started is not preempted. Finished jobs go on a done list and
//!   `notify_fn` is called (the daemon signals its wake handle); the loop
//!   collects them with `takeDone` and sends the responses.
//! - Uses only `std.Thread` and `std.Io` synchronisation, so it is portable.

const std = @import("std");

/// Only touched pages cost memory. Deflate needs more than a few dozen KiB in
/// unoptimised builds.
pub const default_stack_size: usize = 512 * 1024;
/// glibc places static TLS on each thread's stack, and the test runner has
/// ~256 KiB of it (the daemon binary has under 100 bytes), so tests need a
/// bigger stack to be able to spawn the thread at all.
pub const test_stack_size: usize = 1024 * 1024;
pub const default_idle_exit_ms: u64 = 5 * 1000;
/// Scratch buffer handed to jobs (heap, so the small stack stays small).
pub const scratch_len: usize = 256 * 1024;

/// Intrusive job. Embed it and recover the parent with `@fieldParentPtr`.
pub const Job = struct {
    run: *const fn (job: *Job, scratch: []u8) void,
    next: ?*Job = null,
    /// Short work, queued ahead of the long jobs.
    urgent: bool = false,
};

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stack_size: usize = default_stack_size,
    idle_exit_ms: u64 = default_idle_exit_ms,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    lock: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue_head: ?*Job = null,
    queue_tail: ?*Job = null,
    done_head: ?*Job = null,
    done_tail: ?*Job = null,
    thread: ?std.Thread = null,
    /// True from spawn until the thread has decided to exit (under `lock`).
    running: bool = false,
    stopping: bool = false,
    /// Number of times a thread was started (for tests and diagnostics).
    starts: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Worker {
        return .{ .allocator = allocator, .io = io };
    }

    /// Queue `job`; starts the worker thread if it is not running.
    pub fn submit(self: *Worker, job: *Job) !void {
        job.next = null;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (!self.running) {
            // A previous thread has finished its loop (running == false);
            // joining it here is immediate.
            if (self.thread) |t| {
                t.join();
                self.thread = null;
            }
            self.thread = try std.Thread.spawn(.{ .stack_size = self.stack_size }, workerMain, .{self});
            self.running = true;
            self.starts += 1;
        }
        self.enqueue(job);
        self.cond.signal(self.io);
    }

    fn enqueue(self: *Worker, job: *Job) void {
        var prev: ?*Job = null;
        var at = self.queue_head;
        while (at) |j| : (at = j.next) {
            if (job.urgent and !j.urgent) break;
            prev = j;
        }
        job.next = at;
        if (prev) |p| p.next = job else self.queue_head = job;
        if (at == null) self.queue_tail = job;
    }

    /// Take every finished job, oldest first, as a linked list via `next`.
    pub fn takeDone(self: *Worker) ?*Job {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const head = self.done_head;
        self.done_head = null;
        self.done_tail = null;
        return head;
    }

    pub fn isRunning(self: *Worker) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.running;
    }

    /// Finish queued jobs, stop the thread and wait for it. Finished jobs stay
    /// on the done list for the caller to collect.
    pub fn deinit(self: *Worker) void {
        self.lock.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.signal(self.io);
        const t = self.thread;
        self.thread = null;
        self.lock.unlock(self.io);
        if (t) |th| th.join();
    }

    fn workerMain(self: *Worker) void {
        const scratch: []u8 = self.allocator.alloc(u8, scratch_len) catch &.{};
        defer if (scratch.len > 0) self.allocator.free(scratch);

        self.lock.lockUncancelable(self.io);
        while (true) {
            if (self.queue_head) |job| {
                self.queue_head = job.next;
                if (self.queue_head == null) self.queue_tail = null;
                job.next = null;
                self.lock.unlock(self.io);

                job.run(job, scratch);

                self.lock.lockUncancelable(self.io);
                if (self.done_tail) |t| t.next = job else self.done_head = job;
                self.done_tail = job;
                if (self.notify_fn) |f| f(self.notify_ctx);
                continue;
            }
            if (self.stopping) break;
            self.cond.waitTimeout(self.io, &self.lock, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @as(i96, @intCast(self.idle_exit_ms)) * std.time.ns_per_ms },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => if (self.queue_head == null) break,
                else => {},
            };
        }
        self.running = false;
        self.lock.unlock(self.io);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestJob = struct {
    job: Job = .{ .run = run },
    ran: bool = false,
    stack_probe: usize = 0,

    fn run(job: *Job, scratch: []u8) void {
        const self: *TestJob = @fieldParentPtr("job", job);
        self.ran = true;
        self.stack_probe = scratch.len;
    }
};

fn countNotify(ctx: ?*anyopaque) void {
    const n: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx.?));
    _ = n.fetchAdd(1, .acq_rel);
}

fn sleepMs(io: std.Io, ms: u64) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

test "worker: starts on first submit, exits when idle, restarts on demand" {
    const io = std.testing.io;
    var notified = std.atomic.Value(u32).init(0);
    var w = Worker.init(std.testing.allocator, io);
    w.idle_exit_ms = 50;
    w.stack_size = test_stack_size;
    w.notify_ctx = &notified;
    w.notify_fn = countNotify;
    defer w.deinit();

    try std.testing.expect(!w.isRunning());
    try std.testing.expectEqual(@as(u32, 0), w.starts);

    var a: TestJob = .{};
    var b: TestJob = .{};
    try w.submit(&a.job);
    try w.submit(&b.job);
    try std.testing.expect(w.isRunning());

    var waited: u32 = 0;
    while (notified.load(.acquire) < 2 and waited < 200) : (waited += 1) sleepMs(io, 5);
    try std.testing.expectEqual(@as(u32, 2), notified.load(.acquire));
    const done = w.takeDone().?;
    try std.testing.expectEqual(&a.job, done);
    try std.testing.expectEqual(&b.job, done.next.?);
    try std.testing.expect(a.ran and b.ran);
    try std.testing.expectEqual(scratch_len, a.stack_probe);
    // Only ever one thread.
    try std.testing.expectEqual(@as(u32, 1), w.starts);

    // Idle exit.
    waited = 0;
    while (w.isRunning() and waited < 200) : (waited += 1) sleepMs(io, 5);
    try std.testing.expect(!w.isRunning());

    // Restart on the next save.
    var c: TestJob = .{};
    try w.submit(&c.job);
    try std.testing.expectEqual(@as(u32, 2), w.starts);
    waited = 0;
    while (notified.load(.acquire) < 3 and waited < 200) : (waited += 1) sleepMs(io, 5);
    try std.testing.expect(c.ran);
    _ = w.takeDone();
}

test "worker: urgent jobs overtake queued long ones, keeping their own order" {
    var w = Worker.init(std.testing.allocator, std.testing.io);
    var long_a: TestJob = .{};
    var short_a: TestJob = .{};
    var long_b: TestJob = .{};
    var short_b: TestJob = .{};
    short_a.job.urgent = true;
    short_b.job.urgent = true;
    for ([_]*Job{ &long_a.job, &short_a.job, &long_b.job, &short_b.job }) |j| w.enqueue(j);
    var at = w.queue_head;
    for ([_]*Job{ &short_a.job, &short_b.job, &long_a.job, &long_b.job }) |want| {
        try std.testing.expectEqual(want, at.?);
        at = want.next;
    }
    try std.testing.expectEqual(&long_b.job, w.queue_tail.?);
}
