const subject = @import("../../src-zig/daemon/worker.zig");
const std = @import("std");
const test_stack_size = @import("../support/worker.zig").stack_size;
const scratch_len = subject.scratch_len;
const Job = subject.Job;
const Worker = subject.Worker;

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
