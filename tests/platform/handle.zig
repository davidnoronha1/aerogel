const subject = @import("../../src-zig/platform/handle.zig");
const std = @import("std");
const builtin = @import("builtin");
const read = subject.read;
const writeAll = subject.writeAll;
const close = subject.close;
const setNonBlocking = subject.setNonBlocking;
const pipe = subject.pipe;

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
