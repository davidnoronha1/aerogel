//! POSIX handle I/O (Linux, macOS, BSD): plain fds over libc, or over Linux
//! system calls in a build without libc (see `std.posix.system`).

const std = @import("std");
const c = std.posix.system;

pub const invalid: c.fd_t = -1;

const IoError = error{ WouldBlock, IoFailed, Unsupported };

/// Whether a call through `std.posix.system` worked: libc returns -1 and sets
/// errno, a plain system call returns the error itself.
pub fn ok(rc: anytype) bool {
    return std.posix.errno(rc) == .SUCCESS;
}

pub fn read(fd: c.fd_t, buf: []u8) IoError!usize {
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        switch (std.posix.errno(n)) {
            .SUCCESS => return @intCast(n),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.IoFailed,
        }
    }
}

pub fn write(fd: c.fd_t, buf: []const u8) IoError!usize {
    while (true) {
        const n = c.write(fd, buf.ptr, buf.len);
        switch (std.posix.errno(n)) {
            .SUCCESS => return @intCast(n),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.IoFailed,
        }
    }
}

pub fn close(fd: c.fd_t) void {
    _ = c.close(fd);
}

pub fn shutdownWrite(fd: c.fd_t) void {
    _ = c.shutdown(fd, c.SHUT.WR);
}

pub fn setNonBlocking(fd: c.fd_t) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(usize, 0));
    if (!ok(flags)) return;
    var o: c.O = @bitCast(@as(@typeInfo(c.O).@"struct".backing_integer.?, @intCast(flags)));
    o.NONBLOCK = true;
    const raw: @typeInfo(c.O).@"struct".backing_integer.? = @bitCast(o);
    _ = c.fcntl(fd, c.F.SETFL, @as(usize, raw));
}

pub fn setCloseOnExec(fd: c.fd_t) void {
    const FD_CLOEXEC: usize = 1; // Same value on every POSIX system.
    _ = c.fcntl(fd, c.F.SETFD, FD_CLOEXEC);
}

pub fn pipe() error{ PipeFailed, Unsupported }![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (!ok(c.pipe(&fds))) return error.PipeFailed;
    setCloseOnExec(fds[0]);
    setCloseOnExec(fds[1]);
    return fds;
}
