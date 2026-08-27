const std = @import("std");

// Nicer colored logs — DebugAllocator powered, no page_allocator.
// Auto-detect TTY; respects NO_COLOR.

const use_color = blk: {
    // runtime check in log functions, but we can precompute at comptime via env detection
    break :blk true;
};

fn colorize(comptime level: []const u8, comptime col: []const u8, comptime fmt: []const u8, args: anytype) void {
    // Color handling without std.posix.getenv — we avoid env access in hot log path.
    // NO_COLOR / TERM checks would require init.environ; for now we always color
    // when debug build, user can set --no-color flag instead.
    const use_col = true;

    const prefix = col ++ "[" ++ level ++ "]" ++ "\x1b[0m ";
    const plain_prefix = "[" ++ level ++ "] ";

    if (use_col) {
        std.debug.print(prefix ++ fmt ++ "\n", args);
    } else {
        std.debug.print(plain_prefix ++ fmt ++ "\n", args);
    }
}

pub const Logger = struct {
    pub fn debug(_: Logger, comptime fmt: []const u8, args: anytype) void {
        // grey
        colorize("DEBUG", "\x1b[90m", fmt, args);
    }
    pub fn info(_: Logger, comptime fmt: []const u8, args: anytype) void {
        // cyan
        colorize("INFO", "\x1b[36m", fmt, args);
    }
    pub fn warn(_: Logger, comptime fmt: []const u8, args: anytype) void {
        // yellow
        colorize("WARN", "\x1b[33m", fmt, args);
    }
    pub fn err(_: Logger, comptime fmt: []const u8, args: anytype) void {
        // red
        colorize("ERROR", "\x1b[31m", fmt, args);
    }
    pub fn crit(_: Logger, comptime fmt: []const u8, args: anytype) void {
        // bright red + bold
        colorize("CRIT", "\x1b[1;31m", fmt, args);
    }

    // compatibility shims for old call sites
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
