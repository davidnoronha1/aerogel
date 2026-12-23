const std = @import("std");

fn logLine(comptime level: []const u8, comptime color: []const u8, comptime fmt: []const u8, args: anytype) void {
    std.debug.print("\x1b[" ++ color ++ "m[" ++ level ++ "]\x1b[0m " ++ fmt ++ "\n", args);
}

pub const Logger = struct {
    pub fn debug(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logLine("DEBUG", "90", fmt, args);
    }
    pub fn info(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logLine("INFO", "36", fmt, args);
    }
    pub fn warn(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logLine("WARN", "33", fmt, args);
    }
    pub fn err(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logLine("ERROR", "31", fmt, args);
    }
};

pub const logger = Logger{};
