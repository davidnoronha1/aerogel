const subject = @import("../../src-zig/daemon/idle.zig");
const std = @import("std");
const IdleTimer = subject.IdleTimer;

test "idle timer: exits after timeout with zero windows" {
    var t = IdleTimer.init(5000, 1000);
    try std.testing.expect(!t.shouldExit(1000));
    try std.testing.expect(!t.shouldExit(5999));
    try std.testing.expectEqual(@as(?u64, 1), t.remainingMs(5999));
    try std.testing.expect(t.shouldExit(6000));
    try std.testing.expectEqual(@as(?u64, 0), t.remainingMs(6500));
}

test "idle timer: never exits while windows are open" {
    var t = IdleTimer.init(1000, 0);
    t.onWindowOpened();
    try std.testing.expect(!t.shouldExit(100_000));
    try std.testing.expectEqual(@as(?u64, null), t.remainingMs(100_000));

    t.onWindowOpened();
    t.onWindowClosed(200);
    try std.testing.expectEqual(@as(usize, 1), t.active_windows);
    try std.testing.expect(!t.shouldExit(100_000));

    t.onWindowClosed(500);
    try std.testing.expectEqual(@as(usize, 0), t.active_windows);
    try std.testing.expect(!t.shouldExit(1499));
    try std.testing.expect(t.shouldExit(1500));
}

test "idle timer: reopening cancels pending idle exit" {
    var t = IdleTimer.init(1000, 0);
    try std.testing.expect(!t.shouldExit(900));
    t.onWindowOpened();
    try std.testing.expect(!t.shouldExit(5000));
    t.onWindowClosed(5000);
    try std.testing.expect(!t.shouldExit(5999));
    try std.testing.expect(t.shouldExit(6000));
}

test "idle timer: timeout 0 disables auto exit and extra closes saturate" {
    var t = IdleTimer.init(0, 0);
    t.onWindowClosed(10);
    t.onWindowClosed(20);
    try std.testing.expectEqual(@as(usize, 0), t.active_windows);
    try std.testing.expect(!t.shouldExit(999_999));
    try std.testing.expectEqual(@as(?u64, null), t.remainingMs(999_999));
}

test "idle timer: onAllWindowsLost restarts the clock" {
    var t = IdleTimer.init(1000, 0);
    t.onWindowOpened();
    t.onWindowOpened();
    t.onAllWindowsLost(2000);
    try std.testing.expectEqual(@as(usize, 0), t.active_windows);
    try std.testing.expect(!t.shouldExit(2999));
    try std.testing.expect(t.shouldExit(3000));
}
