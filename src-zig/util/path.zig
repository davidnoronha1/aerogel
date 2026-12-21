const std = @import("std");

/// Wrap `s` in double quotes if it contains a space, so that it stays a single
/// argument when embedded in a command line or a `.desktop` `Exec=` line
/// (both split on unquoted spaces). Strings without spaces are copied as-is.
///
/// Limitation: embedded `"`, `$`, `` ` ``, or `\` are not escaped. Paths
/// containing them will still break the command line.
///
/// Caller owns the returned slice.
pub fn quoteIfSpaced(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, s, ' ') == null) return allocator.dupe(u8, s);
    return std.fmt.allocPrint(allocator, "\"{s}\"", .{s});
}

/// Resolve `config_path` relative to `working_dir` unless it is absolute or
/// already accessible from the current directory. Returns `config_path`
/// unchanged when no join is needed.
///
/// Ownership: when the result is `config_path` itself it is borrowed; when it
/// is a join it is newly allocated from `allocator`. Callers should pass an
/// arena or otherwise tolerate that.
pub fn resolveConfigPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    working_dir: ?[]const u8,
    config_path: []const u8,
) ![]const u8 {
    const wd = working_dir orelse return config_path;
    if (std.fs.path.isAbsolute(config_path)) return config_path;
    if (std.Io.Dir.cwd().access(io, config_path, .{})) |_| return config_path else |_| {}
    return std.fs.path.join(allocator, &.{ wd, config_path });
}

test "quoteIfSpaced: quotes only when needed" {
    const alloc = std.testing.allocator;

    const plain = try quoteIfSpaced(alloc, "/usr/bin/aerogel");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("/usr/bin/aerogel", plain);

    const spaced = try quoteIfSpaced(alloc, "/home/me/My Apps/app");
    defer alloc.free(spaced);
    try std.testing.expectEqualStrings("\"/home/me/My Apps/app\"", spaced);
}
