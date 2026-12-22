//! Linux CSPRNG: the getrandom(2) syscall, falling back to /dev/urandom.

const std = @import("std");
const linux = std.os.linux;
const posix = @import("../posix/random.zig");

pub fn fill(buf: []u8) error{RandomFailed}!void {
    var filled: usize = 0;
    while (filled < buf.len) {
        const rc = linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return posix.fillFromDevice(buf);
        filled += rc;
    }
}
