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

/// Read a single `\n`-terminated line from a handle up to `max_bytes`; null at
/// end of stream. With a `stop_flag`, polls so that setting it ends the wait
/// with `error.Stopped`.
pub fn readLineFd(
    allocator: std.mem.Allocator,
    fd: platform.Handle,
    max_bytes: usize,
    stop_flag: ?*const std.atomic.Value(bool),
) !?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var chunk: [1]u8 = undefined;
    while (buf.items.len < max_bytes) {
        if (stop_flag) |sf| {
            if (sf.load(.acquire)) return error.Stopped;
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
    try std.testing.expectError(error.MissingTargetId, parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\"}"));
    try std.testing.expectError(error.MissingTargetId, parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\",\"targetId\":\"\"}"));
    try std.testing.expectError(error.MissingUrl, parseRequest(alloc, "{\"v\":1,\"cmd\":\"window\"}"));
    try std.testing.expectError(error.MissingUrl, parseRequest(alloc, "{\"v\":1,\"cmd\":\"window\",\"url\":\"\"}"));
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\",\"targetId\":\"PAGE-1\"}");
        defer r.deinit();
        try std.testing.expectEqual(Command.close, r.command);
        try std.testing.expectEqualStrings("PAGE-1", r.value().targetId.?);
    }
    {
        const line = try encodeLine(alloc, Request{ .cmd = "window", .url = "http://localhost:12345/page.html" });
        defer alloc.free(line);
        var r = try parseRequest(alloc, line);
        defer r.deinit();
        try std.testing.expectEqual(Command.window, r.command);
        try std.testing.expectEqualStrings("http://localhost:12345/page.html", r.value().url.?);
    }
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

test "protocol: browserWrapper and windowIdentity are optional and backward compatible" {
    const alloc = std.testing.allocator;

    // Without optional fields -> omitted on wire
    {
        const ping_line = try encodeLine(alloc, PingResponse{
            .pid = 42,
            .port = 21000,
            .browserAlive = false,
            .apps = 0,
            .windows = 0,
            .idleExitMs = 300000,
            .uptimeMs = 10,
        });
        defer alloc.free(ping_line);
        try std.testing.expect(std.mem.indexOf(u8, ping_line, "browserWrapper") == null);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, ping_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserWrapper);
    }

    // With browserWrapper -> round-trips cleanly
    {
        const wrap = [_][]const u8{ "/usr/bin/wrap", "--flag" };
        const ping_line = try encodeLine(alloc, PingResponse{
            .pid = 42,
            .port = 21000,
            .browserAlive = true,
            .apps = 1,
            .windows = 1,
            .idleExitMs = 300000,
            .uptimeMs = 10,
            .browserWrapper = &wrap,
        });
        defer alloc.free(ping_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, ping_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const got = parsed.value.browserWrapper.?;
        try std.testing.expectEqual(@as(usize, 2), got.len);
        try std.testing.expectEqualStrings("/usr/bin/wrap", got[0]);
        try std.testing.expectEqualStrings("--flag", got[1]);
    }

    // ListResponse with browserWrapper
    {
        const wrap = [_][]const u8{"/bin/wrap"};
        const list_line = try encodeLine(alloc, ListResponse{
            .apps = &.{},
            .browserWrapper = &wrap,
        });
        defer alloc.free(list_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, list_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.browserWrapper.?.len);
        try std.testing.expectEqualStrings("/bin/wrap", parsed.value.browserWrapper.?[0]);
    }

    // LaunchResponse with and without windowIdentity
    {
        const plain = try encodeLine(alloc, LaunchResponse{
            .appId = "demo",
            .origin = "http://demo.localhost:21000",
            .url = "http://demo.localhost:21000/",
            .targetId = "T1",
            .reused = false,
        });
        defer alloc.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "windowIdentity") == null);

        const pwa_line = try encodeLine(alloc, LaunchResponse{
            .appId = "demo",
            .origin = "http://demo.localhost:21000",
            .url = "http://demo.localhost:21000/",
            .targetId = "T2",
            .reused = false,
            .windowIdentity = "chrome-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-Default",
        });
        defer alloc.free(pwa_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, pwa_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqualStrings("chrome-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-Default", parsed.value.windowIdentity.?);
    }

    // Older daemon reply without new fields parses cleanly
    {
        const old_reply = "{\"v\":1,\"ok\":true,\"appId\":\"old\",\"origin\":\"http://old.localhost:21000\",\"url\":\"http://old.localhost:21000/\",\"targetId\":\"T0\",\"reused\":false}\n";
        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, old_reply, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.windowIdentity);
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserWrapper);
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserArgs);
    }
}
