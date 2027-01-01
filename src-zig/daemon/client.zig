//! Thin client API for launchers talking to the shared Aerogel daemon.
//!
//! Example launcher (`md-pdf`):
//! ```zig
//! const res = try aerogel.client.launch(init, .{
//!     .config_path = "/usr/share/md-pdf/aerogel.cfg.json",
//!     .argv = args[1..],
//!     .instance_key = abs_file_path,
//! });
//! ```
//!
//! Automatically starts `aerogel daemon` detached (with `setsid` and an
//! `flock` lock file to prevent races when two launchers fire simultaneously),
//! waits for the control socket, and sends the `launch` request. Falls back to
//! standalone mode when `AEROGEL_NO_DAEMON=1`, config `"daemon": false`, or
//! the daemon cannot start.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const protocol = @import("protocol.zig");
const socket_util = @import("socket_util.zig");
const app_mod = @import("../app.zig");
const files_mod = @import("../files/grants.zig");
const launch_args = @import("launch_args.zig");
const wrapper_mod = @import("../browser/wrapper.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const config_mod = @import("../config.zig");
const DesktopWindow = @import("../desktop.zig");

// ---------------------------------------------------------------------------
// Launch options and results
// ---------------------------------------------------------------------------

/// Requested access level for an explicit launch-time file grant.
pub const LaunchFileAccess = enum {
    read,
    read_write,
};

/// Explicit launcher file request. `path` may be relative and is resolved in
/// the launcher process against its cwd/credentials. `read_write` is downgraded
/// to `read` when the launcher cannot write the file.
pub const LaunchFileRequest = struct {
    path: []const u8,
    access: LaunchFileAccess = .read,
};

/// Effective file grant reported back in `LaunchResult.files`.
pub const LaunchFileResult = struct {
    path: []u8,
    requested: LaunchFileAccess,
    granted: LaunchFileAccess,
};

pub const LaunchOptions = struct {
    config_path: ?[]const u8 = null,
    app_dir: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    argv: []const []const u8 = &.{},
    /// Explicit files to expose to the page via `launchArgs.files` and
    /// `/_aerogel/file/<token>`. Bare `argv` entries are never granted
    /// implicitly. Paths resolve against `cwd` in the launcher process.
    files: []const LaunchFileRequest = &.{},
    cwd: ?[]const u8 = null,
    /// Additional environment variable names to forward beyond the default allowlist.
    extra_env_keys: []const []const u8 = &.{},
    /// Optional window deduplication key (e.g. canonical file path for single-window-per-file).
    instance_key: ?[]const u8 = null,
    /// Override daemon Unix socket path.
    socket_path: ?[]const u8 = null,
    /// Override path to the `aerogel` binary used to autostart the daemon.
    daemon_binary: ?[]const u8 = null,
    /// Optional idle timeout (ms) passed when autostarting the daemon.
    daemon_idle_timeout_ms: ?u64 = null,
    /// Optional browser wrapper command overriding `AEROGEL_BROWSER_WRAPPER`
    /// (empty string disables an env-configured wrapper). Passed when starting
    /// the daemon, or checked against a running daemon.
    browser_wrapper: ?[]const u8 = null,
    /// Optional extra browser arguments (same argv syntax as the wrapper),
    /// overriding `AEROGEL_BROWSER_ARGS` and forwarded when autostarting the
    /// daemon.
    browser_args: ?[]const u8 = null,
    /// Run the channel hub (hub.zig) in an autostarted daemon.
    hub: bool = false,
    /// Force standalone mode even if the daemon is running.
    no_daemon: bool = false,
    /// Wait budget (ms) for an autostarted daemon to accept `ping`.
    wait_timeout_ms: u32 = 20_000,
    /// Fall back to running standalone in-process if the daemon cannot be reached or started.
    fallback_standalone: bool = true,
};

pub const LaunchResult = struct {
    mode: enum { daemon, standalone },
    app_id: []u8,
    origin: []u8,
    url: []u8,
    target_id: []u8,
    reused: bool,
    /// Window-system identity Chromium uses for this window when known (for
    /// installed standalone PWA windows: `chrome-<id>-Default`; null otherwise).
    window_identity: ?[]u8 = null,
    /// Explicit file requests resolved by the launcher, including any
    /// `read_write` -> `read` downgrade when the launcher lacked write access.
    files: []LaunchFileResult = &.{},

    pub fn deinit(self: *LaunchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.app_id);
        allocator.free(self.origin);
        allocator.free(self.url);
        allocator.free(self.target_id);
        if (self.window_identity) |wi| {
            allocator.free(wi);
            self.window_identity = null;
        }
        for (self.files) |f| allocator.free(f.path);
        if (self.files.len > 0) allocator.free(self.files);
        self.files = &.{};
    }
};

