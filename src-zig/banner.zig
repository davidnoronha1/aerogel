//! The start-up banner of the `aerogel` and `aerogel-tool` command lines.

const std = @import("std");
const builtin = @import("builtin");

pub const version = "0.0.1";

/// `title` names the program, e.g. "Aerogel".
pub fn print(comptime title: []const u8) void {
    const esc = "\x1b";
    std.debug.print(
        \\{s}[38;5;51m    ___    ______ ____   ____   ______ ______ __   {s}[0m
        \\{s}[38;5;45m   /   |  / ____// __ \ / __ \ / ____// ____// /   {s}[0m
        \\{s}[38;5;39m  / /| | / __/  / /_/ // / / // / __ / __/  / /    {s}[0m
        \\{s}[38;5;33m / ___ |/ /___ / _, _// /_/ // /_/ // /___ / /___  {s}[0m
        \\{s}[38;5;27m/_/  |_/_____//_/ |_| \____/ \____//_____//_____/  {s}[0m
        \\
        \\  {s}[1m
    ++ title ++
        \\{s}[0m v{s} {s}[90m•{s}[0m Built with {s}[38;5;214mZig {s}{s}[0m
        \\
    , .{
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        version,                    esc,
        esc,                        esc,
        builtin.zig_version_string, esc,
    });
}
