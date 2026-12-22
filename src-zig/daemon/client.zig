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
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const socket_util = @import("socket_util.zig");
const app_mod = @import("../app.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");

pub const LaunchOptions = struct {
    config_path: ?[]const u8 = null,
    app_dir: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    argv: []const []const u8 = &.{},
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

    pub fn deinit(self: *LaunchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.app_id);
        allocator.free(self.origin);
        allocator.free(self.url);
        allocator.free(self.target_id);
    }
};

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
    const fd = try socket_util.connectUnix(socket_path);
    defer _ = std.c.close(fd);
    if (!socket_util.verifyPeerUid(fd)) return error.DaemonPeerUidMismatch;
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

pub fn shutdown(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !std.json.Parsed(protocol.ClientResponse) {
    var paths = try socket_util.resolveRuntimePaths(allocator, environ, socket_override);
    defer paths.deinit(allocator);
    return sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"shutdown\"}\n");
}

fn resolveExecutablePath(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    if (std.fs.path.isAbsolute(name)) return name;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return std.fs.path.resolve(a, &.{name}) catch null;
    }
    const path_env = environ.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fs.path.join(a, &.{ dir, name }) catch continue;
        if (std.Io.Dir.accessAbsolute(io, candidate, .{ .execute = true })) |_| {
            return candidate;
        } else |_| {}
    }
    return null;
}

fn spawnDaemonDetached(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
) !void {
    if (builtin.os.tag == .windows) return error.UnsupportedOs;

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

    const resolved_bin = resolveExecutablePath(a, io, environ, daemon_bin) orelse
        (if (std.mem.eql(u8, daemon_bin, "aerogel-prod"))
            resolveExecutablePath(a, io, environ, "aerogel")
        else
            null) orelse
        return error.DaemonBinaryNotFound;

    const log_z = try a.dupeSentinel(u8, paths.log, 0);
    const bin_z = try a.dupeSentinel(u8, resolved_bin, 0);
    const c_argv = try a.allocSentinel(?[*:0]const u8, argv.items.len, null);
    for (argv.items, 0..) |arg, i| {
        const z = try a.dupeSentinel(u8, arg, 0);
        c_argv[i] = z.ptr;
    }

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;

    if (pid == 0) {
        // Detach into new session so closing the launcher terminal never kills the daemon.
        _ = std.c.setsid();

        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            if (devnull > 2) _ = std.c.close(devnull);
        }

        const log_fd = std.c.open(
            log_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true },
            @as(std.c.mode_t, 0o600),
        );
        if (log_fd >= 0) {
            _ = std.c.dup2(log_fd, 1);
            _ = std.c.dup2(log_fd, 2);
            if (log_fd > 2) _ = std.c.close(log_fd);
        }

        _ = std.c.execve(bin_z.ptr, c_argv.ptr, std.c.environ);
        std.c.exit(127);
    }
    // Wait briefly? No, daemon runs independently. Avoid zombie if we don't care,
    // or double-fork? For CLI launchers that exit immediately, PID 1 adopts it.
}

fn ensureDaemonRunning(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: *const socket_util.RuntimePaths,
    options: LaunchOptions,
) !void {
    // Fast path: daemon already accepting pings.
    if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
        resp.deinit();
        return;
    } else |_| {}

    try socket_util.ensurePrivateDir(allocator, io, paths.dir);
    const lock_fd = try socket_util.acquireLock(allocator, paths.lock);
    defer socket_util.releaseLock(lock_fd);

    // Re-check under lock in case another launcher spawned the daemon while we waited.
    if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
        resp.deinit();
        return;
    } else |_| {}

    try spawnDaemonDetached(allocator, io, environ, paths, options);

    const deadline = time_mod.milliTimestamp() + @as(i64, @intCast(options.wait_timeout_ms));
    while (time_mod.milliTimestamp() < deadline) {
        if (sendRawRequest(allocator, paths.socket, "{\"v\":1,\"cmd\":\"ping\"}\n")) |resp| {
            resp.deinit();
            return;
        } else |_| {}
        time_mod.sleepMs(15);
    }
    return error.DaemonStartTimeout;
}

fn runStandaloneFallback(init: std.process.Init, options: LaunchOptions) !LaunchResult {
    const allocator = init.gpa;
    const app = try app_mod.App.init(init, .{
        .config_path = options.config_path,
        .variant = options.variant,
        .working_dir = options.app_dir,
    });
    defer app.deinit();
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

    var paths = try socket_util.resolveRuntimePaths(allocator, init.environ_map, options.socket_path);
    defer paths.deinit(allocator);

    ensureDaemonRunning(allocator, io, init.environ_map, &paths, options) catch |err| {
        if (!shouldFallbackStandalone(false, false, options.fallback_standalone)) return err;
        log_mod.logger.warn("Aerogel daemon unavailable ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };

    const env_subset = try protocol.collectEnvSubset(allocator, init.environ_map, options.extra_env_keys);
    defer allocator.free(env_subset);

    const req_line = try protocol.encodeLaunchRequest(
        allocator,
        abs_cfg,
        abs_dir,
        options.variant,
        options.argv,
        abs_cwd,
        env_subset,
        options.instance_key,
    );
    defer allocator.free(req_line);

    const fd = socket_util.connectUnix(paths.socket) catch |err| {
        if (!shouldFallbackStandalone(false, false, options.fallback_standalone)) return err;
        log_mod.logger.warn("Could not connect to aerogel daemon ({any}); falling back to standalone", .{err});
        return runStandaloneFallback(init, options);
    };
    defer _ = std.c.close(fd);
    if (!socket_util.verifyPeerUid(fd)) return error.DaemonPeerUidMismatch;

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

    return .{
        .mode = .daemon,
        .app_id = try allocator.dupe(u8, resp.value.appId orelse ""),
        .origin = try allocator.dupe(u8, resp.value.origin orelse ""),
        .url = try allocator.dupe(u8, resp.value.url orelse ""),
        .target_id = try allocator.dupe(u8, resp.value.targetId orelse ""),
        .reused = resp.value.reused orelse false,
    };
}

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
