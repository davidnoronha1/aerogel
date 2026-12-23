//! `--name value` and `--name=value` command line options.

const std = @import("std");

/// The value of `arg` if it is one of the options `names`: the next argument,
/// or for a `--` name the text after `=`. The outer null means `arg` is some
/// other argument, the inner one that no value follows.
pub fn value(args: anytype, arg: []const u8, names: []const []const u8) ??[]const u8 {
    for (names) |name| {
        if (!std.mem.startsWith(u8, arg, name)) continue;
        if (arg.len == name.len) {
            const next: ?[]const u8 = args.next();
            return next;
        }
        if (name[1] == '-' and arg[name.len] == '=') return @as(?[]const u8, arg[name.len + 1 ..]);
    }
    return null;
}

test "cli args: separate, joined and missing values" {
    var rest = std.mem.tokenizeScalar(u8, "v", ' ');
    try std.testing.expectEqualStrings("v", value(&rest, "-c", &.{ "--config", "-c" }).?.?);
    try std.testing.expectEqualStrings("x=y", value(&rest, "--config=x=y", &.{"--config"}).?.?);
    try std.testing.expect(value(&rest, "--config", &.{"--config"}).? == null);
    try std.testing.expect(value(&rest, "--configs", &.{"--config"}) == null);
}