// ---------------------------------------------------------------------------
// Launch files
// ---------------------------------------------------------------------------

/// Resolve explicit file requests against the launcher's cwd/credentials,
/// deduplicating by canonical path (keeping the strongest requested access).
/// Missing/unreadable/non-regular explicit files fail the launch; a `read_write`
/// request on a file the launcher cannot write is downgraded to `read`.
pub fn resolveLaunchFiles(
    allocator: std.mem.Allocator,
    requests: []const LaunchFileRequest,
    cwd: []const u8,
) ![]LaunchFileResult {
    var out: std.ArrayList(LaunchFileResult) = .empty;
    errdefer {
        for (out.items) |f| allocator.free(f.path);
        out.deinit(allocator);
    }

    for (requests) |req| {
        const candidate = try std.fs.path.resolve(allocator, &.{ cwd, req.path });
        defer allocator.free(candidate);
        const probe = try files_mod.probeLaunchPath(allocator, candidate);

        var duplicate = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.path, probe.path)) {
                duplicate = true;
                if (req.access == .read_write and existing.requested == .read) {
                    existing.requested = .read_write;
                    if (probe.can_write) existing.granted = .read_write;
                }
                allocator.free(probe.path);
                break;
            }
        }
        if (duplicate) continue;

        const granted: LaunchFileAccess = if (req.access == .read_write and probe.can_write)
            .read_write
        else
            .read;
        if (req.access == .read_write and granted == .read) {
            log_mod.logger.warn(
                "Launch file '{s}': read_write requested but launcher cannot write it; granting read-only",
                .{probe.path},
            );
        }
        out.append(allocator, .{
            .path = probe.path,
            .requested = req.access,
            .granted = granted,
        }) catch {
            allocator.free(probe.path);
            return error.OutOfMemory;
        };
    }
    return out.toOwnedSlice(allocator);
}

fn copyFileResults(
    allocator: std.mem.Allocator,
    resolved: []const LaunchFileResult,
) ![]LaunchFileResult {
    if (resolved.len == 0) return &.{};
    const results = try allocator.alloc(LaunchFileResult, resolved.len);
    var filled: usize = 0;
    errdefer {
        for (results[0..filled]) |f| allocator.free(f.path);
        allocator.free(results);
    }
    for (resolved) |f| {
        const path = try allocator.dupe(u8, f.path);
        results[filled] = .{
            .path = path,
            .requested = f.requested,
            .granted = f.granted,
        };
        filled += 1;
    }
    return results;
}

fn wireFiles(arena: std.mem.Allocator, resolved: []const LaunchFileResult) ![]protocol.LaunchFile {
    const entries = try arena.alloc(protocol.LaunchFile, resolved.len);
    for (resolved, entries) |f, *e| e.* = .{ .path = f.path, .read = true, .write = f.granted == .read_write };
    return entries;
}

// ---------------------------------------------------------------------------
// Control socket commands
// ---------------------------------------------------------------------------

/// Connect to the daemon, refusing one run by another user.
fn connectDaemon(socket_path: []const u8) !platform.Handle {
    const fd = try platform.ipc.connect(socket_path);
    errdefer platform.handle.close(fd);
    if (!platform.ipc.peerIsSameUser(fd)) return error.DaemonPeerUidMismatch;
    return fd;
}

