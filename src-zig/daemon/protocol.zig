//! Versioned JSON-line control protocol for the Aerogel daemon Unix socket.
//!
//! Each request is a single UTF-8 JSON object terminated by `\n`.
//! Each response is a single UTF-8 JSON object terminated by `\n`.
//!
//! Request format (`v = 1`):
//!   `{"v":1,"cmd":"ping"}`
//!   `{"v":1,"cmd":"list"}`
//!   `{"v":1,"cmd":"shutdown"}`
//!   `{"v":1,"cmd":"launch","configPath":"...","appDir":"...","variant":"...","argv":["..."],"cwd":"...","env":{"K":"V"},"instanceKey":"..."}`

const std = @import("std");
const platform = @import("../platform/platform.zig");
const time_mod = @import("../util/time.zig");

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

pub const Command = enum {
    ping,
    list,
    launch,
    window,
    close,
    shutdown,
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// Wire representation of a launcher-resolved file argument. `path` is
/// canonical and absolute (resolved and opened by the client against its own
/// cwd/credentials); the daemon re-opens it and grants a `/_aerogel/file/<token>`
/// capability before the window navigates.
pub const LaunchFile = struct {
    path: []const u8,
    read: bool = true,
    write: bool = false,
};

/// Wire representation of a control request. Parsed via `std.json`.
pub const Request = struct {
    v: u32 = PROTOCOL_VERSION,
    cmd: []const u8,
    configPath: ?[]const u8 = null,
    appDir: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    env: ?std.json.ArrayHashMap([]const u8) = null,
    instanceKey: ?[]const u8 = null,
    targetId: ?[]const u8 = null,
    url: ?[]const u8 = null,
    desktop: ?@import("../desktop.zig").Rule = null,
    /// Explicitly requested files the launcher resolved and verified. Optional;
    /// omitted when empty (and when older clients send no explicit grants).
    /// Bare `argv` entries are never promoted to grants by the client.
    files: ?[]const LaunchFile = null,
};

pub const ParsedRequest = struct {
    parsed: std.json.Parsed(Request),
    command: Command,

    pub fn value(self: *const ParsedRequest) *const Request {
        return &self.parsed.value;
    }

    pub fn deinit(self: *ParsedRequest) void {
        self.parsed.deinit();
    }
};

pub const ParseError = error{
    EmptyMessage,
    MessageTooLarge,
    InvalidJson,
    UnsupportedVersion,
    UnknownCommand,
    MissingLaunchTarget,
    MissingTargetId,
    MissingUrl,
    OutOfMemory,
};

/// Parse and validate a single JSON-line control request.
pub fn parseRequest(allocator: std.mem.Allocator, raw_line: []const u8) ParseError!ParsedRequest {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return error.EmptyMessage;
    if (line.len > MAX_MESSAGE_BYTES) return error.MessageTooLarge;

    var parsed = std.json.parseFromSlice(Request, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return error.InvalidJson;
    errdefer parsed.deinit();

    if (parsed.value.v != PROTOCOL_VERSION) {
        return error.UnsupportedVersion;
    }

    const cmd = std.meta.stringToEnum(Command, parsed.value.cmd) orelse {
        return error.UnknownCommand;
    };

    if (cmd == .launch) {
        const has_cfg = if (parsed.value.configPath) |p| p.len > 0 else false;
        const has_dir = if (parsed.value.appDir) |d| d.len > 0 else false;
        if (!has_cfg and !has_dir) {
            return error.MissingLaunchTarget;
        }
    } else if (cmd == .close) {
        const has_tid = if (parsed.value.targetId) |t| t.len > 0 else false;
        if (!has_tid) {
            return error.MissingTargetId;
        }
    } else if (cmd == .window) {
        const has_url = if (parsed.value.url) |u| u.len > 0 else false;
        if (!has_url) {
            return error.MissingUrl;
        }
    }

    return .{
        .parsed = parsed,
        .command = cmd,
    };
}

// ---------------------------------------------------------------------------
// Responses
// ---------------------------------------------------------------------------

pub const AppSummary = struct {
    appId: []const u8,
    origin: []const u8,
    windows: usize,
    nativeLoaded: bool,
    singleInstance: bool,
    unloadOnClose: bool,
    targets: []const []const u8 = &.{},
};

pub const PingResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    pid: i64,
    port: u16,
    browserAlive: bool,
    apps: usize,
    windows: usize,
    idleExitMs: u64,
    uptimeMs: i64,
    browserWrapper: ?[]const []const u8 = null,
    browserArgs: ?[]const []const u8 = null,
};

pub const ListResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    apps: []const AppSummary,
    browserWrapper: ?[]const []const u8 = null,
    browserArgs: ?[]const []const u8 = null,
};

pub const LaunchResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    appId: []const u8,
    origin: []const u8,
    url: []const u8,
    targetId: []const u8,
    reused: bool = false,
    windowIdentity: ?[]const u8 = null,
};

pub const WindowResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    targetId: []const u8,
};

pub const OkResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
};

pub const ErrorResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = false,
    code: []const u8,
    @"error": []const u8,
};

