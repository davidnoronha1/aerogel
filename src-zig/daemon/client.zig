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

const ResolvedLaunchFile = struct {
    path: []u8,
    requested: LaunchFileAccess,
    granted: LaunchFileAccess,
};

/// Resolve explicit file requests against the launcher's cwd/credentials,
/// deduplicating by canonical path (keeping the strongest requested access).
/// Missing/unreadable/non-regular explicit files fail the launch; a `read_write`
/// request on a file the launcher cannot write is downgraded to `read`.
fn resolveLaunchFiles(
    allocator: std.mem.Allocator,
    requests: []const LaunchFileRequest,
    cwd: []const u8,
) ![]ResolvedLaunchFile {
    var out: std.ArrayList(ResolvedLaunchFile) = .empty;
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
    resolved: []const ResolvedLaunchFile,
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

// ---------------------------------------------------------------------------
// Control socket commands
// ---------------------------------------------------------------------------

fn configDisablesDaemon(allocator: std.mem.Allocator, io: std.Io, config_path: ?[]const u8) bool {
    const p = config_path orelse return false;
    const data = std.Io.Dir.cwd().readFileAlloc(io, p, allocator, .limited(256 * 1024)) catch return false;
    defer allocator.free(data);
    const Probe = struct { daemon: ?bool = null };
    const parsed = std.json.parseFromSlice(Probe, allocator, data, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value.daemon) |d| return !d;
    return false;
}

fn sendRawRequest(allocator: std.mem.Allocator, socket_path: []const u8, req_line: []const u8) !std.json.Parsed(protocol.ClientResponse) {
    const fd = try socket_util.connectControl(socket_path);
    defer platform.handle.close(fd);
    if (!socket_util.verifyPeer(fd)) return error.DaemonPeerUidMismatch;
    try protocol.writeAllFd(fd, req_line);
    const line_opt = try protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES);
    const line = line_opt orelse return error.ConnectionClosed;
    defer allocator.free(line);
    return try std.json.parseFromSlice(protocol.ClientResponse, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

pub fn ping(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.ClientResponse) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    return sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n");
}

pub fn list(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.ClientResponse) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    return sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"list\"}\n");
}

pub fn close(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
    target_id: []const u8,
) !std.json.Parsed(protocol.ClientResponse) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    const Req = struct {
        v: u32 = protocol.PROTOCOL_VERSION,
        cmd: []const u8 = "close",
        targetId: []const u8,
    };
    const line = try protocol.encodeLine(allocator, Req{ .targetId = target_id });
    defer allocator.free(line);
    return sendRawRequest(allocator, paths.socket, line);
}

pub fn shutdown(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.ClientResponse) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    return sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"shutdown\"}\n");
}

// ---------------------------------------------------------------------------
// Starting the daemon
// ---------------------------------------------------------------------------

fn resolveExecutablePath(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    if (std.fs.path.isAbsolute(name)) return name;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return std.fs.path.resolve(a, &.{name}) catch null;
    }
    const path_env = environ.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, platform.process.path_list_separator);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fs.path.join(a, &.{ dir, name }) catch continue;
        if (std.Io.Dir.accessAbsolute(io, candidate, .{ .execute = true })) |_| {
            return candidate;
        } else |_| {}
    }
    return null;
}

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

fn spawnDaemonDetached(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
    requested_explicit: bool,
    requested_raw_wrapper: ?[]const u8,
    requested_args_explicit: bool,
    requested_raw_args: ?[]const u8,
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
    if (requested_explicit or requested_raw_wrapper != null) {
        try argv.append(a, try std.fmt.allocPrint(a, "--browser-wrapper={s}", .{requested_raw_wrapper orelse ""}));
    }
    if (requested_args_explicit or requested_raw_args != null) {
        try argv.append(a, try std.fmt.allocPrint(a, "--browser-args={s}", .{requested_raw_args orelse ""}));
    }

    const resolved_bin = resolveExecutablePath(a, io, environ, daemon_bin) orelse
        (if (std.mem.eql(u8, daemon_bin, "aerogel-prod"))
            resolveExecutablePath(a, io, environ, "aerogel")
        else
            null) orelse
        return error.DaemonBinaryNotFound;

    // Detached: new session, stdin from the null device, output to the log.
    try platform.process.spawnDetached(a, resolved_bin, argv.items, paths.log);
}

