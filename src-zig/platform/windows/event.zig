//! Windows event primitives.
//!
//! UNVERIFIED / NOT IMPLEMENTED. The intended design (docs/platform.md) is
//! WSAPoll over sockets plus a loopback socket pair as the wake signal, with
//! the CDP pipe moved to a socket or overlapped I/O. None of it can be tested
//! from Linux, so every entry point returns `error.Unsupported`.

const std = @import("std");
const windows = std.os.windows;
const event = @import("../event.zig");

/// WSAPOLLFD (winsock2.h). std's `std.c.pollfd` is broken for Windows.
pub const PollFd = extern struct {
    fd: usize,
    events: i16,
    revents: i16,
};

/// WSAPoll event bits (winsock2.h).
pub const POLL = struct {
    pub const IN: i16 = 0x0100 | 0x0200; // POLLRDNORM | POLLRDBAND
    pub const OUT: i16 = 0x0010; // POLLWRNORM
    pub const ERR: i16 = 0x0001;
    pub const HUP: i16 = 0x0002;
    pub const NVAL: i16 = 0x0004;
};

pub fn pollFd(h: windows.HANDLE, events: i16) event.PollFd {
    return .{ .fd = @intFromPtr(h), .events = events, .revents = 0 };
}

pub fn poll(fds: []event.PollFd, timeout_ms: i32) event.PollError!usize {
    _ = fds;
    _ = timeout_ms;
    return error.Unsupported;
}

pub fn wakeInit() !event.WakeSignal {
    return error.Unsupported;
}

pub fn wakeSignal(w: *const event.WakeSignal) void {
    _ = w;
}

pub fn wakeDrain(w: *const event.WakeSignal) void {
    _ = w;
}
