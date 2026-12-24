//! POSIX CSPRNG: arc4random_buf where libc provides it, else /dev/urandom.

const std = @import("std");
const c = std.posix.system;
const ok = @import("handle.zig").ok;

const has_arc4random = @TypeOf(std.c.arc4random_buf) != void;

pub fn fill(buf: []u8) error{RandomFailed}!void {
    if (has_arc4random) {
        std.c.arc4random_buf(buf.ptr, buf.len);
        return;
    }
    return fillFromDevice(buf);
}

/// Generic fallback: read /dev/urandom.
pub fn fillFromDevice(buf: []u8) error{RandomFailed}!void {
    const rc = c.open("/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (!ok(rc)) return error.RandomFailed;
    const fd: c.fd_t = @intCast(rc);
    defer _ = c.close(fd);
    var filled: usize = 0;
    while (filled < buf.len) {
        const n = c.read(fd, buf[filled..].ptr, buf.len - filled);
        if (std.posix.errno(n) == .INTR) continue;
        if (!ok(n) or n == 0) return error.RandomFailed;
        filled += @intCast(n);
    }
}