fn parseReply(allocator: std.mem.Allocator, line_opt: ?[]u8) !std.json.Parsed(protocol.Reply) {
    const line = line_opt orelse return error.ConnectionClosed;
    defer allocator.free(line);
    return std.json.parseFromSlice(protocol.Reply, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| if (err == error.OutOfMemory) err else error.DaemonVersionMismatch;
}

fn exchange(allocator: std.mem.Allocator, socket_path: []const u8, method: protocol.Command, params: protocol.Params, wait: protocol.Wait) !std.json.Parsed(protocol.Reply) {
    const fd = try connectDaemon(socket_path);
    defer platform.handle.close(fd);
    const line = try protocol.encodeRequest(allocator, method, params);
    defer allocator.free(line);
    try platform.handle.writeAll(fd, line);
    var one = wait;
    one.only_line = true;
    return parseReply(allocator, try protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES, one));
}

/// Send one request to the daemon at the default or overridden socket.
fn request(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    method: protocol.Command,
    params: protocol.Params,
) !std.json.Parsed(protocol.Reply) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    return exchange(allocator, paths.socket, method, params, .{});
}

pub fn ping(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .ping, .{});
}

pub fn list(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .list, .{});
}

pub fn close(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    target_id: []const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .close, .{ .targetId = target_id });
}

pub fn shutdown(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .shutdown, .{});
}

pub fn hubList(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .@"hub.list", .{});
}

pub fn hubGet(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    channel: []const u8,
) !std.json.Parsed(protocol.Reply) {
    return request(allocator, environ, socket_override, .@"hub.get", .{ .channel = channel });
}

pub fn hubSet(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    channel: []const u8,
    value_json: []const u8,
) !std.json.Parsed(protocol.Reply) {
    var parsed_val = try std.json.parseFromSlice(std.json.Value, allocator, value_json, .{});
    defer parsed_val.deinit();
    return request(allocator, environ, socket_override, .@"hub.set", .{ .channel = channel, .value = parsed_val.value });
}

pub fn hubSend(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    channel: []const u8,
    value_json: []const u8,
) !std.json.Parsed(protocol.Reply) {
    var parsed_val = try std.json.parseFromSlice(std.json.Value, allocator, value_json, .{});
    defer parsed_val.deinit();
    return request(allocator, environ, socket_override, .@"hub.send", .{ .channel = channel, .value = parsed_val.value });
}

/// Search file names in the daemon's index of `roots`, which it keeps up to date. Fails if
/// no daemon runs, or one that cannot do this. The result is allocated in `arena`.
pub fn searchFiles(
    arena: std.mem.Allocator,
    socket_path: []const u8,
    roots: []const []const u8,
    max_depth: u32,
    query: []const u8,
    limit: u32,
) ![]const protocol.FoundFile {
    const reply = try exchange(arena, socket_path, .@"files.search", .{
        .roots = roots,
        .maxDepth = max_depth,
        .query = query,
        .limit = limit,
    }, .{ .timeout_ms = 2000 });
    return (reply.value.result orelse return error.SearchFailed).found orelse error.SearchFailed;
}

// ---------------------------------------------------------------------------
// Starting the daemon
// ---------------------------------------------------------------------------

/// Verify that a running daemon's active browser wrapper matches what this
/// launcher requested. If the launcher did not specify a wrapper (neither
/// flag nor `AEROGEL_BROWSER_WRAPPER`), any running daemon is accepted.
pub fn checkDaemonWrapper(
    allocator: std.mem.Allocator,
    requested_explicit: bool,
    requested_argv: ?[]const []const u8,
    active_argv: ?[]const []const u8,
) !void {
    if (!requested_explicit and requested_argv == null) return;
    if (wrapper_mod.argvEqual(requested_argv, active_argv)) return;

    const active_str: ?[]u8 = wrapper_mod.formatArgv(allocator, active_argv) catch null;
    defer if (active_str) |s| allocator.free(s);
    const req_str: ?[]u8 = wrapper_mod.formatArgv(allocator, requested_argv) catch null;
    defer if (req_str) |s| allocator.free(s);
    log_mod.logger.err(
        "Running aerogel daemon uses a different browser wrapper (active: {s}, requested: {s}); stop the daemon or use a matching wrapper",
        .{ active_str orelse "(unknown)", req_str orelse "(unknown)" },
    );
    return error.DaemonBrowserWrapperMismatch;
}

