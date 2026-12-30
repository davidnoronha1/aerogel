//! What launchers and the daemon say to each other: `message.zig` messages, one per line, over
//! the daemon's Unix socket. The methods are the fields of `Command`.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const message = @import("../protocol/message.zig");
const time_mod = @import("../util/time.zig");
const preview = @import("../files/preview.zig");

pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

/// A connection and the request on it, which the reply names.
pub const Client = struct {
    fd: platform.Handle = platform.invalid_handle,
    id: ?u32 = null,

    pub fn connected(self: Client) bool {
        return platform.handle.isValid(self.fd);
    }
};

pub const Command = enum {
    ping,
    list,
    launch,
    window,
    close,
    shutdown,
    @"hub.list",
    @"hub.get",
    @"hub.set",
    @"hub.send",
    @"hub.subscribe",
    @"files.search",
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

/// The `params` of every method; each uses some of them.
pub const Params = struct {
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
    channel: ?[]const u8 = null,
    value: ?std.json.Value = null,
    /// Explicitly requested files the launcher resolved and verified. Optional;
    /// omitted when empty (and when older clients send no explicit grants).
    /// Bare `argv` entries are never promoted to grants by the client.
    files: ?[]const LaunchFile = null,
    /// For `files.search`: canonical folders to search in.
    roots: ?[]const []const u8 = null,
    maxDepth: ?u32 = null,
    query: ?[]const u8 = null,
    limit: ?u32 = null,
};

const Request = struct { id: ?u32 = null, method: []const u8, params: Params = .{} };

pub const ParsedRequest = struct {
    parsed: std.json.Parsed(Request),
    command: Command,

    pub fn id(self: *const ParsedRequest) ?u32 {
        return self.parsed.value.id;
    }

    pub fn value(self: *const ParsedRequest) *const Params {
        return &self.parsed.value.params;
    }

    pub fn deinit(self: *ParsedRequest) void {
        self.parsed.deinit();
    }
};

pub const ParseError = error{
    EmptyMessage,
    MessageTooLarge,
    InvalidJson,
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

    const cmd = std.meta.stringToEnum(Command, parsed.value.method) orelse {
        return error.UnknownCommand;
    };

    if (cmd == .launch) {
        const has_cfg = if (parsed.value.params.configPath) |p| p.len > 0 else false;
        const has_dir = if (parsed.value.params.appDir) |d| d.len > 0 else false;
        if (!has_cfg and !has_dir) {
            return error.MissingLaunchTarget;
        }
    } else if (cmd == .close) {
        const has_tid = if (parsed.value.params.targetId) |t| t.len > 0 else false;
        if (!has_tid) {
            return error.MissingTargetId;
        }
    } else if (cmd == .window) {
        const has_url = if (parsed.value.params.url) |u| u.len > 0 else false;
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
// Results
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

pub const PingResult = struct {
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

pub const ListResult = struct {
    apps: []const AppSummary,
    browserWrapper: ?[]const []const u8 = null,
    browserArgs: ?[]const []const u8 = null,
};

pub const LaunchResult = struct {
    appId: []const u8,
    origin: []const u8,
    url: []const u8,
    targetId: []const u8,
    reused: bool = false,
    windowIdentity: ?[]const u8 = null,
};

pub const WindowResult = struct {
    targetId: []const u8,
};

/// A file or folder that `files.search` found.
pub const FoundFile = struct {
    path: []const u8,
    size: u64,
    mtimeMs: i64,
    kind: preview.Kind,
};

/// Any result, for clients; only the fields of the one asked for are set.
pub const Result = struct {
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
    channel: ?[]const u8 = null,
    value: ?std.json.Value = null,
    channels: ?std.json.Value = null,
    connected: ?bool = null,
    sent: ?usize = null,
    ok: ?bool = null,
    updatedAtMs: ?i64 = null,
    found: ?[]const FoundFile = null,
};

pub const Reply = message.Reply(Result);

/// The event that ends a `window` connection.
pub const closed_event = "closed";

// ---------------------------------------------------------------------------
// Encoding and socket I/O
// ---------------------------------------------------------------------------

/// Any value as a line of JSON. Caller frees.
pub fn encodeLine(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    return std.fmt.allocPrint(allocator, "{f}\n", .{
        std.json.fmt(value, .{ .emit_null_optional_fields = false }),
    });
}

/// A request, which is the only one on its connection. Caller frees.
pub fn encodeRequest(allocator: std.mem.Allocator, method: Command, params: Params) ![]u8 {
    return encodeLine(allocator, Request{ .id = 1, .method = @tagName(method), .params = params });
}

/// `env` as the JSON object of `Params.env`.
pub fn envMap(arena: std.mem.Allocator, env: []const EnvEntry) !?std.json.ArrayHashMap([]const u8) {
    if (env.len == 0) return null;
    var map: std.json.ArrayHashMap([]const u8) = .{};
    for (env) |entry| try map.map.put(arena, entry.key, entry.value);
    return map;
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
    /// Nothing follows the line, so more than a byte at a time may be read.
    only_line: bool = false,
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

    var chunk_buf: [4096]u8 = undefined;
    const chunk = if (wait.only_line) &chunk_buf else chunk_buf[0..1];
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
        const n = platform.handle.read(fd, chunk) catch return error.ReadFailed;
        if (n == 0) {
            if (buf.items.len == 0) return null;
            break;
        }
        const end = std.mem.indexOfScalar(u8, chunk[0..n], '\n');
        try buf.appendSlice(allocator, chunk[0 .. end orelse n]);
        if (end != null) break;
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
