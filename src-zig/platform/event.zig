//! Event-loop primitives: wait on many handles (`poll`) and a wake signal a
//! worker thread can raise to interrupt the loop.
//!
//! | Piece            | Linux   | posix (macOS/BSD) | Windows                  |
//! |------------------|---------|-------------------|--------------------------|
//! | wait for handles | poll    | poll              | WSAPoll (unverified)     |
//! | wake signal      | eventfd | pipe              | unsupported (see below)  |
//!
//! The generic fallback for the wake signal is the self-pipe (`posix`), which
//! also runs on Linux in tests.

const std = @import("std");
const builtin = @import("builtin");
const handle = @import("handle.zig");
const Handle = handle.Handle;

const poll_impl = switch (builtin.os.tag) {
    .windows => @import("windows/event.zig"),
    else => @import("posix/event.zig"),
};

const wake_impl = switch (builtin.os.tag) {
    .linux => @import("linux/event.zig"),
    .windows => @import("windows/event.zig"),
    else => @import("posix/event.zig"),
};

/// Backends, exposed so tests can exercise the generic fallback on any OS.
pub const backends = struct {
    pub const posix = @import("posix/event.zig");
};

pub const PollFd = poll_impl.PollFd;

/// Poll event bits (`IN`, `OUT`, `ERR`, `HUP`, `NVAL`).
pub const POLL = poll_impl.POLL;

/// Build a poll entry for `h` waiting on `events` (`POLL.IN | POLL.OUT`).
pub fn pollFd(h: Handle, events: i16) PollFd {
    return poll_impl.pollFd(h, events);
}

pub const PollError = error{ Interrupted, PollFailed, Unsupported };

/// Wait until at least one entry is ready or `timeout_ms` passes (-1 = forever).
/// Returns the number of ready entries (0 on timeout).
pub fn poll(fds: []PollFd, timeout_ms: i32) PollError!usize {
    return poll_impl.poll(fds, timeout_ms);
}

/// A wake signal for the event loop. Any thread may call `signal()`; the loop
/// polls `pollHandle()` for `POLL.IN` and calls `drain()` when it fires.
pub const WakeSignal = struct {
    read_end: Handle = handle.invalid,
    write_end: Handle = handle.invalid,

    pub fn init() !WakeSignal {
        return wake_impl.wakeInit();
    }

    pub fn isValid(self: *const WakeSignal) bool {
        return handle.isValid(self.read_end);
    }

    pub fn pollHandle(self: *const WakeSignal) Handle {
        return self.read_end;
    }

    /// Thread-safe; never blocks. A no-op on an uninitialised signal.
    pub fn signal(self: *const WakeSignal) void {
        if (!self.isValid()) return;
        wake_impl.wakeSignal(self);
    }

    /// Consume every pending signal (the loop calls this after `POLL.IN`).
    pub fn drain(self: *const WakeSignal) void {
        if (!self.isValid()) return;
        wake_impl.wakeDrain(self);
    }

    pub fn deinit(self: *WakeSignal) void {
        if (self.write_end != self.read_end) handle.close(self.write_end);
        handle.close(self.read_end);
        self.read_end = handle.invalid;
        self.write_end = handle.invalid;
    }
};