/// The wrapper and browser arguments this launcher asks for, from its options
/// or the environment. Both are parsed here so a bad value fails early.
const Requested = struct {
    explicit_wrapper: bool,
    raw_wrapper: ?[]const u8,
    wrapper_argv: ?[][]const u8,
    explicit_args: bool,
    raw_args: ?[]const u8,

    fn init(process: std.process.Init, wrapper: ?[]const u8, args: ?[]const u8) !Requested {
        const allocator = process.gpa;
        const raw_wrapper = wrapper_mod.selectRaw(wrapper, process.environ_map, .wrapper);
        const wrapper_argv = if (raw_wrapper != null)
            try wrapper_mod.parseFromEnv(allocator, process.io, process.environ_map, wrapper, .wrapper)
        else
            null;
        errdefer if (wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);

        const raw_args = wrapper_mod.selectRaw(args, process.environ_map, .args);
        if (raw_args != null) {
            const parsed = try wrapper_mod.parseFromEnv(allocator, process.io, process.environ_map, args, .args);
            if (parsed) |pa| wrapper_mod.freeArgv(allocator, pa);
        }
        return .{
            .explicit_wrapper = wrapper != null,
            .raw_wrapper = raw_wrapper,
            .wrapper_argv = wrapper_argv,
            .explicit_args = args != null,
            .raw_args = raw_args,
        };
    }

    fn deinit(self: Requested, allocator: std.mem.Allocator) void {
        if (self.wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);
    }
};

/// Whether a daemon answers on `socket_path`. One with a different wrapper is an error.
fn daemonAnswers(allocator: std.mem.Allocator, socket_path: []const u8, requested: Requested, wait: protocol.Wait) !bool {
    const resp = exchange(allocator, socket_path, .ping, .{}, wait) catch |err| {
        return if (err == error.Stopped or err == error.DaemonVersionMismatch) err else false;
    };
    defer resp.deinit();
    try checkDaemonWrapper(allocator, requested.explicit_wrapper, requested.wrapper_argv, (resp.value.result orelse return false).browserWrapper);
    return true;
}

fn spawnDaemonDetached(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
    requested: Requested,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const daemon_bin = blk: {
        if (options.daemon_binary) |b| break :blk b;
        if (environ.get("AEROGEL_DAEMON")) |b| {
            if (b.len > 0) break :blk b;
        }
        // Prefer a release daemon binary (`aerogel-prod`) over debug builds.
        if (std.process.executablePathAlloc(io, a)) |self_path| {
            if (std.fs.path.dirname(self_path)) |dir| {
                const prod_sibling = try std.fs.path.join(a, &.{ dir, "aerogel-prod" });
                if (std.Io.Dir.accessAbsolute(io, prod_sibling, .{ .execute = true })) |_| {
                    break :blk prod_sibling;
                } else |_| {}
                const plain_sibling = try std.fs.path.join(a, &.{ dir, "aerogel" });
                if (std.Io.Dir.accessAbsolute(io, plain_sibling, .{ .execute = true })) |_| {
                    break :blk plain_sibling;
                } else |_| {}
            }
            const base = std.fs.path.basename(self_path);
            if (std.mem.eql(u8, base, "aerogel-prod") or std.mem.eql(u8, base, "aerogel") or std.mem.eql(u8, base, "aerogel-debug")) {
                break :blk self_path;
            }
        } else |_| {}
        break :blk "aerogel-prod";
    };

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, daemon_bin);
    try argv.append(a, "daemon");
    try argv.append(a, "--socket");
    try argv.append(a, paths.socket);
    if (options.daemon_idle_timeout_ms) |ms| {
        try argv.append(a, "--idle-timeout");
        try argv.append(a, try std.fmt.allocPrint(a, "{d}", .{ms}));
    }
    if (requested.explicit_wrapper or requested.raw_wrapper != null) {
        try argv.append(a, try std.fmt.allocPrint(a, "--browser-wrapper={s}", .{requested.raw_wrapper orelse ""}));
    }
    if (requested.explicit_args or requested.raw_args != null) {
        try argv.append(a, try std.fmt.allocPrint(a, "--browser-args={s}", .{requested.raw_args orelse ""}));
    }

    if (options.hub) try argv.append(a, "--hub");

    const path = environ.get("PATH");
    const resolved_bin = platform.process.findProgram(a, io, path, daemon_bin) catch blk: {
        if (!std.mem.eql(u8, daemon_bin, "aerogel-prod")) return error.DaemonBinaryNotFound;
        break :blk platform.process.findProgram(a, io, path, "aerogel") catch return error.DaemonBinaryNotFound;
    };

    // Detached: new session, stdin from the null device, output to the log.
    _ = try platform.process.spawnBackground(a, resolved_bin, argv.items, paths.log);
}

