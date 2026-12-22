//! POSIX handle I/O (Linux, macOS, BSD): plain fds over libc.

const std = @import("std");
const c = std.c;

pub const invalid: c.fd_t = -1;

const IoError = error{ WouldBlock, IoFailed, Unsupported };

fn mapErr(rc: isize) IoError {
    return switch (std.posix.errno(rc)) {
        .AGAIN => error.WouldBlock,
        else => error.IoFailed,
    };
}

pub fn read(fd: c.fd_t, buf: []u8) IoError!usize {
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n >= 0) return @intCast(n);
        if (std.posix.errno(n) == .INTR) continue;
        return mapErr(n);
    }
}

pub fn write(fd: c.fd_t, buf: []const u8) IoError!usize {
    while (true) {
        const n = c.write(fd, buf.ptr, buf.len);
        if (n >= 0) return @intCast(n);
        if (std.posix.errno(n) == .INTR) continue;
        return mapErr(n);
    }
}

pub fn close(fd: c.fd_t) void {
    _ = c.close(fd);
}

pub fn shutdownListener(fd: c.fd_t) void {
    _ = c.shutdown(fd, c.SHUT.RDWR);
}

pub fn shutdownWrite(fd: c.fd_t) void {
    _ = c.shutdown(fd, c.SHUT.WR);
}

pub fn setNonBlocking(fd: c.fd_t) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    var o: c.O = @bitCast(@as(@typeInfo(c.O).@"struct".backing_integer.?, @intCast(flags)));
    o.NONBLOCK = true;
    const raw: @typeInfo(c.O).@"struct".backing_integer.? = @bitCast(o);
    _ = c.fcntl(fd, c.F.SETFL, @as(c_int, @intCast(raw)));
}

pub fn setCloseOnExec(fd: c.fd_t) void {
    const FD_CLOEXEC: c_int = 1; // Same value on every POSIX system.
    _ = c.fcntl(fd, c.F.SETFD, FD_CLOEXEC);
}

pub fn pipe() error{ PipeFailed, Unsupported }![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    setCloseOnExec(fds[0]);
    setCloseOnExec(fds[1]);
    return fds;
}
