const subject = @import("../../src-zig/util/ignore.zig");
const std = @import("std");
const IgnoreList = subject.IgnoreList;

test "ignore list matching" {
    const testing = std.testing;
    var ignore = IgnoreList.init(testing.allocator);
    defer ignore.deinit();

    try ignore.addContent(
        \\# comment
        \\*.o
        \\node_modules/
        \\build/
        \\/secret.txt
        \\!keep.o
    );

    try testing.expect(ignore.isIgnored("foo.o"));
    try testing.expect(!ignore.isIgnored("keep.o"));
    try testing.expect(ignore.isIgnored("node_modules/pkg/index.js"));
    try testing.expect(ignore.isIgnored("sub/node_modules/pkg/index.js"));
    try testing.expect(ignore.isIgnored("build/output.bin"));
    try testing.expect(ignore.isIgnored("secret.txt"));
    try testing.expect(!ignore.isIgnored("sub/secret.txt"));
    try testing.expect(!ignore.isIgnored("src/main.js"));
}
