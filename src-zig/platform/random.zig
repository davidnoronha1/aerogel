//! Cryptographically secure random bytes from the OS.
//!
//! | Linux     | posix (macOS/BSD)             | Windows                     | Generic fallback |
//! |-----------|-------------------------------|-----------------------------|------------------|
//! | getrandom | arc4random_buf where libc has | RtlGenRandom (unverified)   | /dev/urandom     |

const std = @import("std");
const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .linux => @import("linux/random.zig"),
    .windows => @import("windows/random.zig"),
    else => @import("posix/random.zig"),
};

pub const backends = struct {
    pub const posix = @import("posix/random.zig");
};

/// Fill `buf` with CSPRNG bytes.
pub fn fill(buf: []u8) error{RandomFailed}!void {
    return impl.fill(buf);
}

/// A random integer. Panics without a CSPRNG, like `hex16`.
pub fn int(comptime T: type) T {
    var value: T = undefined;
    fill(std.mem.asBytes(&value)) catch @panic("CSPRNG unavailable");
    return value;
}

/// 128 random bits as 32 lowercase hex characters. Panics if the OS has no
/// CSPRNG (secrets must never be predictable).
pub fn hex16() [32]u8 {
    var raw: [16]u8 = undefined;
    fill(&raw) catch @panic("CSPRNG unavailable");
    return std.fmt.bytesToHex(raw, .lower);
}

test "random: fill and generic /dev/urandom fallback" {
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    try fill(&a);
    try fill(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    if (builtin.os.tag != .windows) {
        var c_buf: [32]u8 = @splat(0);
        try backends.posix.fillFromDevice(&c_buf);
        try std.testing.expect(!std.mem.allEqual(u8, &c_buf, 0));
    }
    const h = hex16();
    try std.testing.expectEqual(@as(usize, 32), h.len);
}