fn ensureDaemonRunning(
    init: std.process.Init,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
    requested: Requested,
    wait: protocol.Wait,
    prefer_layer_proxy: bool,
) !void {
    const allocator = init.gpa;
    const io = init.io;
    // Fast path: daemon already accepting pings.
    if (try daemonAnswers(allocator, paths.socket, requested, wait)) return;

    try platform.fs.ensurePrivateDir(allocator, io, paths.dir);
    var lock = try platform.ipc.InstanceLock.acquire(allocator, paths.lock);
    defer lock.release();

    // Re-check under lock in case another launcher spawned the daemon while we waited.
    if (try daemonAnswers(allocator, paths.socket, requested, wait)) return;

    // This preference applies only to autostart. A running daemon can use
    // any wrapper unless the caller explicitly requested one.
    const startup = if (prefer_layer_proxy and requested.raw_wrapper == null) blk: {
        const desktop = try DesktopWindow.init(init, .{ .name = "aerogel" });
        const proxy = desktop.browser_wrapper orelse break :blk null;
        break :blk try Requested.init(init, proxy, requested.raw_args orelse "--disable-gpu");
    } else null;
    defer if (startup) |s| s.deinit(allocator);
    try spawnDaemonDetached(allocator, io, init.environ_map, paths, options, startup orelse requested);

    const deadline = time_mod.milliTimestamp() + @as(i64, @intCast(options.wait_timeout_ms));
    while (time_mod.milliTimestamp() < deadline) {
        if (wait.stop_flag) |flag| if (flag.load(.acquire)) return error.Stopped;
        if (try daemonAnswers(allocator, paths.socket, requested, wait)) return;
        time_mod.sleepMs(15);
    }
    return error.DaemonStartTimeout;
}

// ---------------------------------------------------------------------------
// Launching, with standalone fallback
// ---------------------------------------------------------------------------

/// Grants the launcher's explicit files in this process and sets `launchArgs`
/// for the page, the same JSON a daemon window receives, so a page works
/// unchanged in standalone mode. Files are resolved against `options.cwd`.
fn attachStandaloneFiles(
    arena: std.mem.Allocator,
    init: std.process.Init,
    app: *app_mod.App,
    options: LaunchOptions,
) !void {
    const cwd: []const u8 = if (options.cwd) |c|
        c
    else
        try std.process.currentPathAlloc(init.io, arena);
    const resolved = try resolveLaunchFiles(arena, options.files, cwd);
    const entries = try wireFiles(arena, resolved);

    const registry = app.files orelse return error.FileGrantsUnavailable;
    const granted = launch_args.grantFiles(arena, app.config.appId orelse "app", registry, entries, 0);
    const payload = launch_args.LaunchPayload{
        .launchId = 1,
        .argv = options.argv,
        .cwd = cwd,
        .files = if (granted.len > 0) granted else null,
    };
    const json = try std.fmt.allocPrint(arena, "{f}", .{
        std.json.fmt(payload, .{ .emit_null_optional_fields = false }),
    });
    if (app.bridge) |b| b.launch_args_json = json;
}

