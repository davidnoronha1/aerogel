const subject = @import("../../src-zig/server/tasks.zig");
const std = @import("std");
const PollFd = @import("../../src-zig/platform/platform.zig").event.PollFd;
const Tasks = subject.Tasks;

test "tasks: sources run on their deadlines and posted calls on the loop's thread" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Probe = struct {
        at: ?i64 = 0,
        steps: std.atomic.Value(u32) = .init(0),
        posts: std.atomic.Value(u32) = .init(0),

        pub fn deadline(self: *@This()) ?i64 {
            return self.at;
        }
        pub fn step(self: *@This(), _: []const PollFd, _: i64) void {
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
