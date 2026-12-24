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
