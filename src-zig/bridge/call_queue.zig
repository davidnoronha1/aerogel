//! Calls waiting for the thread that runs them, and when that thread should stop.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const log_mod = @import("../util/log.zig");
const WebSocket = @import("../net/websocket.zig").WebSocket;

/// Where a reply goes: a standalone connection's own socket, or a connection of
/// the daemon's event loop.
pub const Peer = union(enum) {
    socket: *WebSocket,
    loop: u64,
};

pub const NativeCallRequest = struct {
    token: u32,
    fn_id: u16,
    is_async: bool,
    payload: []const u8,
    /// Owns `payload`.
    msg_data: []u8,
    peer: Peer,
};

/// Decides when standalone mode should exit. The browser process we spawned
/// exiting is not enough: standalone apps share one profile, so a second app's
/// Chromium hands its window to the first app's process and exits at once,
/// while the window (served by us) stays open. So also wait until no page is
/// connected to the bridge.
pub const ExitWatch = struct {
    /// After the last page disconnected (covers a reload).
    pub const reconnect_grace_ms: i64 = 2_000;
    /// After the browser exit if no page has connected yet (a handed-off
    /// window that is still loading).
    pub const first_connect_grace_ms: i64 = 10_000;

    connected_once: bool = false,
    idle_since_ms: ?i64 = null,

    pub fn shouldExit(self: *ExitWatch, now_ms: i64, browser_exited: bool, clients: usize) bool {
        if (clients > 0) {
            self.connected_once = true;
            self.idle_since_ms = null;
            return false;
        }
        if (!browser_exited) return false;
        const since = self.idle_since_ms orelse {
            self.idle_since_ms = now_ms;
            return false;
        };
        return now_ms - since >= if (self.connected_once) reconnect_grace_ms else first_connect_grace_ms;
    }

    /// When the grace period pending after `shouldExit` set `idle_since_ms` ends,
    /// or null when no grace period is pending (nothing to time out).
    pub fn deadlineMs(self: *const ExitWatch) ?i64 {
        const since = self.idle_since_ms orelse return null;
        return since + if (self.connected_once) reconnect_grace_ms else first_connect_grace_ms;
    }
};

test "bridge: a browser exit ends standalone mode only once no page is connected" {
    // Handed-off window: our child is gone, but the page connects and stays.
    var handed_off: ExitWatch = .{};
    try std.testing.expect(!handed_off.shouldExit(0, true, 0));
    try std.testing.expect(!handed_off.shouldExit(1_000, true, 1));
    try std.testing.expect(!handed_off.shouldExit(3_600_000, true, 1));
    // Its window closes.
    try std.testing.expect(!handed_off.shouldExit(3_601_000, true, 0));
    try std.testing.expect(!handed_off.shouldExit(3_602_000, true, 0));
    try std.testing.expect(handed_off.shouldExit(3_603_000, true, 0));

    // A browser that is running keeps us alive without any page.
    var running: ExitWatch = .{};
    try std.testing.expect(!running.shouldExit(0, false, 0));
    try std.testing.expect(!running.shouldExit(1_000_000, false, 0));

    // Never connected: longer grace.
    var never: ExitWatch = .{};
    try std.testing.expect(!never.shouldExit(0, true, 0));
    try std.testing.expect(!never.shouldExit(9_000, true, 0));
    try std.testing.expect(never.shouldExit(10_000, true, 0));
}

test "bridge: ExitWatch exposes its grace deadline only while one is pending" {
    var w: ExitWatch = .{};
    try std.testing.expectEqual(@as(?i64, null), w.deadlineMs());
    // Browser gone, nobody connected: the grace starts at the first look.
    _ = w.shouldExit(500, true, 0);
    try std.testing.expectEqual(@as(?i64, 10_500), w.deadlineMs());
    // A page connects: nothing pending.
    _ = w.shouldExit(600, true, 1);
    try std.testing.expectEqual(@as(?i64, null), w.deadlineMs());
    // The page leaves: the reconnect grace applies from now.
    _ = w.shouldExit(700, true, 0);
    try std.testing.expectEqual(@as(?i64, 2_700), w.deadlineMs());
}

