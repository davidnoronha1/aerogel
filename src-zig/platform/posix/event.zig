//! Generic POSIX event primitives: `poll(2)` and a self-pipe wake signal.
//! Used by macOS/BSD, and by Linux for `poll` (Linux has its own eventfd wake).

const std = @import("std");
const c = std.posix.system;
const handle = @import("../handle.zig");
const event = @import("../event.zig");
const posix_handle = @import("handle.zig");

pub const PollFd = std.posix.pollfd;

pub const POLL = struct {
    pub const IN: i16 = @intCast(c.POLL.IN);
    pub const OUT: i16 = @intCast(c.POLL.OUT);
    pub const ERR: i16 = @intCast(c.POLL.ERR);
    pub const HUP: i16 = @intCast(c.POLL.HUP);
    pub const NVAL: i16 = @intCast(c.POLL.NVAL);
};

pub fn pollFd(h: c.fd_t, events: i16) event.PollFd {
    return .{ .fd = h, .events = events, .revents = 0 };
}

pub fn poll(fds: []event.PollFd, timeout_ms: i32) event.PollError!usize {
    const rc = c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INTR => error.Interrupted,
        else => error.PollFailed,
    };
}

/// Self-pipe: both ends non-blocking and close-on-exec.
pub fn wakeInit() !event.WakeSignal {
    const fds = posix_handle.pipe() catch return error.WakeInitFailed;
    posix_handle.setNonBlocking(fds[0]);
    posix_handle.setNonBlocking(fds[1]);
    return .{ .read_end = fds[0], .write_end = fds[1] };
}

pub fn wakeSignal(w: *const event.WakeSignal) void {
    const one = [_]u8{1};
    // A full pipe already guarantees a pending wake-up; EAGAIN is fine.
    _ = handle.write(w.write_end, &one) catch {};
}

pub fn wakeDrain(w: *const event.WakeSignal) void {
    var buf: [256]u8 = undefined;
    while (true) {
        const n = handle.read(w.read_end, &buf) catch break;
        if (n == 0) break;
    }
}
