const std = @import("std");

/// Join `args` into one command line, as in a `.desktop` `Exec=` line. Those are
/// split on unquoted spaces, so an argument containing one is double-quoted.
///
/// Limitation: embedded `"`, `$`, `` ` ``, or `\` are not escaped. Arguments
/// containing them will still break the command line.
///
/// Caller owns the returned slice.
pub fn commandLine(allocator: std.mem.Allocator, args: []const []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    for (args, 0..) |arg, i| {
        const quote = if (std.mem.indexOfScalar(u8, arg, ' ') != null) "\"" else "";
        if (i > 0) try line.append(allocator, ' ');
        try line.print(allocator, "{s}{s}{s}", .{ quote, arg, quote });
    }
    return line.toOwnedSlice(allocator);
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

test "commandLine: joins arguments, quoting only those with spaces" {
    const alloc = std.testing.allocator;
    const line = try commandLine(alloc, &.{ "/usr/bin/aerogel", "--config", "/home/me/My Apps/app.json" });
    defer alloc.free(line);
    try std.testing.expectEqualStrings("/usr/bin/aerogel --config \"/home/me/My Apps/app.json\"", line);
}