pub const CallQueue = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: std.Io.Mutex = std.Io.Mutex.init,
    cond: std.Io.Condition = std.Io.Condition.init,
    items: std.ArrayList(NativeCallRequest) = .empty,
    /// Set by `stop()` to end `wait()`.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set once `watchBrowser` has been called; the browser's pid is owned by `browser_waiter`.
    browser_pid: ?platform.process.Pid = null,
    /// Blocked on the browser's pid; reaps it. Joined in `deinit`.
    browser_waiter: ?platform.process.ExitWaiter = null,
    /// Stored by the waiter thread when the browser has exited.
    browser_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_watch: ExitWatch = .{},

    /// Stop the worker and the browser waiter. Call before `deinit`, while
    /// connections that may still `push` are open.
    pub fn shutdown(self: *CallQueue) void {
        self.stop();
        // The waiter thread holds `self`: stop it before freeing anything. A
        // browser still running here is one we launched for this window, so it
        // is asked to exit; the waiter reaps it and then returns.
        if (self.browser_waiter) |*w| {
            if (self.browser_pid) |pid| {
                if (!self.browser_exited.load(.acquire)) platform.process.terminate(pid);
            }
            w.join();
            self.browser_waiter = null;
        }
    }

    /// Free the queued calls. Nothing may `push` any more.
    pub fn deinit(self: *CallQueue) void {
        self.lock.lock(self.io) catch {};
        for (self.items.items) |req| self.allocator.free(req.msg_data);
        self.items.deinit(self.allocator);
        self.lock.unlock(self.io);
    }

    pub fn push(self: *CallQueue, req: NativeCallRequest) !void {
        try self.lock.lock(self.io);
        self.items.append(self.allocator, req) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.lock.unlock(self.io);
        self.cond.signal(self.io);
    }

    pub fn stop(self: *CallQueue) void {
        self.stopping.store(true, .release);
        self.wake();
    }

    /// Start blocking on the browser's exit. The browser exiting (and every page
    /// connecting or disconnecting) wakes `wait`; nothing polls.
    pub fn watchBrowser(self: *CallQueue, pid: platform.process.Pid) !void {
        if (self.browser_waiter != null) return error.AlreadyWatching;
        self.browser_waiter = try platform.process.ExitWaiter.start(pid, self, onBrowserExit);
        self.browser_pid = pid;
    }

    fn onBrowserExit(ctx: *anyopaque) void {
        const self: *CallQueue = @ptrCast(@alignCast(ctx));
        self.browser_exited.store(true, .release);
        self.wake();
    }

    /// Wake `wait` so it re-checks its state. Takes the queue lock, so a waiter
    /// between its check and its wait cannot miss the signal.
    pub fn wake(self: *CallQueue) void {
        self.lock.lock(self.io) catch {
            self.cond.broadcast(self.io);
            return;
        };
        self.cond.broadcast(self.io);
        self.lock.unlock(self.io);
    }

    /// Blocks until a call is queued (returns it), or until the caller should
    /// stop: `stop` was called, or standalone mode has seen the browser exit with
    /// no page connected for the grace period. The wait is untimed, except while
    /// a grace deadline is pending. `pages.connectionCount()` counts the pages.
    pub fn wait(self: *CallQueue, pages: anytype) ?NativeCallRequest {
        self.lock.lock(self.io) catch return null;
        defer self.lock.unlock(self.io);
        while (self.items.items.len == 0) {
            if (self.stopping.load(.acquire)) return null;
            if (self.browser_waiter != null) {
                const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
                const exited = self.browser_exited.load(.acquire);
                if (self.exit_watch.shouldExit(now, exited, pages.connectionCount())) {
                    log_mod.logger.info("Browser process exited and no window is connected, shutting down", .{});
                    return null;
                }
                if (self.exit_watch.deadlineMs()) |deadline| {
                    // Only a pending grace period needs a timed wait.
                    const wait_ms = @max(deadline - now, 1);
                    self.cond.waitTimeout(self.io, &self.lock, .{
                        .duration = .{
                            .raw = .{ .nanoseconds = wait_ms * std.time.ns_per_ms },
                            .clock = .awake,
                        },
                    }) catch {};
                    continue;
                }
            }
            self.cond.waitUncancelable(self.io, &self.lock);
        }
        return self.items.orderedRemove(0);
    }
};