/// Generic response envelope for clients parsing any daemon reply.
pub const ClientResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = false,
    code: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    pid: ?i64 = null,
    port: ?u16 = null,
    browserAlive: ?bool = null,
    apps: ?std.json.Value = null,
    windows: ?usize = null,
    idleExitMs: ?u64 = null,
    uptimeMs: ?i64 = null,
    appId: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    url: ?[]const u8 = null,
    targetId: ?[]const u8 = null,
    reused: ?bool = null,
    browserWrapper: ?[]const []const u8 = null,
    browserArgs: ?[]const []const u8 = null,
    windowIdentity: ?[]const u8 = null,
    event: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Encoding and socket I/O
// ---------------------------------------------------------------------------

/// Encode any response or request struct as a single newline-terminated JSON line.
pub fn encodeLine(allocator: std.mem.Allocator, payload: anytype) ![]u8 {
    return std.fmt.allocPrint(allocator, "{f}\n", .{
        std.json.fmt(payload, .{ .emit_null_optional_fields = false }),
    });
}

/// Encode a launch request line from typed arguments.
pub fn encodeLaunchRequest(
    allocator: std.mem.Allocator,
    config_path: ?[]const u8,
    app_dir: ?[]const u8,
    variant: ?[]const u8,
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: []const EnvEntry,
    instance_key: ?[]const u8,
    files: []const LaunchFile,
) ![]u8 {
    var env_map: std.json.ArrayHashMap([]const u8) = .{};
    defer env_map.deinit(allocator);
    for (env) |entry| {
        try env_map.map.put(allocator, entry.key, entry.value);
    }

    const req = Request{
        .v = PROTOCOL_VERSION,
        .cmd = "launch",
        .configPath = config_path,
        .appDir = app_dir,
        .variant = variant,
        .argv = if (argv.len > 0) argv else null,
        .cwd = cwd,
        .env = if (env.len > 0) env_map else null,
        .instanceKey = instance_key,
        .files = if (files.len > 0) files else null,
    };
    return encodeLine(allocator, req);
}

/// Environment variable names forwarded by default from launchers to the daemon.
pub const DEFAULT_ENV_ALLOWLIST = [_][]const u8{
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TERM",
    "HOME",
    "USER",
    "TMPDIR",
    "DISPLAY",
    "WAYLAND_DISPLAY",
    "XDG_RUNTIME_DIR",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_TYPE",
    "XDG_DATA_HOME",
    "XDG_CONFIG_HOME",
};

/// Extract the safe default env subset from `environ`. Caller owns the slice.
pub fn collectEnvSubset(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    extra_keys: []const []const u8,
) ![]EnvEntry {
    var entries: std.ArrayList(EnvEntry) = .empty;
    errdefer entries.deinit(allocator);

    for (DEFAULT_ENV_ALLOWLIST) |k| {
        if (environ.get(k)) |val| {
            try entries.append(allocator, .{ .key = k, .value = val });
        }
    }
    for (extra_keys) |k| {
        var dup = false;
        for (entries.items) |existing| {
            if (std.mem.eql(u8, existing.key, k)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (environ.get(k)) |val| {
            try entries.append(allocator, .{ .key = k, .value = val });
        }
    }
    return entries.toOwnedSlice(allocator);
}

/// What ends a wait for the other side; by default nothing does.
pub const Wait = struct {
    /// Setting it ends the wait with `error.Stopped`.
    stop_flag: ?*const std.atomic.Value(bool) = null,
    /// After this long for the whole line, `error.TimedOut`.
    timeout_ms: ?i64 = null,
};

/// Read a single `\n`-terminated line from a handle up to `max_bytes`; null at
/// end of stream.
pub fn readLineFd(
    allocator: std.mem.Allocator,
    fd: platform.Handle,
    max_bytes: usize,
    wait: Wait,
) !?[]u8 {
    const deadline = if (wait.timeout_ms) |ms| time_mod.milliTimestamp() + ms else null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var chunk: [1]u8 = undefined;
    while (buf.items.len < max_bytes) {
        if (wait.stop_flag != null or deadline != null) {
            if (wait.stop_flag) |flag| if (flag.load(.acquire)) return error.Stopped;
            if (deadline) |at| if (time_mod.milliTimestamp() >= at) return error.TimedOut;
            var pfd = [_]platform.event.PollFd{platform.event.pollFd(fd, platform.event.POLL.IN)};
            const ready = platform.event.poll(&pfd, 100) catch |err| {
                if (err == error.Interrupted) continue;
                return error.ReadFailed;
            };
            if (ready == 0) continue;
        }
        const n = platform.handle.read(fd, &chunk) catch return error.ReadFailed;
        if (n == 0) {
            if (buf.items.len == 0) return null;
            break;
        }
        if (chunk[0] == '\n') break;
        try buf.append(allocator, chunk[0]);
    }
    if (buf.items.len >= max_bytes) return error.MessageTooLarge;
    return try buf.toOwnedSlice(allocator);
}

/// `path` made absolute against `cwd` (the current directory if null). An
/// absolute path is copied as it is.
pub fn absolutePath(allocator: std.mem.Allocator, cwd: ?[]const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return std.fs.path.resolve(allocator, &.{ cwd orelse ".", path });
}
