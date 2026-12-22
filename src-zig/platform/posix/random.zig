//! POSIX CSPRNG: arc4random_buf where libc provides it, else /dev/urandom.

const std = @import("std");
const c = std.c;

const has_arc4random = @TypeOf(c.arc4random_buf) != void;

pub fn fill(buf: []u8) error{RandomFailed}!void {
    if (has_arc4random) {
        c.arc4random_buf(buf.ptr, buf.len);
        return;
    }
    return fillFromDevice(buf);
}

/// Generic fallback: read /dev/urandom.
pub fn fillFromDevice(buf: []u8) error{RandomFailed}!void {
    const fd = c.open("/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (fd < 0) return error.RandomFailed;
    defer _ = c.close(fd);
    var filled: usize = 0;
    while (filled < buf.len) {
        const n = c.read(fd, buf[filled..].ptr, buf.len - filled);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.RandomFailed;
        filled += @intCast(n);
    }
}
