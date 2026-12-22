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

/// Select the raw wrapper specification: explicit flag always wins over env
/// (including an explicit empty string `""` to disable an env-configured wrapper).
pub fn selectRaw(flag: ?[]const u8, environ: *const std.process.Environ.Map) ?[]const u8 {
    if (flag) |f| return f;
    return environ.get(ENV_VAR);
}

/// Select raw extra browser args: explicit flag always wins over
/// `AEROGEL_BROWSER_ARGS` (including an explicit empty string `""`).
pub fn selectRawArgs(flag: ?[]const u8, environ: *const std.process.Environ.Map) ?[]const u8 {
    if (flag) |f| return f;
    return environ.get(ARGS_ENV_VAR);
}

/// Split a wrapper command string into argv tokens without invoking a shell.
/// Returns `null` when `raw` is empty or whitespace-only. Caller owns the
/// returned slice and every token string (free with `freeArgv`).
pub fn parse(allocator: std.mem.Allocator, raw: []const u8) ParseError!?[][]const u8 {
    return parseInner(allocator, raw, true);
}

/// Split extra browser arguments using the same argv syntax as wrappers,
/// without requiring `argv[0]` to be non-empty.
pub fn parseArgs(allocator: std.mem.Allocator, raw: []const u8) ParseError!?[][]const u8 {
    return parseInner(allocator, raw, false);
}

/// Select (`flag` wins over `AEROGEL_BROWSER_ARGS`) and parse extra browser
/// arguments without resolving executables. Returns `null` when unset/empty.
pub fn parseArgsFromEnv(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    flag: ?[]const u8,
) ParseError!?[][]const u8 {
    const raw = selectRawArgs(flag, environ) orelse return null;
    return parseArgs(allocator, raw) catch |err| {
        log_mod.logger.err("Invalid browser args '{s}': {s}", .{ raw, @errorName(err) });
        return err;
    };
}

fn parseInner(allocator: std.mem.Allocator, raw: []const u8, require_first_non_empty: bool) ParseError!?[][]const u8 {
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
                var closed = false;
                while (i < trimmed.len) : (i += 1) {
                    if (trimmed[i] == '\'') {
                        i += 1;
                        closed = true;
                        break;
                    }
                    try token.append(allocator, trimmed[i]);
                }
                if (!closed) return error.UnclosedQuote;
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
    if (require_first_non_empty and tokens.items[0].len == 0) return error.EmptyWrapperExecutable;
    return try tokens.toOwnedSlice(allocator);
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |tok| allocator.free(tok);
    allocator.free(argv);
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn checkExecutablePath(io: std.Io, path: []const u8) ResolveError!void {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch {
        return error.BrowserWrapperNotFound;
    };
    if (isDirectory(io, path)) {
        return error.BrowserWrapperNotExecutable;
    }
    std.Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch {
        return error.BrowserWrapperNotExecutable;
    };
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
    if (exe.len == 0) return error.BrowserWrapperNotFound;

    const has_sep = std.mem.indexOfAny(u8, exe, &.{ '/', std.fs.path.sep }) != null;
    if (has_sep) {
        const abs = if (std.fs.path.isAbsolute(exe))
            try allocator.dupe(u8, exe)
        else
            std.fs.path.resolve(allocator, &.{exe}) catch return error.OutOfMemory;
        errdefer allocator.free(abs);

        checkExecutablePath(io, abs) catch |err| {
            switch (err) {
                error.BrowserWrapperNotFound => log_mod.logger.err("Browser wrapper not found: '{s}'", .{abs}),
                error.BrowserWrapperNotExecutable => log_mod.logger.err("Browser wrapper is not executable: '{s}'", .{abs}),
                error.OutOfMemory => {},
            }
            return err;
        };
        return abs;
    }

    const path_env = environ.get("PATH") orelse {
        log_mod.logger.err("Browser wrapper '{s}' not found (PATH is unset)", .{exe});
        return error.BrowserWrapperNotFound;
    };

    var found_non_exec = false;
    var it = std.mem.splitScalar(u8, path_env, platform.process.path_list_separator);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const abs_dir = if (std.fs.path.isAbsolute(dir))
            dir
        else
            std.fs.path.resolve(allocator, &.{dir}) catch continue;
        defer if (!std.fs.path.isAbsolute(dir)) allocator.free(abs_dir);

        const candidate = std.fs.path.join(allocator, &.{ abs_dir, exe }) catch return error.OutOfMemory;
        if (checkExecutablePath(io, candidate)) {
            return candidate;
        } else |err| {
            allocator.free(candidate);
            switch (err) {
                error.BrowserWrapperNotExecutable => found_non_exec = true,
                error.BrowserWrapperNotFound => {},
                error.OutOfMemory => return error.OutOfMemory,
            }
        }
    }

    if (found_non_exec) {
        log_mod.logger.err("Browser wrapper '{s}' was found in PATH but is not executable", .{exe});
        return error.BrowserWrapperNotExecutable;
    }
    log_mod.logger.err("Browser wrapper '{s}' not found in PATH", .{exe});
    return error.BrowserWrapperNotFound;
}

