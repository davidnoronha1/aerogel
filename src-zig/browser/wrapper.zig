//! Generic browser wrapper command support.
//!
//! A wrapper runs the browser executable as:
//!   `<wrapper argv...> <browser path> <browser args...>`
//!
//! Configuration comes only from `AEROGEL_BROWSER_WRAPPER` or the CLI flag
//! `--browser-wrapper` (the flag wins, even when explicitly empty). App config
//! files (`aerogel.cfg.json`) deliberately cannot set it.
//!
//! Format: whitespace-separated argv tokens, never passed to a shell.
//!   - Single quotes `'...'`: all characters are literal.
//!   - Double quotes `"..."`: `\"` and `\\` are unescaped; all other characters
//!     (including `$`, `~`, `*`, `|`, and other backslashes) remain literal.
//!   - Unquoted `\x`: escapes the next character (e.g. `\ ` for a space).
//!   - Empty quoted arguments (e.g. `""`) are preserved except as `argv[0]`.
//!   - An empty or whitespace-only value means "no wrapper".
//!   - No environment-variable, tilde, or glob expansion is performed.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const log_mod = @import("../util/log.zig");

pub const ENV_VAR = "AEROGEL_BROWSER_WRAPPER";
pub const ARGS_ENV_VAR = "AEROGEL_BROWSER_ARGS";

/// Selects between a browser wrapper command (non-empty executable resolved on
/// PATH) and extra browser arguments (arbitrary argv tokens, no lookup).
pub const Kind = enum {
    wrapper,
    args,

    pub fn envVar(self: Kind) []const u8 {
        return switch (self) {
            .wrapper => ENV_VAR,
            .args => ARGS_ENV_VAR,
        };
    }
};

pub const ParseError = error{
    UnclosedQuote,
    TrailingBackslash,
    EmptyWrapperExecutable,
    OutOfMemory,
};

pub const ResolveError = error{
    BrowserWrapperNotFound,
    BrowserWrapperNotExecutable,
    OutOfMemory,
};

/// Select the raw value for `kind`: explicit flag always wins over env
/// (including an explicit empty string `""` to disable an env-configured value).
pub fn selectRaw(flag: ?[]const u8, environ: *const std.process.Environ.Map, kind: Kind) ?[]const u8 {
    return flag orelse environ.get(kind.envVar());
}

/// Split a wrapper command or extra browser args string into argv tokens
/// without invoking a shell. Returns `null` when `raw` is empty or
/// whitespace-only. Caller owns the returned slice and every token string
/// (free with `freeArgv`).
pub fn parse(allocator: std.mem.Allocator, raw: []const u8, kind: Kind) ParseError!?[][]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var tokens: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (tokens.items) |tok| allocator.free(tok);
        tokens.deinit(allocator);
    }

    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(allocator);

    var i: usize = 0;
    while (i < trimmed.len) {
        while (i < trimmed.len and std.ascii.isWhitespace(trimmed[i])) : (i += 1) {}
        if (i >= trimmed.len) break;

        token.clearRetainingCapacity();

        while (i < trimmed.len) {
            const c = trimmed[i];
            if (std.ascii.isWhitespace(c)) {
                break;
            } else if (c == '\'') {
                i += 1;
                const end = std.mem.indexOfScalarPos(u8, trimmed, i, '\'') orelse return error.UnclosedQuote;
                try token.appendSlice(allocator, trimmed[i..end]);
                i = end + 1;
            } else if (c == '"') {
                i += 1;
                var closed = false;
                while (i < trimmed.len) {
                    const dc = trimmed[i];
                    if (dc == '"') {
                        i += 1;
                        closed = true;
                        break;
                    }
                    if (dc == '\\' and i + 1 < trimmed.len) {
                        const next = trimmed[i + 1];
                        if (next == '"' or next == '\\') {
                            try token.append(allocator, next);
                            i += 2;
                            continue;
                        }
                    }
                    try token.append(allocator, dc);
                    i += 1;
                }
                if (!closed) return error.UnclosedQuote;
            } else if (c == '\\') {
                if (i + 1 >= trimmed.len) return error.TrailingBackslash;
                try token.append(allocator, trimmed[i + 1]);
                i += 2;
            } else {
                try token.append(allocator, c);
                i += 1;
            }
        }

        const dup = try allocator.dupe(u8, token.items);
        errdefer allocator.free(dup);
        try tokens.append(allocator, dup);
    }

    if (tokens.items.len == 0) return null;
    if (kind == .wrapper and tokens.items[0].len == 0) return error.EmptyWrapperExecutable;
    return try tokens.toOwnedSlice(allocator);
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |tok| allocator.free(tok);
    allocator.free(argv);
}

/// Resolve the wrapper executable (`argv[0]`) to an absolute, existing,
/// executable file path. Paths containing a separator are resolved relative to
/// the current working directory; bare names are searched in `$PATH` only.
pub fn resolveExecutable(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    exe: []const u8,
) ResolveError![]u8 {
    return platform.process.findProgram(allocator, io, environ.get("PATH"), exe) catch |err| switch (err) {
        error.NotFound => {
            log_mod.logger.err("Browser wrapper not found: '{s}'", .{exe});
            return error.BrowserWrapperNotFound;
        },
        error.NotExecutable => {
            log_mod.logger.err("Browser wrapper is not executable: '{s}'", .{exe});
            return error.BrowserWrapperNotExecutable;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Select (`flag` wins over `kind.envVar()`), parse into argv, and for
/// `.wrapper` resolve `argv[0]` to an executable path. Returns `null` when
/// unset or empty.
pub fn parseFromEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    flag: ?[]const u8,
    kind: Kind,
) (ParseError || ResolveError)!?[][]const u8 {
    const raw = selectRaw(flag, environ, kind) orelse return null;
    const argv = (parse(allocator, raw, kind) catch |err| {
        log_mod.logger.err("Invalid browser {s} '{s}': {s}", .{ @tagName(kind), raw, @errorName(err) });
        return err;
    }) orelse return null;
    if (kind != .wrapper) return argv;
    errdefer freeArgv(allocator, argv);

    const resolved = try resolveExecutable(allocator, io, environ, argv[0]);
    allocator.free(argv[0]);
    argv[0] = resolved;
    return argv;
}

/// Element-wise equality for optional wrapper argv slices.
/// `null` and empty slices are treated as equal ("no wrapper").
pub fn argvEqual(a: ?[]const []const u8, b: ?[]const []const u8) bool {
    const sa = a orelse &.{};
    const sb = b orelse &.{};
    if (sa.len != sb.len) return false;
    for (sa, sb) |ea, eb| {
        if (!std.mem.eql(u8, ea, eb)) return false;
    }
    return true;
}

/// Format an argv slice for logs and error messages (`"(none)"` when unset).
pub fn formatArgv(allocator: std.mem.Allocator, argv: ?[]const []const u8) ![]u8 {
    const s = argv orelse return allocator.dupe(u8, "(none)");
    if (s.len == 0) return allocator.dupe(u8, "(none)");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s, 0..) |arg, i| {
        if (i != 0) try out.append(allocator, ' ');
        const needs_quote = arg.len == 0 or
            std.mem.indexOfAny(u8, arg, " \t\r\n\"'") != null;
        if (needs_quote) try out.append(allocator, '"');
        for (arg) |ch| {
            if (ch == '"' or ch == '\\') try out.append(allocator, '\\');
            try out.append(allocator, ch);
        }
        if (needs_quote) try out.append(allocator, '"');
    }
    return out.toOwnedSlice(allocator);
}
