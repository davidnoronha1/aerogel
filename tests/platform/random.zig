const subject = @import("../../src-zig/platform/random.zig");
const std = @import("std");
const builtin = @import("builtin");
const backends = subject.backends;
const fill = subject.fill;
const hex16 = subject.hex16;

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