/// Select (`flag` wins over `AEROGEL_BROWSER_WRAPPER`), parse into argv, and
/// resolve `argv[0]` to an executable path. Returns `null` when unset/empty.
pub fn parseAndResolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    flag: ?[]const u8,
) !?[][]const u8 {
    const raw = selectRaw(flag, environ) orelse return null;
    const argv = (parse(allocator, raw) catch |err| {
        log_mod.logger.err("Invalid browser wrapper '{s}': {s}", .{ raw, @errorName(err) });
        return err;
    }) orelse return null;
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

/// Build `[wrapper_argv..., browser_argv...]` (or just a copy of `browser_argv`
/// when `wrapper_argv` is null or empty). Elements are borrowed.
pub fn prependArgv(
    allocator: std.mem.Allocator,
    wrapper_argv: ?[]const []const u8,
    browser_argv: []const []const u8,
) ![]const []const u8 {
    const w = wrapper_argv orelse &.{};
    const out = try allocator.alloc([]const u8, w.len + browser_argv.len);
    for (w, 0..) |arg, i| out[i] = arg;
    for (browser_argv, 0..) |arg, i| out[w.len + i] = arg;
    return out;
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

// ============================================================
// Tests
// ============================================================

test "wrapper: selectRaw prefers flag over env (including explicit empty)" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), selectRaw(null, &env));

    try env.put(ENV_VAR, "/env/wrap --a");
    try std.testing.expectEqualStrings("/env/wrap --a", selectRaw(null, &env).?);
    try std.testing.expectEqualStrings("/flag/wrap --b", selectRaw("/flag/wrap --b", &env).?);
    try std.testing.expectEqualStrings("", selectRaw("", &env).?);
}

test "wrapper: parse splits whitespace, quotes, and escapes without shell expansion" {
    const alloc = std.testing.allocator;

    // Empty / whitespace-only -> null
    try std.testing.expectEqual(@as(?[][]const u8, null), try parse(alloc, ""));
    try std.testing.expectEqual(@as(?[][]const u8, null), try parse(alloc, "   \t\r\n  "));

    // Simple command and args
    {
        const argv = (try parse(alloc, "  /usr/bin/wrap   --flag=1  value ")).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 3), argv.len);
        try std.testing.expectEqualStrings("/usr/bin/wrap", argv[0]);
        try std.testing.expectEqualStrings("--flag=1", argv[1]);
        try std.testing.expectEqualStrings("value", argv[2]);
    }

    // Quotes, escapes, literal shell metacharacters, empty non-zero arg
    {
        const argv = (try parse(alloc, "'/opt/my wrap/bin' \"a\\\"b\\\\c\\n\" \"$HOME\" '' a\\ b")).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 5), argv.len);
        try std.testing.expectEqualStrings("/opt/my wrap/bin", argv[0]);
        try std.testing.expectEqualStrings("a\"b\\c\\n", argv[1]);
        try std.testing.expectEqualStrings("$HOME", argv[2]);
        try std.testing.expectEqualStrings("", argv[3]);
        try std.testing.expectEqualStrings("a b", argv[4]);
    }

    // Shell operators stay literal tokens, never interpreted
    {
        const argv = (try parse(alloc, "/bin/wrap; echo $(id) ~/*")).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 4), argv.len);
        try std.testing.expectEqualStrings("/bin/wrap;", argv[0]);
        try std.testing.expectEqualStrings("echo", argv[1]);
        try std.testing.expectEqualStrings("$(id)", argv[2]);
        try std.testing.expectEqualStrings("~/*", argv[3]);
    }

    // Single quotes preserve backslashes verbatim
    {
        const argv = (try parse(alloc, "/bin/wrap 'x\\y\"z'")).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqualStrings("x\\y\"z", argv[1]);
    }

    // Adjacent quoted and unquoted segments merge into one token
    {
        const argv = (try parse(alloc, "wrap --dir=\"/tmp/a b\"/sub")).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 2), argv.len);
        try std.testing.expectEqualStrings("--dir=/tmp/a b/sub", argv[1]);
    }
}

test "wrapper: parse rejects malformed syntax and empty executable" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnclosedQuote, parse(alloc, "/bin/wrap 'unterminated"));
    try std.testing.expectError(error.UnclosedQuote, parse(alloc, "/bin/wrap \"unterminated"));
    try std.testing.expectError(error.TrailingBackslash, parse(alloc, "/bin/wrap \\"));
    try std.testing.expectError(error.EmptyWrapperExecutable, parse(alloc, "\"\" --flag"));
    try std.testing.expectError(error.EmptyWrapperExecutable, parse(alloc, "''"));
}