fn runStandaloneFallback(init: std.process.Init, options: LaunchOptions) !LaunchResult {
    const allocator = init.gpa;
    // Declared before the app so it outlives it: the page reads the launch JSON
    // while the server runs.
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();

    const app = try app_mod.App.init(init, .{
        .config_path = options.config_path,
        .variant = options.variant,
        .working_dir = options.app_dir,
        .browser_wrapper = options.browser_wrapper,
    });
    defer app.deinit();
    if (options.files.len > 0) try attachStandaloneFiles(args_arena.allocator(), init, app, options);
    try app.run();

    return .{
        .mode = .standalone,
        .app_id = try allocator.dupe(u8, app.config.appId orelse "app"),
        .origin = try allocator.dupe(u8, app.origin orelse ""),
        .url = try allocator.dupe(u8, app.origin orelse ""),
        .target_id = try allocator.dupe(u8, ""),
        .reused = false,
    };
}

/// Pure fallback policy decision:
///   - Always fall back when daemon mode is explicitly disabled (`--no-daemon`,
///     `AEROGEL_NO_DAEMON=1`, or config `"daemon": false`) and `fallback_enabled` is true.
///   - Fall back when the daemon could not be started or reached.
///   - NEVER fall back once the daemon accepted the launch request (even if it
///     later replies with an error or disconnects), so we never spawn a duplicate
///     standalone window alongside an already-running daemon window.
pub fn shouldFallbackStandalone(
    daemon_explicitly_disabled: bool,
    daemon_accepted_request: bool,
    fallback_enabled: bool,
) bool {
    if (!fallback_enabled) return false;
    if (daemon_explicitly_disabled) return true;
    return !daemon_accepted_request;
}

