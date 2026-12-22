//! Windows handle I/O.
//!
//! UNVERIFIED / NOT IMPLEMENTED: the daemon event loop mixes sockets and
//! pipes, which on Windows need different APIs (recv/send vs ReadFile/WriteFile
//! with overlapped I/O). Until that is written and tested on Windows, reads
//! and writes return `error.Unsupported`. Only `close` is implemented.

const std = @import("std");
const windows = std.os.windows;

pub const invalid: windows.HANDLE = windows.INVALID_HANDLE_VALUE;

const IoError = error{ WouldBlock, IoFailed, Unsupported };

pub fn read(h: windows.HANDLE, buf: []u8) IoError!usize {
    _ = h;
    _ = buf;
    return error.Unsupported;
}

pub fn write(h: windows.HANDLE, buf: []const u8) IoError!usize {
    _ = h;
    _ = buf;
    return error.Unsupported;
}

pub fn close(h: windows.HANDLE) void {
    windows.CloseHandle(h);
}

/// UNVERIFIED: winsock `shutdown(SD_SEND)` is the intended backend; until the
/// Windows socket layer exists this is a no-op (the close may then reset).
pub fn shutdownWrite(h: windows.HANDLE) void {
    _ = h;
}

pub fn setNonBlocking(h: windows.HANDLE) void {
    _ = h;
}

pub fn pipe() error{ PipeFailed, Unsupported }![2]windows.HANDLE {
    return error.Unsupported;
}

/// No-op: on Windows the caller's loopback connect wakes `accept`.
pub fn shutdownListener(h: windows.HANDLE) void {
    _ = h;
}
