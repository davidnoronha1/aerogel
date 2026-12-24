const subject = @import("../../src-zig/platform/dynlib.zig");
const std = @import("std");
const MemoryImage = subject.MemoryImage;

test "dynlib: memory image round-trip" {
    const alloc = std.testing.allocator;
    var img = (try MemoryImage.create(alloc, std.testing.io, "aerogel_test", "hello")) orelse return error.SkipZigTest;
    defer img.deinit(alloc);
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, img.path, alloc, .limited(64));
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello", data);
}
