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

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;

pub const Command = enum {
    ping,
    list,
    launch,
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
    }

    return .{
        .parsed = parsed,
        .command = cmd,
    };
}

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
};

pub const ListResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    apps: []const AppSummary,
};

pub const LaunchResponse = struct {
    v: u32 = PROTOCOL_VERSION,
    ok: bool = true,
    appId: []const u8,
    origin: []const u8,
    url: []const u8,
    targetId: []const u8,
    reused: bool = false,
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
};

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

/// Read a single `\n`-terminated line from a POSIX fd up to `max_bytes`.
pub fn readLineFd(allocator: std.mem.Allocator, fd: std.posix.fd_t, max_bytes: usize) !?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var chunk: [1]u8 = undefined;
    while (buf.items.len < max_bytes) {
        const n = std.c.read(fd, &chunk, 1);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) {
            if (buf.items.len == 0) {
                buf.deinit(allocator);
                return null;
            }
            break;
        }
        if (chunk[0] == '\n') break;
        try buf.append(allocator, chunk[0]);
    }
    if (buf.items.len >= max_bytes) {
        return error.MessageTooLarge;
    }
    return try buf.toOwnedSlice(allocator);
}

/// Write all bytes to a POSIX fd, retrying on EINTR.
pub fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

test "protocol: parse ping/list/shutdown" {
    const alloc = std.testing.allocator;
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"ping\"}\n");
        defer r.deinit();
        try std.testing.expectEqual(Command.ping, r.command);
    }
    {
        var r = try parseRequest(alloc, "  {\"v\":1,\"cmd\":\"list\"}  ");
        defer r.deinit();
        try std.testing.expectEqual(Command.list, r.command);
    }
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"shutdown\"}");
        defer r.deinit();
        try std.testing.expectEqual(Command.shutdown, r.command);
    }
}

test "protocol: parse launch request with args, env, and file grants" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"v":1,"cmd":"launch","configPath":"/apps/pdf/aerogel.cfg.json","argv":["/tmp/a.pdf"],"cwd":"/tmp","env":{"LANG":"en_US.UTF-8"},"instanceKey":"/tmp/a.pdf","files":[{"path":"/tmp/a.pdf","read":true,"write":true}]}
    ;
    var r = try parseRequest(alloc, raw);
    defer r.deinit();
    try std.testing.expectEqual(Command.launch, r.command);
    try std.testing.expectEqualStrings("/apps/pdf/aerogel.cfg.json", r.value().configPath.?);
    try std.testing.expectEqualStrings("/tmp", r.value().cwd.?);
    try std.testing.expectEqualStrings("/tmp/a.pdf", r.value().argv.?[0]);
    try std.testing.expectEqualStrings("/tmp/a.pdf", r.value().instanceKey.?);
    try std.testing.expectEqualStrings("en_US.UTF-8", r.value().env.?.map.get("LANG").?);
    const files = r.value().files.?;
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("/tmp/a.pdf", files[0].path);
    try std.testing.expect(files[0].read);
    try std.testing.expect(files[0].write);
}

test "protocol: encodeLaunchRequest round-trips cleanly" {
    const alloc = std.testing.allocator;
    const argv = [_][]const u8{ "file1.pdf", "--page=2" };
    const env = [_]EnvEntry{.{ .key = "DISPLAY", .value = ":0" }};
    const files = [_]LaunchFile{.{ .path = "/home/u/file1.pdf", .read = true, .write = false }};
    const line = try encodeLaunchRequest(alloc, "/x/aerogel.cfg.json", null, null, &argv, "/home/u", &env, null, &files);
    defer alloc.free(line);

    try std.testing.expect(line[line.len - 1] == '\n');
    var parsed = try parseRequest(alloc, line);
    defer parsed.deinit();
    try std.testing.expectEqual(Command.launch, parsed.command);
    try std.testing.expectEqualStrings("/x/aerogel.cfg.json", parsed.value().configPath.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.value().argv.?.len);
    try std.testing.expectEqualStrings("--page=2", parsed.value().argv.?[1]);
    try std.testing.expectEqualStrings(":0", parsed.value().env.?.map.get("DISPLAY").?);
    try std.testing.expectEqualStrings("/home/u/file1.pdf", parsed.value().files.?[0].path);
    try std.testing.expect(!parsed.value().files.?[0].write);
}

test "protocol: rejects bad version, unknown command, missing launch target, empty, invalid json" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.EmptyMessage, parseRequest(alloc, "   \n"));
    try std.testing.expectError(error.InvalidJson, parseRequest(alloc, "{not json"));
    try std.testing.expectError(error.UnsupportedVersion, parseRequest(alloc, "{\"v\":2,\"cmd\":\"ping\"}"));
    try std.testing.expectError(error.UnknownCommand, parseRequest(alloc, "{\"v\":1,\"cmd\":\"bogus\"}"));
    try std.testing.expectError(error.MissingLaunchTarget, parseRequest(alloc, "{\"v\":1,\"cmd\":\"launch\"}"));
    try std.testing.expectError(error.MissingLaunchTarget, parseRequest(alloc, "{\"v\":1,\"cmd\":\"launch\",\"configPath\":\"\"}"));
}

test "protocol: encodeLine formats error and ping responses" {
    const alloc = std.testing.allocator;
    const err_line = try encodeLine(alloc, ErrorResponse{ .code = "bad_request", .@"error" = "nope" });
    defer alloc.free(err_line);
    const parsed = try std.json.parseFromSlice(ClientResponse, alloc, err_line, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.ok);
    try std.testing.expectEqualStrings("bad_request", parsed.value.code.?);
    try std.testing.expectEqualStrings("nope", parsed.value.@"error".?);
}

test "protocol: collectEnvSubset filters non-allowlisted vars" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("LANG", "C.UTF-8");
    try env.put("AWS_SECRET_ACCESS_KEY", "should-not-leak");
    try env.put("CUSTOM_FLAG", "yes");

    const subset = try collectEnvSubset(alloc, &env, &.{"CUSTOM_FLAG"});
    defer alloc.free(subset);

    var saw_lang = false;
    var saw_custom = false;
    var saw_secret = false;
    for (subset) |e| {
        if (std.mem.eql(u8, e.key, "LANG")) saw_lang = true;
        if (std.mem.eql(u8, e.key, "CUSTOM_FLAG")) saw_custom = true;
        if (std.mem.eql(u8, e.key, "AWS_SECRET_ACCESS_KEY")) saw_secret = true;
    }
    try std.testing.expect(saw_lang);
    try std.testing.expect(saw_custom);
    try std.testing.expect(!saw_secret);
}