/// Launch an app window through the shared daemon, autostarting the daemon if
/// needed. Falls back to standalone mode ONLY if daemon mode is disabled or the
/// daemon cannot be reached or started. Once the daemon accepts the launch
/// request, any error from the daemon is returned directly without launching a
/// duplicate standalone copy.
pub fn launch(init: std.process.Init, options: LaunchOptions) !LaunchResult {
    const allocator = init.gpa;
    const io = init.io;
    time_mod.setIo(io);

    const env_no_daemon = if (init.environ_map.get("AEROGEL_NO_DAEMON")) |v|
        std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")
    else
        false;

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const abs_cwd: []const u8 = if (options.cwd) |c|
        try std.fs.path.resolve(scratch, &.{c})
    else
        try std.process.currentPathAlloc(io, scratch);

    const abs_dir: ?[]const u8 = if (options.app_dir) |d| try protocol.absolutePath(scratch, abs_cwd, d) else null;
    const abs_cfg: ?[]const u8 = if (options.config_path) |cp|
        try protocol.absolutePath(scratch, abs_cwd, cp)
    else if (abs_dir) |dir|
        try config_mod.pathIn(scratch, dir, config_mod.findDefaultName(io, dir) orelse return error.ConfigNotFound)
    else
        null;
    var config: config_mod.Config = if (abs_cfg) |path| try .fromFile(scratch, io, path, options.variant) else .{};
    defer config.deinit();

    const fallback = options.fallback_standalone and !config.launch.requireDaemon;
    const disabled = options.no_daemon or env_no_daemon or !config.daemon;
    if (disabled) {
        if (!shouldFallbackStandalone(true, false, fallback)) return error.DaemonDisabled;
        return runStandaloneFallback(init, options);
    }

    const requested = try Requested.init(init, options.browser_wrapper, options.browser_args);
    defer requested.deinit(allocator);

    var paths = try socket_util.resolveRuntimePaths(allocator, init.environ_map, options.socket_path);
    defer paths.deinit(allocator);

    ensureDaemonRunning(init, &paths, options, requested, .{}, config.launch.preferLayerProxy) catch |err| {
        if (err == error.DaemonBrowserWrapperMismatch or err == error.DaemonVersionMismatch) return err;
        if (!shouldFallbackStandalone(false, false, fallback)) return err;
        log_mod.logger.warn("Aerogel daemon unavailable ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };

    const env_subset = try protocol.collectEnvSubset(allocator, init.environ_map, options.extra_env_keys);
    defer allocator.free(env_subset);

    // Resolve only explicitly requested files in the launcher (own
    // cwd/credentials). `argv` is passed through unchanged and never scanned.
    const resolved_files = try resolveLaunchFiles(scratch, options.files, abs_cwd);
    const launch_files = try wireFiles(scratch, resolved_files);

    const req_line = try protocol.encodeRequest(allocator, .launch, .{
        .configPath = abs_cfg,
        .appDir = abs_dir,
        .variant = options.variant,
        .argv = if (options.argv.len > 0) options.argv else null,
        .cwd = abs_cwd,
        .env = try protocol.envMap(scratch, env_subset),
        .instanceKey = options.instance_key,
        .files = if (launch_files.len > 0) launch_files else null,
    });
    defer allocator.free(req_line);

    const fd = platform.ipc.connect(paths.socket) catch |err| {
        if (!shouldFallbackStandalone(false, false, fallback)) return err;
        log_mod.logger.warn("Could not connect to aerogel daemon ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };
    defer platform.handle.close(fd);
    if (!platform.ipc.peerIsSameUser(fd)) return error.DaemonPeerUidMismatch;

    platform.handle.writeAll(fd, req_line) catch |err| {
        if (!shouldFallbackStandalone(false, false, fallback)) return err;
        log_mod.logger.warn("Failed sending launch request to daemon ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };

    // From here on, the daemon has accepted the launch request. NEVER fall back
    // to standalone (doing so would open a duplicate browser/window).
    const resp = try parseReply(allocator, try protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES, .{}));
    defer resp.deinit();

    if (resp.value.@"error") |e| {
        log_mod.logger.err("Daemon rejected launch: [{s}] {s}", .{ e.code, e.message });
        return error.DaemonLaunchFailed;
    }
    const result = resp.value.result orelse return error.DaemonVersionMismatch;

    const file_results = try copyFileResults(allocator, resolved_files);
    errdefer {
        for (file_results) |f| allocator.free(f.path);
        if (file_results.len > 0) allocator.free(file_results);
    }

    const window_identity: ?[]u8 = if (result.windowIdentity) |wi|
        try allocator.dupe(u8, wi)
    else
        null;
    errdefer if (window_identity) |wi| allocator.free(wi);

    return .{
        .mode = .daemon,
        .app_id = try allocator.dupe(u8, result.appId orelse ""),
        .origin = try allocator.dupe(u8, result.origin orelse ""),
        .url = try allocator.dupe(u8, result.url orelse ""),
        .target_id = try allocator.dupe(u8, result.targetId orelse ""),
        .reused = result.reused orelse false,
        .window_identity = window_identity,
        .files = file_results,
    };
}

// ---------------------------------------------------------------------------
// Plain windows
// ---------------------------------------------------------------------------

pub const WindowOptions = struct {
    desktop: ?@import("../desktop.zig").Rule = null,
    url: []const u8,
    /// Override daemon Unix socket path.
    socket_path: ?[]const u8 = null,
    /// Override path to the `aerogel` binary used to autostart the daemon.
    daemon_binary: ?[]const u8 = null,
    /// Optional idle timeout (ms) passed when autostarting the daemon.
    daemon_idle_timeout_ms: ?u64 = null,
    /// Optional browser wrapper command overriding `AEROGEL_BROWSER_WRAPPER`
    /// (empty string disables an env-configured wrapper). Passed when starting
    /// the daemon, or checked against a running daemon.
    browser_wrapper: ?[]const u8 = null,
    /// Optional extra browser arguments (same argv syntax as the wrapper),
    /// overriding `AEROGEL_BROWSER_ARGS` and forwarded when autostarting the
    /// daemon.
    browser_args: ?[]const u8 = null,
    /// Run the channel hub (hub.zig) in an autostarted daemon.
    hub: bool = false,
    /// Wait budget (ms) for an autostarted daemon to accept `ping`.
    wait_timeout_ms: u32 = 20_000,
    /// Optional atomic flag checked while opening and waiting for the window.
    /// Set it to `true` (e.g. from a signal handler) to disconnect and close
    /// the window cleanly.
    stop_flag: ?*const std.atomic.Value(bool) = null,
};

pub const WindowExitReason = enum {
    closed,
    stopped,
    disconnected,
};

/// Open a plain app window on the shared daemon for `options.url` (autostarting
/// the daemon if needed, with `--browser-wrapper` / `--browser-args` and the
/// wrapper mismatch check) and block until the daemon sends the `closed` event,
/// the connection drops, or `options.stop_flag` is set.
pub fn openWindow(init: std.process.Init, options: WindowOptions) !WindowExitReason {
    return openAndWait(init, options) catch |err| {
        if (err == error.Stopped) return .stopped;
        switch (err) {
            error.DaemonBrowserWrapperMismatch => log_mod.logger.err("An aerogel daemon is already running without the matching md-layer-proxy wrapper. Save other windows before running 'aerogel-prod daemon shutdown'", .{}),
            error.DaemonVersionMismatch => log_mod.logger.err("The running aerogel daemon is of another version. Save other windows, then run 'aerogel-prod daemon shutdown'", .{}),
            error.DaemonStartTimeout => log_mod.logger.err("Timed out waiting for the aerogel daemon to start (check AEROGEL_DAEMON)", .{}),
            error.DaemonBinaryNotFound => log_mod.logger.err("aerogel daemon binary not found (set AEROGEL_DAEMON or add aerogel-prod to PATH)", .{}),
            error.DaemonWindowFailed => {}, // The daemon's own message is logged already.
            else => log_mod.logger.err("Could not open the window: {t}", .{err}),
        }
        return err;
    };
}

fn openAndWait(init: std.process.Init, options: WindowOptions) !WindowExitReason {
    const allocator = init.gpa;
    const io = init.io;
    time_mod.setIo(io);

    const requested = try Requested.init(init, options.browser_wrapper, options.browser_args);
    defer requested.deinit(allocator);

    var paths = try socket_util.resolveRuntimePaths(allocator, init.environ_map, options.socket_path);
    defer paths.deinit(allocator);

    try ensureDaemonRunning(
        init,
        &paths,
        .{
            .socket_path = options.socket_path,
            .daemon_binary = options.daemon_binary,
            .daemon_idle_timeout_ms = options.daemon_idle_timeout_ms,
            .browser_wrapper = options.browser_wrapper,
            .browser_args = options.browser_args,
            .hub = options.hub,
            .wait_timeout_ms = options.wait_timeout_ms,
            .fallback_standalone = false,
        },
        requested,
        .{ .stop_flag = options.stop_flag },
        false,
    );

    const req_line = try protocol.encodeRequest(allocator, .window, .{ .url = options.url, .desktop = options.desktop });
    defer allocator.free(req_line);

    const fd = try connectDaemon(paths.socket);
    defer platform.handle.close(fd);
    try platform.handle.writeAll(fd, req_line);

    const open_line = try protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES, .{ .stop_flag = options.stop_flag });
    const resp = try parseReply(allocator, open_line);
    defer resp.deinit();

    if (resp.value.@"error") |e| {
        log_mod.logger.err("Daemon rejected window: [{s}] {s}", .{ e.code, e.message });
        return error.DaemonWindowFailed;
    }

    // Keep the control connection open until the daemon sends the `closed` event,
    // disconnects, or stop_flag is set (closing fd tells the daemon to close the window).
    while (true) {
        const line = (protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES, .{ .stop_flag = options.stop_flag }) catch |err| {
            if (err == error.Stopped) return .stopped;
            return .disconnected;
        }) orelse return .disconnected;
        defer allocator.free(line);

        const ev = std.json.parseFromSlice(protocol.Reply, allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        defer ev.deinit();
        if (ev.value.method) |name| {
            if (std.mem.eql(u8, name, protocol.closed_event)) return .closed;
        }
    }
}
