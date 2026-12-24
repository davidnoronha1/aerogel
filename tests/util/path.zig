const subject = @import("../../src-zig/util/path.zig");
const std = @import("std");
const commandLine = subject.commandLine;

test "commandLine: joins arguments, quoting only those with spaces" {
    const alloc = std.testing.allocator;
    const line = try commandLine(alloc, &.{ "/usr/bin/aerogel", "--config", "/home/me/My Apps/app.json" });
    defer alloc.free(line);
    try std.testing.expectEqualStrings("/usr/bin/aerogel --config \"/home/me/My Apps/app.json\"", line);
}
