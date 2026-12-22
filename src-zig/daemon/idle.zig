//! Pure idle-exit timer state machine for the Aerogel daemon.
//!
//! Kept free of OS sleep/clock calls so all transitions are directly unit-testable.

const std = @import("std");

pub const IdleTimer = struct {
    /// Idle timeout in milliseconds. `0` disables automatic idle exit.
    timeout_ms: u64,
    active_windows: usize = 0,
    idle_since_ms: ?i64 = null,

    pub fn init(timeout_ms: u64, now_ms: i64) IdleTimer {
        return .{
            .timeout_ms = timeout_ms,
            .active_windows = 0,
            .idle_since_ms = now_ms,
        };
    }

    pub fn onWindowOpened(self: *IdleTimer) void {
        self.active_windows += 1;
        self.idle_since_ms = null;
    }

    pub fn onWindowClosed(self: *IdleTimer, now_ms: i64) void {
        if (self.active_windows > 0) {
            self.active_windows -= 1;
        }
        if (self.active_windows == 0 and self.idle_since_ms == null) {
            self.idle_since_ms = now_ms;
        }
    }

    /// Force the window count to zero (e.g. after browser crash/exit).
    pub fn onAllWindowsLost(self: *IdleTimer, now_ms: i64) void {
        self.active_windows = 0;
        if (self.idle_since_ms == null) {
            self.idle_since_ms = now_ms;
        }
    }

    /// Reset the idle clock when no windows are open (e.g. after a control ping/launch attempt).
    pub fn touch(self: *IdleTimer, now_ms: i64) void {
        if (self.active_windows == 0) {
            self.idle_since_ms = now_ms;
        }
    }

    pub fn shouldExit(self: *const IdleTimer, now_ms: i64) bool {
        if (self.timeout_ms == 0) return false;
        if (self.active_windows > 0) return false;
        const since = self.idle_since_ms orelse return false;
        if (now_ms <= since) return false;
        const elapsed: u64 = @intCast(now_ms - since);
        return elapsed >= self.timeout_ms;
    }

    pub fn remainingMs(self: *const IdleTimer, now_ms: i64) ?u64 {
        if (self.timeout_ms == 0) return null;
        if (self.active_windows > 0) return null;
        const since = self.idle_since_ms orelse return null;
        if (now_ms <= since) return self.timeout_ms;
        const elapsed: u64 = @intCast(now_ms - since);
        if (elapsed >= self.timeout_ms) return 0;
        return self.timeout_ms - elapsed;
    }
};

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

test "idle timer: onAllWindowsLost restarts clock and touch delays exit" {
    var t = IdleTimer.init(1000, 0);
    t.onWindowOpened();
    t.onWindowOpened();
    t.onAllWindowsLost(2000);
    try std.testing.expectEqual(@as(usize, 0), t.active_windows);
    try std.testing.expect(!t.shouldExit(2999));
    t.touch(2500);
    try std.testing.expect(!t.shouldExit(3499));
    try std.testing.expect(t.shouldExit(3500));
}