fn ensureDaemonRunning(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
    requested_explicit: bool,
    requested_raw_wrapper: ?[]const u8,
    requested_wrapper_argv: ?[]const []const u8,
    requested_args_explicit: bool,
    requested_raw_args: ?[]const u8,
) !void {
    // Fast path: daemon already accepting pings.
    if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
        var r = resp;
        defer r.deinit();
        try checkDaemonWrapper(allocator, requested_explicit, requested_wrapper_argv, r.value.browserWrapper);
        return;
    } else |_| {}

    try socket_util.ensurePrivateDir(allocator, io, paths.dir);
    var lock = try platform.ipc.InstanceLock.acquire(allocator, paths.lock);
    defer lock.release();

    // Re-check under lock in case another launcher spawned the daemon while we waited.
    if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
        var r = resp;
        defer r.deinit();
        try checkDaemonWrapper(allocator, requested_explicit, requested_wrapper_argv, r.value.browserWrapper);
        return;
    } else |_| {}

    try spawnDaemonDetached(allocator, io, environ, paths, options, requested_explicit, requested_raw_wrapper, requested_args_explicit, requested_raw_args);

    const deadline = time_mod.milliTimestamp() + @as(i64, @intCast(options.wait_timeout_ms));
    while (time_mod.milliTimestamp() < deadline) {
        if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
            var r = resp;
            defer r.deinit();
            try checkDaemonWrapper(allocator, requested_explicit, requested_wrapper_argv, r.value.browserWrapper);
            return;
        } else |_| {}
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
    const entries = try arena.alloc(protocol.LaunchFile, resolved.len);
    for (resolved, 0..) |f, i| entries[i] = .{ .path = f.path, .read = true, .write = f.granted == .read_write };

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

    const abs_cfg: ?[]const u8 = if (options.config_path) |cp|
        (if (std.fs.path.isAbsolute(cp))
            try scratch.dupe(u8, cp)
        else
            try std.fs.path.resolve(scratch, &.{ abs_cwd, cp }))
    else
        null;

    const abs_dir: ?[]const u8 = if (options.app_dir) |d|
        (if (std.fs.path.isAbsolute(d))
            try scratch.dupe(u8, d)
        else
            try std.fs.path.resolve(scratch, &.{ abs_cwd, d }))
    else
        null;

    const disabled = options.no_daemon or env_no_daemon or configDisablesDaemon(allocator, io, abs_cfg);
    if (disabled) {
        if (!shouldFallbackStandalone(true, false, options.fallback_standalone)) return error.DaemonDisabled;
        return runStandaloneFallback(init, options);
    }

    const raw_wrapper = wrapper_mod.selectRaw(options.browser_wrapper, init.environ_map, .wrapper);
    const wrapper_explicit = options.browser_wrapper != null;
    const requested_wrapper = if (raw_wrapper != null)
        try wrapper_mod.parseFromEnv(allocator, io, init.environ_map, options.browser_wrapper, .wrapper)
    else
        null;
    defer if (requested_wrapper) |w| wrapper_mod.freeArgv(allocator, w);

    const raw_args = wrapper_mod.selectRaw(options.browser_args, init.environ_map, .args);
    const args_explicit = options.browser_args != null;
    if (raw_args != null) {
        const parsed_args = try wrapper_mod.parseFromEnv(allocator, io, init.environ_map, options.browser_args, .args);
        if (parsed_args) |pa| wrapper_mod.freeArgv(allocator, pa);
    }

    var paths = try socket_util.resolveRuntimePaths(allocator, init.environ_map, options.socket_path);
    defer paths.deinit(allocator);

    ensureDaemonRunning(
        allocator,
        io,
        init.environ_map,
        &paths,
        options,
        wrapper_explicit,
        raw_wrapper,
        if (requested_wrapper) |w| w else null,
        args_explicit,
        raw_args,
    ) catch |err| {
        if (err == error.DaemonBrowserWrapperMismatch) return err;
        if (!shouldFallbackStandalone(false, false, options.fallback_standalone)) return err;
        log_mod.logger.warn("Aerogel daemon unavailable ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };

    const env_subset = try protocol.collectEnvSubset(allocator, init.environ_map, options.extra_env_keys);
    defer allocator.free(env_subset);

    // Resolve only explicitly requested files in the launcher (own
    // cwd/credentials). `argv` is passed through unchanged and never scanned.
    const resolved_files = try resolveLaunchFiles(scratch, options.files, abs_cwd);
    const launch_files = try scratch.alloc(protocol.LaunchFile, resolved_files.len);
    for (resolved_files, 0..) |f, i| {
        launch_files[i] = .{
            .path = f.path,
            .read = true,
            .write = f.granted == .read_write,
        };
    }

    const req_line = try protocol.encodeLaunchRequest(
        allocator,
        abs_cfg,
        abs_dir,
        options.variant,
        options.argv,
        abs_cwd,
        env_subset,
        options.instance_key,
        launch_files,
    );
    defer allocator.free(req_line);

    const fd = socket_util.connectControl(paths.socket) catch |err| {
        if (!shouldFallbackStandalone(false, false, options.fallback_standalone)) return err;
        log_mod.logger.warn("Could not connect to aerogel daemon ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };
    defer platform.handle.close(fd);
    if (!socket_util.verifyPeer(fd)) return error.DaemonPeerUidMismatch;

    protocol.writeAllFd(fd, req_line) catch |err| {
        if (!shouldFallbackStandalone(false, false, options.fallback_standalone)) return err;
        log_mod.logger.warn("Failed sending launch request to daemon ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };

    // From here on, the daemon has accepted the launch request. NEVER fall back
    // to standalone (doing so would open a duplicate browser/window).
    const line_opt = try protocol.readLineFd(allocator, fd, protocol.MAX_MESSAGE_BYTES);
    const line = line_opt orelse return error.ConnectionClosed;
    defer allocator.free(line);

    const resp = try std.json.parseFromSlice(protocol.ClientResponse, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    defer resp.deinit();

    if (!resp.value.ok) {
        log_mod.logger.err("Daemon rejected launch: [{s}] {s}", .{
            resp.value.code orelse "error",
            resp.value.@"error" orelse "unknown",
        });
        return error.DaemonLaunchFailed;
    }

    const file_results = try copyFileResults(allocator, resolved_files);
    errdefer {
        for (file_results) |f| allocator.free(f.path);
        if (file_results.len > 0) allocator.free(file_results);
    }

    const window_identity: ?[]u8 = if (resp.value.windowIdentity) |wi|
        try allocator.dupe(u8, wi)
    else
        null;
    errdefer if (window_identity) |wi| allocator.free(wi);

    return .{
        .mode = .daemon,
        .app_id = try allocator.dupe(u8, resp.value.appId orelse ""),
        .origin = try allocator.dupe(u8, resp.value.origin orelse ""),
        .url = try allocator.dupe(u8, resp.value.url orelse ""),
        .target_id = try allocator.dupe(u8, resp.value.targetId orelse ""),
        .reused = resp.value.reused orelse false,
        .window_identity = window_identity,
        .files = file_results,
    };
}

// ---------------------------------------------------------------------------
// Plain windows
// ---------------------------------------------------------------------------

pub const WindowOptions = struct {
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

fn readLinePoll(
    allocator: std.mem.Allocator,
    fd: platform.Handle,
    max_bytes: usize,
    stop_flag: ?*const std.atomic.Value(bool),
) !?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    const POLL = platform.event.POLL;
    var chunk: [1]u8 = undefined;
    while (buf.items.len < max_bytes) {
        if (stop_flag) |sf| {
            if (sf.load(.acquire)) {
                buf.deinit(allocator);
                return error.Stopped;
            }
        }
        var pfd = [_]platform.event.PollFd{platform.event.pollFd(fd, POLL.IN)};
        const prc = platform.event.poll(&pfd, 100) catch |err| {
            if (err == error.Interrupted) continue;
            return error.ReadFailed;
        };
        if (prc == 0) continue;

        const n = platform.handle.read(fd, &chunk) catch return error.ReadFailed;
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
    if (buf.items.len >= max_bytes) return error.MessageTooLarge;
    return try buf.toOwnedSlice(allocator);
}

/// Open a plain app window on the shared daemon for `options.url` (autostarting
/// the daemon if needed, with `--browser-wrapper` / `--browser-args` and the
/// wrapper mismatch check) and block until the daemon reports `{"event":"closed"}`,
/// the connection drops, or `options.stop_flag` is set.
pub fn openWindow(init: std.process.Init, options: WindowOptions) !WindowExitReason {
    const allocator = init.gpa;
    const io = init.io;
    time_mod.setIo(io);

    const raw_wrapper = wrapper_mod.selectRaw(options.browser_wrapper, init.environ_map, .wrapper);
    const wrapper_explicit = options.browser_wrapper != null;
    const requested_wrapper = if (raw_wrapper != null)
        try wrapper_mod.parseFromEnv(allocator, io, init.environ_map, options.browser_wrapper, .wrapper)
    else
        null;
    defer if (requested_wrapper) |w| wrapper_mod.freeArgv(allocator, w);

    const raw_args = wrapper_mod.selectRaw(options.browser_args, init.environ_map, .args);
    const args_explicit = options.browser_args != null;
    if (raw_args != null) {
        const parsed_args = try wrapper_mod.parseFromEnv(allocator, io, init.environ_map, options.browser_args, .args);
        if (parsed_args) |pa| wrapper_mod.freeArgv(allocator, pa);
    }

    var paths = try socket_util.resolveRuntimePaths(allocator, init.environ_map, options.socket_path);
    defer paths.deinit(allocator);

    try ensureDaemonRunning(
        allocator,
        io,
        init.environ_map,
        &paths,
        .{
            .socket_path = options.socket_path,
            .daemon_binary = options.daemon_binary,
            .daemon_idle_timeout_ms = options.daemon_idle_timeout_ms,
            .browser_wrapper = options.browser_wrapper,
            .browser_args = options.browser_args,
            .wait_timeout_ms = options.wait_timeout_ms,
            .fallback_standalone = false,
        },
        wrapper_explicit,
        raw_wrapper,
        if (requested_wrapper) |w| w else null,
        args_explicit,
        raw_args,
    );

    const req_line = try protocol.encodeWindowRequest(allocator, options.url);
    defer allocator.free(req_line);

    const fd = try socket_util.connectControl(paths.socket);
    defer platform.handle.close(fd);
    if (!socket_util.verifyPeer(fd)) return error.DaemonPeerUidMismatch;

    try protocol.writeAllFd(fd, req_line);

    const open_line = (readLinePoll(allocator, fd, protocol.MAX_MESSAGE_BYTES, options.stop_flag) catch |err| {
        if (err == error.Stopped) return .stopped;
        return err;
    }) orelse return error.ConnectionClosed;
    defer allocator.free(open_line);

    const resp = try std.json.parseFromSlice(protocol.ClientResponse, allocator, open_line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    defer resp.deinit();

    if (!resp.value.ok) {
        log_mod.logger.err("Daemon rejected window: [{s}] {s}", .{
            resp.value.code orelse "error",
            resp.value.@"error" orelse "unknown",
        });
        return error.DaemonWindowFailed;
    }

    // Keep the control connection open until the daemon sends {"event":"closed"},
    // disconnects, or stop_flag is set (closing fd tells the daemon to close the window).
    while (true) {
        const line = (readLinePoll(allocator, fd, protocol.MAX_MESSAGE_BYTES, options.stop_flag) catch |err| {
            if (err == error.Stopped) return .stopped;
            return .disconnected;
        }) orelse return .disconnected;
        defer allocator.free(line);

        const ev = std.json.parseFromSlice(protocol.ClientResponse, allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        defer ev.deinit();
        if (ev.value.event) |name| {
            if (std.mem.eql(u8, name, "closed")) return .closed;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "client: shouldFallbackStandalone only when disabled or daemon unreachable" {
    // Explicitly disabled -> fallback allowed if enabled
    try std.testing.expect(shouldFallbackStandalone(true, false, true));
    try std.testing.expect(!shouldFallbackStandalone(true, false, false));

    // Daemon unreachable -> fallback allowed if enabled
    try std.testing.expect(shouldFallbackStandalone(false, false, true));
    try std.testing.expect(!shouldFallbackStandalone(false, false, false));

    // Daemon accepted request -> NEVER fall back to standalone
    try std.testing.expect(!shouldFallbackStandalone(false, true, true));
    try std.testing.expect(!shouldFallbackStandalone(false, true, false));
}

test "client: bare argv entries are never granted implicitly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "notes" });

    const argv = [_][]const u8{ "notes.txt", "--output", "notes.txt" };
    const opts = LaunchOptions{ .argv = &argv };
    try std.testing.expectEqual(@as(usize, 0), opts.files.len);

    const resolved = try resolveLaunchFiles(alloc, opts.files, ".");
    defer {
        for (resolved) |f| alloc.free(f.path);
        alloc.free(resolved);
    }
    try std.testing.expectEqual(@as(usize, 0), resolved.len);
}

test "client: explicit launch files resolve, dedupe, and downgrade read_write" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ro.txt", .data = "read only" });
    try tmp.dir.setFilePermissions(io, "ro.txt", .fromMode(0o444), .{});

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const doc_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(doc_abs);

    const reqs = [_]LaunchFileRequest{
        .{ .path = "doc.pdf", .access = .read },
        .{ .path = "doc.pdf", .access = .read_write },
        .{ .path = doc_abs, .access = .read },
        .{ .path = "ro.txt", .access = .read_write },
    };
    const resolved = try resolveLaunchFiles(alloc, &reqs, dir_abs);
    defer {
        for (resolved) |f| alloc.free(f.path);
        alloc.free(resolved);
    }

    try std.testing.expectEqual(@as(usize, 2), resolved.len);
    try std.testing.expectEqualStrings(doc_abs, resolved[0].path);
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[0].requested);
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[0].granted);
    try std.testing.expect(std.mem.endsWith(u8, resolved[1].path, "ro.txt"));
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[1].requested);
    try std.testing.expectEqual(LaunchFileAccess.read, resolved[1].granted);

    const missing = [_]LaunchFileRequest{.{ .path = "missing.pdf" }};
    try std.testing.expectError(error.FileNotFound, resolveLaunchFiles(alloc, &missing, dir_abs));
}

test "client: checkDaemonWrapper allows matching or unset and rejects mismatch" {
    const alloc = std.testing.allocator;
    const wrap_a = [_][]const u8{ "/bin/wrap-a", "--flag" };
    const wrap_b = [_][]const u8{ "/bin/wrap-b", "--flag" };

    // Launcher did not request a wrapper -> compatible with any daemon
    try checkDaemonWrapper(alloc, false, null, null);
    try checkDaemonWrapper(alloc, false, null, &wrap_a);

    // Matching wrappers -> ok
    try checkDaemonWrapper(alloc, false, &wrap_a, &wrap_a);
    try checkDaemonWrapper(alloc, true, &wrap_a, &wrap_a);
    try checkDaemonWrapper(alloc, true, null, null);

    // Mismatches -> rejected
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, false, &wrap_a, null));
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, true, &wrap_a, &wrap_b));
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, true, null, &wrap_a));
}
