const std = @import("std");

pub const Color = enum(u4) {
    black = 0,
    red = 1,
    green = 2,
    yellow = 3,
    blue = 4,
    magenta = 5,
    cyan = 6,
    white = 7,
    default = 9,
};

pub const Style = packed struct(u8) {
    color: Color = .default,
    bright: bool = false,
    dim: bool = false,
    bold: bool = false,
    _pad: u1 = 0,

    pub fn escapeCode(self: Style) []const u8 {
        return switch (self.color) {
            .black => if (self.bright) "\x1b[90m" else "\x1b[30m",
            .red => if (self.bold or self.bright) "\x1b[1;31m" else "\x1b[31m",
            .green => if (self.bright) "\x1b[92m" else "\x1b[32m",
            .yellow => if (self.bright) "\x1b[93m" else "\x1b[33m",
            .blue => if (self.bright) "\x1b[94m" else "\x1b[34m",
            .magenta => if (self.bright) "\x1b[95m" else "\x1b[35m",
            .cyan => if (self.bright) "\x1b[96m" else "\x1b[36m",
            .white => if (self.bright) "\x1b[97m" else "\x1b[37m",
            .default => if (self.dim) "\x1b[2m" else if (self.bold) "\x1b[1m" else "\x1b[0m",
        };
    }
};

const reset_code = "\x1b[0m";

fn logStyled(comptime level_name: []const u8, comptime style: Style, comptime fmt: []const u8, args: anytype) void {
    const prefix = comptime style.escapeCode() ++ "[" ++ level_name ++ "]" ++ reset_code ++ " ";
    std.debug.print(prefix ++ fmt ++ "\n", args);
}

pub const Logger = struct {
    pub fn debug(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logStyled("DEBUG", .{ .color = .black, .bright = true }, fmt, args);
    }
    pub fn info(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logStyled("INFO", .{ .color = .cyan }, fmt, args);
    }
    pub fn warn(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logStyled("WARN", .{ .color = .yellow }, fmt, args);
    }
    pub fn err(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logStyled("ERROR", .{ .color = .red }, fmt, args);
    }
    pub fn crit(_: Logger, comptime fmt: []const u8, args: anytype) void {
        logStyled("CRIT", .{ .color = .red, .bold = true }, fmt, args);
    }

    pub fn LogDebug(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.debug(fmt, args);
    }
    pub fn LogInformation(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.info(fmt, args);
    }
    pub fn LogWarning(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.warn(fmt, args);
    }
    pub fn LogError(self: Logger, comptime fmt: []const u8, args: anytype) void {
        self.err(fmt, args);
    }
};

pub const logger = Logger{};
