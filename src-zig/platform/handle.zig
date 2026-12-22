//! Raw I/O on OS handles (pipes, sockets, files): read/write/close and
//! non-blocking mode. Used by the daemon's event loop and the CDP pipe.
//!
//! Backends: `posix/handle.zig` (Linux, macOS, BSD), `windows/handle.zig`.

const std = @import("std");
const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .windows => @import("windows/handle.zig"),
    else => @import("posix/handle.zig"),
};

/// An fd on POSIX, a HANDLE on Windows.
pub const Handle = std.posix.fd_t;
/// The "no handle" value (`-1` on POSIX, `INVALID_HANDLE_VALUE` on Windows).
pub const invalid: Handle = impl.invalid;

pub fn isValid(h: Handle) bool {
    return h != invalid;
}

pub const IoError = error{
    /// Non-blocking handle has no data / no buffer space right now.
    WouldBlock,
    /// Any other failure (closed peer, reset, bad handle).
    IoFailed,
    /// Not implemented on this platform yet.
    Unsupported,
};

/// Read up to `buf.len` bytes. Returns 0 at end of stream. Retries on EINTR.
pub fn read(h: Handle, buf: []u8) IoError!usize {
    return impl.read(h, buf);
}

/// Write up to `buf.len` bytes; may be short. Retries on EINTR.
pub fn write(h: Handle, buf: []const u8) IoError!usize {
    return impl.write(h, buf);
}

/// Write every byte (for blocking handles). A zero-length write is an error.
pub fn writeAll(h: Handle, buf: []const u8) IoError!void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try write(h, buf[off..]);
        if (n == 0) return error.IoFailed;
        off += n;
    }
}

pub fn close(h: Handle) void {
    if (!isValid(h)) return;
    impl.close(h);
}

/// Stop sending on a connected socket (FIN) while still allowing reads, so
/// a peer's unread request bytes can be drained before closing instead of
/// triggering a reset that could destroy the response. Best effort.
pub fn shutdownWrite(h: Handle) void {
    impl.shutdownWrite(h);
}

/// Stop a listening socket so that a thread blocked in `accept` on it returns,
/// without closing the handle. Works on Linux; where the OS ignores it, the
/// caller must also connect to the listener (or close it) to wake `accept`.
pub fn shutdownListener(h: Handle) void {
    impl.shutdownListener(h);
}

/// Put the handle in non-blocking mode (best effort).
pub fn setNonBlocking(h: Handle) void {
    impl.setNonBlocking(h);
}

/// Create an anonymous pipe `{ read_end, write_end }`, close-on-exec.
pub fn pipe() error{ PipeFailed, Unsupported }![2]Handle {
    return impl.pipe();
}

test "handle: pipe read/write/close" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const p = try pipe();
    defer close(p[0]);
    defer close(p[1]);
    try writeAll(p[1], "hello");
    var buf: [8]u8 = undefined;
    const n = try read(p[0], &buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);

    setNonBlocking(p[0]);
    try std.testing.expectError(error.WouldBlock, read(p[0], &buf));
}