test "wrapper: resolveExecutable finds executable paths and rejects missing or non-exec" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/good", .data = "#!/bin/sh\n" });
    try tmp.dir.setFilePermissions(io, "bin/good", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/noexec", .data = "#!/bin/sh\n" });
    try tmp.dir.setFilePermissions(io, "bin/noexec", .fromMode(0o644), .{});

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const bin_abs = try std.fs.path.join(alloc, &.{ dir_abs, "bin" });
    defer alloc.free(bin_abs);
    const good_abs = try std.fs.path.join(alloc, &.{ bin_abs, "good" });
    defer alloc.free(good_abs);
    const noexec_abs = try std.fs.path.join(alloc, &.{ bin_abs, "noexec" });
    defer alloc.free(noexec_abs);
    const missing_abs = try std.fs.path.join(alloc, &.{ bin_abs, "missing" });
    defer alloc.free(missing_abs);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", bin_abs);

    // Absolute executable path
    {
        const resolved = try resolveExecutable(alloc, io, &env, good_abs);
        defer alloc.free(resolved);
        try std.testing.expectEqualStrings(good_abs, resolved);
    }

    // Bare name resolved from PATH
    {
        const resolved = try resolveExecutable(alloc, io, &env, "good");
        defer alloc.free(resolved);
        try std.testing.expectEqualStrings(good_abs, resolved);
    }

    // Missing path and missing bare name
    try std.testing.expectError(error.BrowserWrapperNotFound, resolveExecutable(alloc, io, &env, missing_abs));
    try std.testing.expectError(error.BrowserWrapperNotFound, resolveExecutable(alloc, io, &env, "does-not-exist-anywhere"));

    // Non-executable file and directory
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, noexec_abs));
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, "noexec"));
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, bin_abs));
}

test "wrapper: argvEqual, prependArgv, and formatArgv" {
    const alloc = std.testing.allocator;

    const a = [_][]const u8{ "/bin/wrap", "--flag" };
    const b = [_][]const u8{ "/bin/wrap", "--flag" };
    const c = [_][]const u8{ "/bin/wrap", "--other" };
    const empty = [_][]const u8{};

    try std.testing.expect(argvEqual(null, null));
    try std.testing.expect(argvEqual(null, &empty));
    try std.testing.expect(argvEqual(&a, &b));
    try std.testing.expect(!argvEqual(&a, &c));
    try std.testing.expect(!argvEqual(&a, null));

    const browser = [_][]const u8{ "/usr/bin/chromium", "--remote-debugging-pipe" };
    const combined = try prependArgv(alloc, &a, &browser);
    defer alloc.free(combined);
    try std.testing.expectEqual(@as(usize, 4), combined.len);
    try std.testing.expectEqualStrings("/bin/wrap", combined[0]);
    try std.testing.expectEqualStrings("--flag", combined[1]);
    try std.testing.expectEqualStrings("/usr/bin/chromium", combined[2]);
    try std.testing.expectEqualStrings("--remote-debugging-pipe", combined[3]);

    const none_str = try formatArgv(alloc, null);
    defer alloc.free(none_str);
    try std.testing.expectEqualStrings("(none)", none_str);

    const quoted_str = try formatArgv(alloc, &.{ "/my wrap/bin", "--k=v" });
    defer alloc.free(quoted_str);
    try std.testing.expectEqualStrings("\"/my wrap/bin\" --k=v", quoted_str);
}

test "wrapper: selectRawArgs and parseArgs use wrapper syntax without executable check" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), selectRawArgs(null, &env));
    try env.put(ARGS_ENV_VAR, "--disable-gpu --in-process-gpu");
    try std.testing.expectEqualStrings("--disable-gpu --in-process-gpu", selectRawArgs(null, &env).?);
    try std.testing.expectEqualStrings("--flag=1", selectRawArgs("--flag=1", &env).?);
    try std.testing.expectEqualStrings("", selectRawArgs("", &env).?);

    try std.testing.expectEqual(@as(?[][]const u8, null), try parseArgs(alloc, "   "));
    const args = (try parseArgs(alloc, "--disable-gpu '--label=a b' \"--x=\\\"y\\\"\"")).?;
    defer freeArgv(alloc, args);
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqualStrings("--disable-gpu", args[0]);
    try std.testing.expectEqualStrings("--label=a b", args[1]);
    try std.testing.expectEqualStrings("--x=\"y\"", args[2]);

    try std.testing.expectError(error.UnclosedQuote, parseArgs(alloc, "--x='oops"));
}
