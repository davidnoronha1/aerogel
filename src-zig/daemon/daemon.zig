//! Shared Aerogel daemon host.
//!
//! Thread model (minimal footprint):
//!   - **1 event-loop thread** (main): multiplexes the Unix control socket,
//!     HTTP listener, all bridge WebSockets, the CDP pipe, and an `eventfd`
//!     wakeup for native worker replies/pub-sub — all in one `poll()` loop.
//!     Zero `std.Io.Threaded` pool threads, zero CDP reader thread, zero
//!     thread per WebSocket connection.
//!   - **1 sandboxed worker thread per app with a native module** (explicit
//!     512 KB stack): Landlock is per-thread and native calls can block, so
//!     each native module runs on its own isolated thread.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const config_mod = @import("../config.zig");
const Config = config_mod.Config;
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const bridge_mount = @import("../bridge/http_mount.zig");
const server_mod = @import("../server/http_server.zig");
const HTTPServer = server_mod.HTTPServer;
const sandbox_mod = @import("../security/sandbox.zig");
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const launch_args = @import("launch_args.zig");
const BuiltinFs = builtin_fs_mod.BuiltinFs;
const js_api = @import("../browser/js_api.zig");
const wrapper_mod = @import("../browser/wrapper.zig");
const files_mod = @import("../files/grants.zig");
const FileGrants = files_mod.FileGrants;
const log_mod = @import("../util/log.zig");
const socket_mod = @import("../net/socket.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const origin_mod = @import("origin.zig");
const idle_mod = @import("idle.zig");
const socket_util = @import("socket_util.zig");
const window_url = @import("window_url.zig");
const cdp_host_mod = @import("cdp_host.zig");
const CdpHost = cdp_host_mod.CdpHost;
const ws_conn_mod = @import("ws_conn.zig");
const WsConn = ws_conn_mod.WsConn;
const http_conn = @import("http_conn.zig");

pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 5 * 60 * 1000; // 5 minutes
/// Explicit small stack size for per-app native worker threads (default is 16 MB).
pub const WORKER_STACK_SIZE: usize = 512 * 1024;

pub const Options = struct {
    socket_path: ?[]const u8 = null,
    port: u16 = 0,
    idle_timeout_ms: u64 = DEFAULT_IDLE_TIMEOUT_MS,
    profile_dir: ?[]const u8 = null,
    browser_path: ?[]const u8 = null,
    /// Optional browser wrapper command overriding `AEROGEL_BROWSER_WRAPPER`
    /// (empty string disables an env-configured wrapper).
    browser_wrapper: ?[]const u8 = null,
    /// Optional extra browser arguments (same argv syntax as the wrapper),
    /// overriding `AEROGEL_BROWSER_ARGS` and appended after aerogel's own args.
    browser_args: ?[]const u8 = null,
};

const TargetEntry = struct {
    target_id: []u8,
    session_id: []u8,
    instance_key: ?[]u8 = null,
    window_identity: ?[]u8 = null,
    /// Owner scope for launcher-granted file capabilities of this window.
    /// `0` when the window was opened without file arguments.
    grant_scope: u64 = 0,
};

const DaemonApp = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    slug: []u8,
    config_key: []u8,
    app_id: []u8,
    origin: []u8,
    ws_url: []u8,
    working_dir: []u8,
    config: Config,

    native_cap: ?NativeCapability = null,
    /// Built-in `fs_*` functions, if the config opts in. Runs on `worker_thread`,
    /// inside the worker's Landlock sandbox when that is enabled.
    builtin_fs: ?*BuiltinFs = null,
    /// Per-app file-grant registry. Created with the app, wired into the app's
    /// bridge (native `grant_file` callbacks and `/_aerogel/file/<token>` on
    /// this app's origin), and freed on unload. Tokens never resolve on another
    /// app's origin because each app's sub_server consults only this registry.
    files: *FileGrants,
    bridge: *BridgeServer,
    sub_server: *HTTPServer,
    worker_thread: ?std.Thread = null,

    targets: std.ArrayList(TargetEntry) = .empty,
    unloading: bool = false,

    fn workerMain(self: *DaemonApp) void {
        if (self.config.permissions.sandbox.enabled) {
            const extra = if (self.builtin_fs) |b| b.sandboxPaths(self.allocator) catch null else null;
            defer if (extra) |e| {
                self.allocator.free(e.read);
                self.allocator.free(e.write);
            };
            sandbox_mod.applySandbox(
                self.allocator,
                self.io,
                self.config.permissions.sandbox,
                self.config.allowedPaths,
                self.working_dir,
                if (extra) |e| e.read else @as([]const []const u8, &.{}),
                if (extra) |e| e.write else @as([]const []const u8, &.{}),
            ) catch |err| {
                log_mod.logger.warn("[daemon:{s}] Failed to apply Landlock sandbox: {any}", .{ self.slug, err });
            };
        }
        while (self.bridge.waitForNativeCall()) |req| {
            self.bridge.executeNativeCall(req);
        }
    }

    fn startWorker(self: *DaemonApp) !void {
        if ((self.native_cap == null and self.builtin_fs == null) or self.worker_thread != null) return;
        self.bridge.managed_lifecycle = true;
        self.bridge.stopping.store(false, .release);
        self.worker_thread = try std.Thread.spawn(.{ .stack_size = WORKER_STACK_SIZE }, workerMain, .{self});
    }

    fn deinit(self: *DaemonApp) void {
        self.unloading = true;
        self.bridge.stopWorker();
        if (self.worker_thread) |th| {
            th.join();
            self.worker_thread = null;
        }

        for (self.targets.items) |t| {
            self.allocator.free(t.target_id);
            self.allocator.free(t.session_id);
            if (t.instance_key) |k| self.allocator.free(k);
            if (t.window_identity) |w| self.allocator.free(w);
        }
        self.targets.deinit(self.allocator);

        self.sub_server.deinit();
        self.bridge.deinit();
        if (self.builtin_fs) |b| b.deinit();
        self.files.deinit();
        if (self.native_cap) |*nc| nc.deinit();
        self.config.deinit();

        self.allocator.free(self.slug);
        self.allocator.free(self.config_key);
        self.allocator.free(self.app_id);
        self.allocator.free(self.origin);
        self.allocator.free(self.ws_url);
        self.allocator.free(self.working_dir);
        self.allocator.destroy(self);
    }
};

const LaunchStage = enum {
    pwa_launch_try,
    pwa_install,
    pwa_set_display_mode,
    pwa_launch_retry,
    create_target,
    attach_target,
    pwa_auto_attach,
    add_script,
    navigate,
};

const PendingLaunch = struct {
    allocator: std.mem.Allocator,
    client_fd: platform.Handle,
    app_slug: []u8,
    app_id: []u8,
    origin: []u8,
    app_url: []u8,
    shim_source: []u8,
    instance_key: ?[]u8 = null,
    target_id: ?[]u8 = null,
    session_id: ?[]u8 = null,
    /// Parent session attached to the `"tab"` target returned by `PWA.launch`.
    /// Kept open while the auto-attached `"page"` child session is alive so
    /// Chromium does not detach the child.
    tab_session_id: ?[]u8 = null,
    /// File-grant scope allocated for this window (0 = no file arguments).
    /// Ownership transfers to the TargetEntry in `finishPendingLaunch()`; any
    /// other exit revokes the scope.
    grant_scope: u64 = 0,
    used_pwa: bool = false,
    standalone_display_mode: bool = true,
    /// Tracks whether the `Target.setAutoAttach` command reply has arrived
    /// (the `"page"` `Target.attachedToTarget` event may arrive before or after).
    auto_attach_replied: bool = false,
    stage: LaunchStage,
    pending_cdp_id: u32 = 0,
    deadline_ms: i64,

    fn closeClient(self: *PendingLaunch) void {
        if (platform.handle.isValid(self.client_fd)) {
            platform.handle.close(self.client_fd);
            self.client_fd = platform.invalid_handle;
        }
    }

    fn deinit(self: *PendingLaunch) void {
        self.closeClient();
        self.allocator.free(self.app_slug);
        self.allocator.free(self.app_id);
        self.allocator.free(self.origin);
        self.allocator.free(self.app_url);
        self.allocator.free(self.shim_source);
        if (self.instance_key) |k| self.allocator.free(k);
        if (self.target_id) |t| self.allocator.free(t);
        if (self.session_id) |s| self.allocator.free(s);
        if (self.tab_session_id) |s| self.allocator.free(s);
        self.allocator.destroy(self);
    }
};


const PendingWindowStage = enum {
    get_targets,
    waiting_target,
};

const PendingWindow = struct {
    allocator: std.mem.Allocator,
    client_fd: platform.Handle,
    client_disconnected: bool = false,
    url: []u8,
    existing_targets: std.StringHashMap(void),
    stage: PendingWindowStage = .get_targets,
    pending_cdp_id: u32 = 0,
    deadline_ms: i64,

    fn closeClient(self: *PendingWindow) void {
        if (platform.handle.isValid(self.client_fd)) {
            platform.handle.close(self.client_fd);
            self.client_fd = platform.invalid_handle;
        }
    }

    fn deinit(self: *PendingWindow) void {
        self.closeClient();
        var it = self.existing_targets.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.existing_targets.deinit();
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }
};

const ExternalWindow = struct {
    target_id: []u8,
    fd: platform.Handle,
};

/// Append positional `argv` files when the app config opts in via
/// `"launch": { "grantArgFiles": "read" | "read_write" }`. Default is `none`.
/// Paths resolve against the launcher-provided `cwd`; the daemon probes and
/// re-opens them itself. Access is capped at the configured level, and
/// `read_write` falls back to read-only when the daemon cannot write the file.
fn appendConfiguredLaunchFiles(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(protocol.LaunchFile),
    argv: []const []const u8,
    cwd: ?[]const u8,
    max_access: config_mod.LaunchGrantArgFiles,
) !void {
    if (max_access == .none) return;
    for (argv) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        const candidate = if (std.fs.path.isAbsolute(arg))
            try allocator.dupe(u8, arg)
        else if (cwd) |c|
            try std.fs.path.resolve(allocator, &.{ c, arg })
        else
            continue;
        defer allocator.free(candidate);

        const probe = files_mod.probeLaunchPath(allocator, candidate) catch continue;
        var duplicate = false;
        for (entries.items) |existing| {
            if (std.mem.eql(u8, existing.path, probe.path)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            allocator.free(probe.path);
            continue;
        }
        const write = if (max_access == .read_write) probe.can_write else false;
        entries.append(allocator, .{
            .path = probe.path,
            .read = true,
            .write = write,
        }) catch {
            allocator.free(probe.path);
            return error.OutOfMemory;
        };
    }
}

/// Revoke the grants owned by a closing window (window-scoped launcher files).
fn revokeWindowGrants(app: *DaemonApp, entry: *const TargetEntry) void {
    if (entry.grant_scope != 0) {
        _ = app.files.revokeScope(entry.grant_scope);
    }
}

/// Host-header routing shared by the daemon router middleware and its tests:
/// `<slug>.localhost:<port>` selects the app's own unbound HTTPServer, so
/// `/_aerogel/file/<token>` is resolved only against that app's registry.
fn dispatchByHost(
    port: u16,
    apps: *std.StringHashMap(*DaemonApp),
    req: *server_mod.Request,
    res: *server_mod.Response,
) anyerror!void {
    const slug = origin_mod.routeHostToSlug(req.header("Host"), port, true) orelse {
        try res.send(404, "text/plain; charset=utf-8", "Unknown Aerogel app host");
        return;
    };
    const app = apps.get(slug) orelse {
        try res.send(404, "text/plain; charset=utf-8", "Aerogel app not loaded");
        return;
    };
    if (app.unloading) {
        try res.send(404, "text/plain; charset=utf-8", "Aerogel app unloading");
        return;
    }
    try app.sub_server.dispatchFrom(0, req, res);
}

var global_stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub const Daemon = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    options: Options,
    paths: socket_util.RuntimePaths,
    profile_dir: []u8,
    browser_wrapper_argv: ?[][]const u8 = null,
    browser_args_argv: ?[][]const u8 = null,

    http_server: *HTTPServer,
    http_port: u16,
    http_listen_fd: platform.Handle = platform.invalid_handle,
    control_fd: platform.Handle = platform.invalid_handle,
    /// Wakes the poll loop from native worker threads (eventfd on Linux,
    /// self-pipe elsewhere; see platform/event.zig).
    wake: platform.event.WakeSignal = .{},

    cdp: CdpHost,
    /// Non-blocking HTTP connections and the save worker (http_conn.zig).
    http: http_conn.Engine,

    // All state below is owned exclusively by the single event-loop thread.
    apps_by_slug: std.StringHashMap(*DaemonApp),
    apps_by_config: std.StringHashMap(*DaemonApp),
    target_to_slug: std.StringHashMap([]u8),
    pending_unloads: std.ArrayList(*DaemonApp) = .empty,
    pending_launches: std.ArrayList(*PendingLaunch) = .empty,
    pending_windows: std.ArrayList(*PendingWindow) = .empty,
    external_windows: std.ArrayList(ExternalWindow) = .empty,
    helper_pids: std.ArrayList(platform.process.Pid) = .empty,
    ws_conns: std.ArrayList(*WsConn) = .empty,
    next_conn_id: u64 = 1,

    idle_timer: idle_mod.IdleTimer,
    next_launch_id: u64 = 1,
    next_grant_scope: u64 = 1,
    started_at_ms: i64,
    stop_requested: bool = false,

    pub fn init(process_init: std.process.Init, options: Options) !*Daemon {
        const allocator = process_init.gpa;
        const io = process_init.io;
        time_mod.setIo(io);

        var paths = try socket_util.resolveRuntimePaths(allocator, process_init.environ_map, options.socket_path);
        errdefer paths.deinit(allocator);
        try socket_util.ensurePrivateDir(allocator, io, paths.dir);

        const profile_dir = blk: {
            if (options.profile_dir) |pd| break :blk try allocator.dupe(u8, pd);
            break :blk try platform.process.userDataDir(allocator, process_init.environ_map, &.{ "aerogel", "daemon-browser" });
        };
        errdefer allocator.free(profile_dir);

        const browser_wrapper_argv = try wrapper_mod.parseAndResolve(allocator, io, process_init.environ_map, options.browser_wrapper);
        errdefer if (browser_wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);

        const browser_args_argv = try wrapper_mod.parseArgsFromEnv(allocator, process_init.environ_map, options.browser_args);
        errdefer if (browser_args_argv) |a| wrapper_mod.freeArgv(allocator, a);

        const control_fd = try socket_util.listenControl(allocator, paths.socket);
        errdefer {
            platform.handle.close(control_fd);
            socket_util.unlinkQuiet(allocator, paths.socket);
        }

        var wake = try platform.event.WakeSignal.init();
        errdefer wake.deinit();

        // A stable port keeps each app's origin, and so its stored data,
        // across daemon restarts. Derived from the profile the data is in.
        const preferred_port = if (options.port != 0) options.port else socket_mod.stablePort(profile_dir);
        const http_server = try HTTPServer.init(
            allocator,
            io,
            preferred_port,
            "http://localhost:0",
            .{ .disk = "." },
            null,
            null,
        );
        errdefer http_server.deinit();
        if (http_server.port != preferred_port) {
            log_mod.logger.warn("[daemon] Port {d} is taken; using {d}. Pages get new origins and will not see stored data until it is free again.", .{ preferred_port, http_server.port });
        }

        const self = try allocator.create(Daemon);
        errdefer allocator.destroy(self);

        const now = time_mod.milliTimestamp();
        const http_listen_fd = http_server.listener.?.server.socket.handle;
        ws_conn_mod.setNonBlocking(http_listen_fd);
        ws_conn_mod.setNonBlocking(control_fd);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .environ_map = process_init.environ_map,
            .options = options,
            .paths = paths,
            .profile_dir = profile_dir,
            .browser_wrapper_argv = browser_wrapper_argv,
            .browser_args_argv = browser_args_argv,
            .http_server = http_server,
            .http_port = http_server.port,
            .http_listen_fd = http_listen_fd,
            .control_fd = control_fd,
            .wake = wake,
            .cdp = undefined,
            .http = undefined,
            .apps_by_slug = std.StringHashMap(*DaemonApp).init(allocator),
            .apps_by_config = std.StringHashMap(*DaemonApp).init(allocator),
            .target_to_slug = std.StringHashMap([]u8).init(allocator),
            .idle_timer = idle_mod.IdleTimer.init(options.idle_timeout_ms, now),
            .started_at_ms = now,
        };

        self.cdp = CdpHost.init(allocator, io, .{
            .ctx = self,
            .on_target_destroyed = onTargetDestroyed,
            .on_target_detached = onTargetDetached,
            .on_browser_disconnected = onBrowserDisconnected,
            .on_response = onCdpResponse,
            .on_target_attached = onTargetAttached,
            .on_target_info = onTargetInfo,
        });

        self.http = try http_conn.Engine.init(allocator, io, http_server, self, onWorkerNotify);
        errdefer self.http.deinit();
        self.http.released_ctx = self;
        self.http.released_fn = onHttpSocketReleased;

        try http_server.useNamed("daemon_router", self, daemonRouterMiddleware);

        const server_origin = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.http_port});
        defer allocator.free(server_origin);
        try http_server.setOrigin(server_origin);

        return self;
    }

    fn onWorkerNotify(ctx: ?*anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        self.wake.signal();
    }

    fn onWsUpgrade(
        ctx: ?*anyopaque,
        bridge: *BridgeServer,
        fd: platform.Handle,
        leftover: []const u8,
    ) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        const conn_id = self.next_conn_id;
        self.next_conn_id += 1;
        const conn = WsConn.init(self.allocator, conn_id, fd, leftover, bridge) catch {
            platform.handle.close(fd);
            return;
        };
        self.ws_conns.append(self.allocator, conn) catch {
            conn.deinit();
            return;
        };
        // The 101 head is still in the HTTP connection's output; frames that
        // arrived with it are processed in `onHttpSocketReleased`, after it.
    }

    /// The HTTP connection on `fd` was upgraded to a WebSocket: send the 101
    /// head first, then process frames that arrived with the request.
    fn onHttpSocketReleased(ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        for (self.ws_conns.items) |conn| {
            if (conn.fd != fd or conn.closed) continue;
            conn.queueRawEncoded(pending) catch {
                conn.closed = true;
                return;
            };
            if (conn.rx_buf.items.len > 0) conn.processBufferedFrames();
            return;
        }
        // Not found: `onWsUpgrade` failed and already closed `fd`.
    }

    pub fn run(self: *Daemon) !void {
        global_stop_requested.store(false, .release);
        platform.process.installStopHandler(&global_stop_requested);

        log_mod.logger.info(
            "Aerogel daemon listening (pid={d}, socket={s}, http=127.0.0.1:{d}, idleTimeoutMs={d}, mode=event-loop)",
            .{ platform.process.currentPid(), self.paths.socket, self.http_port, self.options.idle_timeout_ms },
        );

        const POLL = platform.event.POLL;
        const pollFd = platform.event.pollFd;
        var pollfds: std.ArrayList(platform.event.PollFd) = .empty;
        defer pollfds.deinit(self.allocator);

        while (!self.stop_requested and !global_stop_requested.load(.acquire)) {
            self.flushBridgeQueues();
            self.reapClosedWsConns();
            self.reapPendingUnloads();
            self.reapHelperPids();
            self.sweepPendingLaunches();
            self.sweepPendingWindows();
            self.http.sweep();

            const now = time_mod.milliTimestamp();
            if (self.pending_launches.items.len == 0 and self.pending_windows.items.len == 0 and self.idle_timer.shouldExit(now)) {
                log_mod.logger.info("Idle timeout reached with no open windows; exiting cleanly", .{});
                break;
            }

            pollfds.clearRetainingCapacity();
            // Fixed slots: 0=control, 1=http, 2=wake, optional cdp_read_fd.
            try pollfds.append(self.allocator, pollFd(self.control_fd, POLL.IN));
            try pollfds.append(self.allocator, pollFd(self.http_listen_fd, POLL.IN));
            try pollfds.append(self.allocator, pollFd(self.wake.pollHandle(), POLL.IN));

            const cdp_idx: ?usize = if (self.cdp.readFd()) |cfd| blk: {
                const idx = pollfds.items.len;
                try pollfds.append(self.allocator, pollFd(cfd, POLL.IN));
                break :blk idx;
            } else null;

            const ws_start = pollfds.items.len;
            for (self.ws_conns.items) |conn| {
                var ev: i16 = POLL.IN;
                if (conn.hasPendingWrite()) ev |= POLL.OUT;
                try pollfds.append(self.allocator, pollFd(conn.fd, ev));
            }
            try self.http.appendPollFds(&pollfds, self.allocator);

            const pw_start = pollfds.items.len;
            const pw_count = self.pending_windows.items.len;
            for (self.pending_windows.items) |pw| {
                const fd = if (!pw.client_disconnected and platform.handle.isValid(pw.client_fd)) pw.client_fd else platform.invalid_handle;
                try pollfds.append(self.allocator, pollFd(fd, if (platform.handle.isValid(fd)) POLL.IN else 0));
            }

            const ew_start = pollfds.items.len;
            const ew_count = self.external_windows.items.len;
            for (self.external_windows.items) |ew| {
                try pollfds.append(self.allocator, pollFd(ew.fd, POLL.IN));
            }

            const timeout_ms: i32 = blk: {
                if (self.pending_launches.items.len > 0 or self.pending_windows.items.len > 0) break :blk 50;
                const rem = self.idle_timer.remainingMs(now) orelse break :blk 200;
                break :blk @intCast(@min(@as(u64, 200), @max(@as(u64, 1), rem)));
            };

            const prc = platform.event.poll(pollfds.items, timeout_ms) catch |err| {
                if (err == error.Interrupted) continue;
                break;
            };
            if (prc == 0) continue;

            // 1. Wake signal (worker thread finished call or enqueued topic message).
            if ((pollfds.items[2].revents & POLL.IN) != 0) {
                self.wake.drain();
                self.flushBridgeQueues();
                self.http.onWake();
            }

            // 2. WebSocket connections.
            const ws_count = self.ws_conns.items.len;
            var wi: usize = 0;
            while (wi < ws_count and ws_start + wi < pollfds.items.len) : (wi += 1) {
                const rev = pollfds.items[ws_start + wi].revents;
                if (rev == 0) continue;
                const conn = self.ws_conns.items[wi];
                if ((rev & (POLL.ERR | POLL.HUP | POLL.NVAL)) != 0) {
                    if ((rev & POLL.IN) != 0) conn.onReadable();
                    conn.closed = true;
                    continue;
                }
                if ((rev & POLL.IN) != 0) conn.onReadable();
                if ((rev & POLL.OUT) != 0) conn.flushWritable();
            }

            // 3. HTTP connections advance one step each (never block), then
            //    newly queued connections are accepted.
            self.http.processReady(pollfds.items);
            if ((pollfds.items[1].revents & POLL.IN) != 0) {
                self.http.acceptReady();
            }

            // 4. External/pending window control connections.
            self.processPendingWindowPolls(pollfds.items, pw_start, pw_count);
            self.processExternalWindowPolls(pollfds.items, ew_start, ew_count);

            // 5. CDP pipe (events & crash detection).
            if (cdp_idx) |cidx| {
                const rev = pollfds.items[cidx].revents;
                if ((rev & (POLL.IN | POLL.HUP | POLL.ERR)) != 0) {
                    self.cdp.pumpReadable();
                }
            }

            // 6. Control Unix socket.
            if ((pollfds.items[0].revents & POLL.IN) != 0) {
                while (true) {
                    const client_fd = platform.ipc.accept(self.control_fd) orelse break;
                    self.handleControlClient(client_fd);
                }
            }
        }
    }

    fn flushBridgeQueues(self: *Daemon) void {
        var frames: std.ArrayList(bridge_mod.OutboundFrame) = .empty;
        defer frames.deinit(self.allocator);
        var msgs: std.ArrayList(bridge_mod.QueuedMessage) = .empty;
        defer msgs.deinit(self.allocator);
        var enc_buf: std.ArrayList(u8) = .empty;
        defer enc_buf.deinit(self.allocator);
        var raw_msg: std.ArrayList(u8) = .empty;
        defer raw_msg.deinit(self.allocator);

        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            const br = app_ptr.*.bridge;

            frames.clearRetainingCapacity();
            br.drainOutboundFrames(&frames);
            for (frames.items) |f| {
                defer self.allocator.free(f.data);
                for (self.ws_conns.items) |conn| {
                    if (conn.closed or !conn.authenticated or conn.bridge != br) continue;
                    if (f.conn_id == 0 or conn.id == f.conn_id) {
                        conn.queueFrame(.binary, f.data) catch {
                            conn.closed = true;
                        };
                    }
                }
            }

            msgs.clearRetainingCapacity();
            br.drainQueuedMessages(&msgs);
            for (msgs.items) |m| {
                defer {
                    self.allocator.free(m.topic);
                    self.allocator.free(m.data);
                }
                const frame_len = 10 + m.topic.len + m.data.len;
                raw_msg.resize(self.allocator, frame_len) catch continue;
                const buf = raw_msg.items;
                std.mem.writeInt(u32, buf[0..4], 0, .little);
                std.mem.writeInt(u16, buf[4..6], bridge_mod.StatusMessage, .little);
                std.mem.writeInt(u16, buf[6..8], 0, .little);
                std.mem.writeInt(u16, buf[8..10], @intCast(m.topic.len), .little);
                @memcpy(buf[10 .. 10 + m.topic.len], m.topic);
                if (m.data.len > 0) @memcpy(buf[10 + m.topic.len ..], m.data);

                enc_buf.clearRetainingCapacity();
                ws_conn_mod.appendEncodedFrame(self.allocator, &enc_buf, .binary, buf) catch continue;
                for (self.ws_conns.items) |conn| {
                    if (conn.closed or !conn.authenticated or conn.bridge != br) continue;
                    conn.queueRawEncoded(enc_buf.items) catch {
                        conn.closed = true;
                    };
                }
            }
        }
    }

    fn reapClosedWsConns(self: *Daemon) void {
        var i: usize = 0;
        while (i < self.ws_conns.items.len) {
            if (self.ws_conns.items[i].closed) {
                const conn = self.ws_conns.swapRemove(i);
                conn.deinit();
            } else {
                i += 1;
            }
        }
    }

    fn closeConnsForBridge(self: *Daemon, br: *BridgeServer) void {
        var i: usize = 0;
        while (i < self.ws_conns.items.len) {
            if (self.ws_conns.items[i].bridge == br) {
                const conn = self.ws_conns.swapRemove(i);
                conn.deinit();
            } else {
                i += 1;
            }
        }
    }

    fn daemonRouterMiddleware(
        ctx: ?*anyopaque,
        req: *server_mod.Request,
        res: *server_mod.Response,
        next: *const server_mod.Next,
    ) anyerror!void {
        _ = next;
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
        return dispatchByHost(self.http_port, &self.apps_by_slug, req, res);
    }

    fn onTargetDestroyed(ctx: *anyopaque, target_id: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        self.removeTarget(target_id);
    }

    fn onTargetDetached(ctx: *anyopaque, session_id: []const u8, target_id_opt: ?[]const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (target_id_opt) |tid| {
            self.removeTarget(tid);
            return;
        }
        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            for (app_ptr.*.targets.items) |t| {
                if (std.mem.eql(u8, t.session_id, session_id)) {
                    const tid_copy = self.allocator.dupe(u8, t.target_id) catch return;
                    defer self.allocator.free(tid_copy);
                    self.removeTarget(tid_copy);
                    return;
                }
            }
        }
    }

    fn findExternalWindowIndex(self: *const Daemon, target_id: []const u8) ?usize {
        for (self.external_windows.items, 0..) |ew, i| {
            if (std.mem.eql(u8, ew.target_id, target_id)) return i;
        }
        return null;
    }

    fn writeBestEffort(fd: platform.Handle, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = platform.handle.write(fd, bytes[off..]) catch return false;
            if (n == 0) return false;
            off += n;
        }
        return true;
    }

    fn sendClosedAndClose(fd: platform.Handle) void {
        if (!platform.handle.isValid(fd)) return;
        _ = writeBestEffort(fd, "{\"event\":\"closed\"}\n");
        platform.handle.close(fd);
    }

    fn reapHelperPids(self: *Daemon) void {
        var i: usize = 0;
        while (i < self.helper_pids.items.len) {
            if (platform.process.hasExited(self.helper_pids.items[i])) {
                _ = self.helper_pids.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn closeExternalWindowByIndex(self: *Daemon, idx: usize, notify_client: bool) void {
        const now = time_mod.milliTimestamp();
        const ew = self.external_windows.swapRemove(idx);
        defer self.allocator.free(ew.target_id);
        self.idle_timer.onWindowClosed(now);
        if (notify_client) {
            sendClosedAndClose(ew.fd);
        } else if (platform.handle.isValid(ew.fd)) {
            platform.handle.close(ew.fd);
        }
        log_mod.logger.info("[daemon] External window closed targetId={s} ({d} total)", .{
            ew.target_id, self.idle_timer.active_windows,
        });
    }

    fn closeAllExternalWindows(self: *Daemon) void {
        while (self.external_windows.items.len > 0) {
            self.closeExternalWindowByIndex(self.external_windows.items.len - 1, true);
        }
    }

    fn failPendingWindow(self: *Daemon, pw: *PendingWindow, code: []const u8, msg: []const u8) void {
        if (!pw.client_disconnected and platform.handle.isValid(pw.client_fd)) {
            self.writeError(pw.client_fd, code, msg);
        }
        pw.deinit();
    }

    fn failAllPendingWindows(self: *Daemon, code: []const u8, msg: []const u8) void {
        if (self.pending_windows.items.len == 0) return;
        const batch = self.pending_windows.toOwnedSlice(self.allocator) catch return;
        defer self.allocator.free(batch);
        for (batch) |pw| self.failPendingWindow(pw, code, msg);
    }

    fn sweepPendingWindows(self: *Daemon) void {
        const now = time_mod.milliTimestamp();
        var i: usize = 0;
        while (i < self.pending_windows.items.len) {
            const pw = self.pending_windows.items[i];
            if (now >= pw.deadline_ms) {
                _ = self.pending_windows.swapRemove(i);
                self.failPendingWindow(pw, "window_open_failed", "Timeout");
            } else {
                i += 1;
            }
        }
    }

    fn isClientDisconnected(fd: platform.Handle, rev: i16) bool {
        const POLL = platform.event.POLL;
        if ((rev & (POLL.ERR | POLL.HUP | POLL.NVAL)) != 0) return true;
        if ((rev & POLL.IN) != 0) {
            var buf: [256]u8 = undefined;
            while (true) {
                const n = platform.handle.read(fd, &buf) catch |err| {
                    if (err == error.WouldBlock) return false;
                    return true;
                };
                if (n == 0) return true;
            }
        }
        return false;
    }

    fn processPendingWindowPolls(
        self: *Daemon,
        pollfds: []const platform.event.PollFd,
        start: usize,
        count: usize,
    ) void {
        var i: usize = 0;
        while (i < count and start + i < pollfds.len and i < self.pending_windows.items.len) : (i += 1) {
            const pw = self.pending_windows.items[i];
            if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) continue;
            const rev = pollfds[start + i].revents;
            if (rev == 0) continue;
            if (isClientDisconnected(pw.client_fd, rev)) {
                pw.client_disconnected = true;
                pw.closeClient();
            }
        }
    }

    fn processExternalWindowPolls(
        self: *Daemon,
        pollfds: []const platform.event.PollFd,
        start: usize,
        count: usize,
    ) void {
        const cdp = @import("../protocol/cdp.zig");
        var to_close: std.ArrayList(usize) = .empty;
        defer to_close.deinit(self.allocator);

        var i: usize = 0;
        while (i < count and start + i < pollfds.len and i < self.external_windows.items.len) : (i += 1) {
            const rev = pollfds[start + i].revents;
            if (rev == 0) continue;
            if (isClientDisconnected(self.external_windows.items[i].fd, rev)) {
                to_close.append(self.allocator, i) catch {};
            }
        }

        // Remove in descending index order so swapRemove never invalidates earlier indices.
        var j = to_close.items.len;
        while (j > 0) {
            j -= 1;
            const idx = to_close.items[j];
            if (idx >= self.external_windows.items.len) continue;
            const tid = self.external_windows.items[idx].target_id;
            if (self.cdp.isAlive()) {
                _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                    .targetId = tid,
                }) catch {};
            }
            self.closeExternalWindowByIndex(idx, false);
        }
    }

    fn removeTarget(self: *Daemon, target_id: []const u8) void {
        const now = time_mod.milliTimestamp();
        const kv = self.target_to_slug.fetchRemove(target_id) orelse {
            if (self.findExternalWindowIndex(target_id)) |idx| {
                self.closeExternalWindowByIndex(idx, true);
            }
            return;
        };
        const slug = kv.value;
        defer self.allocator.free(kv.key);
        defer self.allocator.free(slug);

        self.idle_timer.onWindowClosed(now);

        if (self.apps_by_slug.get(slug)) |app| {
            for (app.targets.items, 0..) |t, i| {
                if (std.mem.eql(u8, t.target_id, target_id)) {
                    revokeWindowGrants(app, &t);
                    self.allocator.free(t.target_id);
                    self.allocator.free(t.session_id);
                    if (t.instance_key) |k| self.allocator.free(k);
                    if (t.window_identity) |w| self.allocator.free(w);
                    _ = app.targets.swapRemove(i);
                    break;
                }
            }
            log_mod.logger.info("[daemon:{s}] Window closed ({d} remaining, {d} total)", .{
                app.slug, app.targets.items.len, self.idle_timer.active_windows,
            });
            if (app.config.unloadOnClose and app.targets.items.len == 0) {
                self.detachApp(app);
            }
        }
    }

    fn onBrowserDisconnected(ctx: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const now = time_mod.milliTimestamp();

        var tit = self.target_to_slug.iterator();
        while (tit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.target_to_slug.clearRetainingCapacity();

        var to_unload: std.ArrayList(*DaemonApp) = .empty;
        defer to_unload.deinit(self.allocator);

        var ait = self.apps_by_slug.valueIterator();
        while (ait.next()) |app_ptr| {
            const app = app_ptr.*;
            for (app.targets.items) |*t| {
                revokeWindowGrants(app, t);
                self.allocator.free(t.target_id);
                self.allocator.free(t.session_id);
                if (t.instance_key) |k| self.allocator.free(k);
                if (t.window_identity) |w| self.allocator.free(w);
            }
            app.targets.clearRetainingCapacity();
            if (app.config.unloadOnClose) {
                to_unload.append(self.allocator, app) catch {};
            }
        }
        for (to_unload.items) |app| self.detachApp(app);
        self.failAllPendingLaunches("browser_disconnected", "Chromium disconnected during launch");
        self.failAllPendingWindows("browser_disconnected", "Chromium disconnected while opening window");
        self.closeAllExternalWindows();
        self.idle_timer.onAllWindowsLost(now);
    }

    fn revokePendingScope(self: *Daemon, pl: *const PendingLaunch) void {
        if (pl.grant_scope == 0) return;
        if (self.apps_by_slug.get(pl.app_slug)) |app| {
            if (!app.unloading) _ = app.files.revokeScope(pl.grant_scope);
        }
    }

    fn failPendingLaunch(self: *Daemon, pl: *PendingLaunch, code: []const u8, msg: []const u8) void {
        self.revokePendingScope(pl);
        if (platform.handle.isValid(pl.client_fd)) {
            self.writeError(pl.client_fd, code, msg);
        }
        pl.deinit();
    }

    fn failAllPendingLaunches(self: *Daemon, code: []const u8, msg: []const u8) void {
        if (self.pending_launches.items.len == 0) return;
        const batch = self.pending_launches.toOwnedSlice(self.allocator) catch return;
        defer self.allocator.free(batch);
        for (batch) |pl| self.failPendingLaunch(pl, code, msg);
    }

    fn sweepPendingLaunches(self: *Daemon) void {
        const now = time_mod.milliTimestamp();
        var i: usize = 0;
        while (i < self.pending_launches.items.len) {
            const pl = self.pending_launches.items[i];
            if (now >= pl.deadline_ms) {
                _ = self.pending_launches.swapRemove(i);
                self.failPendingLaunch(pl, "window_open_failed", "Timeout");
            } else {
                i += 1;
            }
        }
    }

    fn onTargetAttached(
        ctx: *anyopaque,
        parent_session_id: ?[]const u8,
        child_session_id: []const u8,
        target_id: []const u8,
        target_type: []const u8,
    ) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, target_type, "page")) return;
        const parent_sid = parent_session_id orelse return;

        var idx_opt: ?usize = null;
        for (self.pending_launches.items, 0..) |pl, i| {
            if (pl.stage != .pwa_auto_attach) continue;
            const tab_sid = pl.tab_session_id orelse continue;
            if (!std.mem.eql(u8, tab_sid, parent_sid)) continue;
            if (pl.session_id != null) return;
            idx_opt = i;
            break;
        }
        const idx = idx_opt orelse return;
        const pl = self.pending_launches.items[idx];

        const owned_tid = self.allocator.dupe(u8, target_id) catch {
            _ = self.pending_launches.swapRemove(idx);
            self.failPendingLaunch(pl, "oom", "OutOfMemory");
            return;
        };
        const owned_sid = self.allocator.dupe(u8, child_session_id) catch {
            self.allocator.free(owned_tid);
            _ = self.pending_launches.swapRemove(idx);
            self.failPendingLaunch(pl, "oom", "OutOfMemory");
            return;
        };
        if (pl.target_id) |old| self.allocator.free(old);
        pl.target_id = owned_tid;
        pl.session_id = owned_sid;

        if (pl.auto_attach_replied) {
            _ = self.pending_launches.swapRemove(idx);
            self.sendPageSetupAndAddScript(pl);
        }
    }

    fn sendPageSetupAndAddScript(self: *Daemon, pl: *PendingLaunch) void {
        const cdp = @import("../protocol/cdp.zig");
        _ = self.cdp.sendAsync("Page.enable", pl.session_id, null) catch {};
        _ = self.cdp.sendAsync("Runtime.enable", pl.session_id, null) catch {};
        pl.stage = .add_script;
        pl.pending_cdp_id = self.cdp.sendAsyncTyped(cdp.AddScriptParams, "Page.addScriptToEvaluateOnNewDocument", pl.session_id, .{
            .source = pl.shim_source,
        }) catch |err| {
            self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
            return;
        };
        self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
    }

    fn onTargetInfo(
        ctx: *anyopaque,
        target_id: []const u8,
        target_type: []const u8,
        url: []const u8,
    ) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, target_type, "page")) return;
        if (target_id.len == 0 or url.len == 0) return;
        if (self.target_to_slug.contains(target_id)) return;
        if (self.findExternalWindowIndex(target_id) != null) return;

        var idx_opt: ?usize = null;
        for (self.pending_windows.items, 0..) |pw, i| {
            if (pw.stage != .waiting_target) continue;
            if (pw.existing_targets.contains(target_id)) continue;
            if (window_url.windowUrlMatches(pw.url, url)) {
                idx_opt = i;
                break;
            }
        }
        const idx = idx_opt orelse return;
        const pw = self.pending_windows.swapRemove(idx);
        defer pw.deinit();

        if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) {
            const cdp = @import("../protocol/cdp.zig");
            if (self.cdp.isAlive()) {
                _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                    .targetId = target_id,
                }) catch {};
            }
            return;
        }

        const owned_tid = self.allocator.dupe(u8, target_id) catch {
            self.writeError(pw.client_fd, "oom", "OutOfMemory");
            return;
        };

        const reply = protocol.encodeLine(self.allocator, protocol.WindowResponse{
            .targetId = owned_tid,
        }) catch {
            self.allocator.free(owned_tid);
            self.writeError(pw.client_fd, "oom", "OutOfMemory");
            return;
        };
        defer self.allocator.free(reply);

        if (!writeBestEffort(pw.client_fd, reply)) {
            const cdp = @import("../protocol/cdp.zig");
            if (self.cdp.isAlive()) {
                _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                    .targetId = owned_tid,
                }) catch {};
            }
            self.allocator.free(owned_tid);
            return;
        }

        const fd = pw.client_fd;
        pw.client_fd = platform.invalid_handle;
        self.external_windows.append(self.allocator, .{
            .target_id = owned_tid,
            .fd = fd,
        }) catch {
            const cdp = @import("../protocol/cdp.zig");
            if (self.cdp.isAlive()) {
                _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                    .targetId = owned_tid,
                }) catch {};
            }
            platform.handle.close(fd);
            self.allocator.free(owned_tid);
            return;
        };
        self.idle_timer.onWindowOpened();
        log_mod.logger.info("[daemon] Opened external app window targetId={s} url={s} ({d} total)", .{
            owned_tid, pw.url, self.idle_timer.active_windows,
        });
    }

    fn advancePendingWindow(self: *Daemon, pw: *PendingWindow, raw_json: []const u8) void {
        if (pw.stage != .get_targets) return;
        const cdp = @import("../protocol/cdp.zig");
        const Parsed = struct {
            result: ?cdp.GetTargetsResult = null,
            @"error": ?cdp.CdpErrorDetail = null,
        };
        const parsed = std.json.parseFromSlice(Parsed, self.allocator, raw_json, .{
            .ignore_unknown_fields = true,
        }) catch {
            self.failPendingWindow(pw, "window_open_failed", "InvalidCdpResponse");
            return;
        };
        defer parsed.deinit();

        if (parsed.value.@"error") |e| {
            self.failPendingWindow(pw, "window_open_failed", e.message orelse "GetTargetsFailed");
            return;
        }

        if (parsed.value.result) |res| {
            for (res.targetInfos) |ti| {
                if (ti.targetId.len == 0) continue;
                const key = self.allocator.dupe(u8, ti.targetId) catch {
                    self.failPendingWindow(pw, "oom", "OutOfMemory");
                    return;
                };
                const gop = pw.existing_targets.getOrPut(key) catch {
                    self.allocator.free(key);
                    self.failPendingWindow(pw, "oom", "OutOfMemory");
                    return;
                };
                if (gop.found_existing) self.allocator.free(key);
            }
        }

        if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) {
            pw.deinit();
            return;
        }

        const browser_path = self.cdp.browser_path orelse {
            self.failPendingWindow(pw, "browser_not_running", "Browser path unavailable");
            return;
        };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const udir_arg = std.fmt.allocPrint(a, "--user-data-dir={s}", .{self.profile_dir}) catch {
            self.failPendingWindow(pw, "oom", "OutOfMemory");
            return;
        };
        const app_arg = std.fmt.allocPrint(a, "--app={s}", .{pw.url}) catch {
            self.failPendingWindow(pw, "oom", "OutOfMemory");
            return;
        };
        // Spawn the browser directly (NOT through the wrapper) so it hands the
        // URL off to the already-running daemon browser and exits.
        const argv = [_][]const u8{ browser_path, udir_arg, app_arg };
        log_mod.logger.info("[daemon] Opening external app window: {s} --user-data-dir={s} --app={s}", .{
            browser_path, self.profile_dir, pw.url,
        });
        const pid = platform.process.spawnBackground(a, browser_path, &argv, self.paths.log) catch |err| {
            self.failPendingWindow(pw, "window_open_failed", @errorName(err));
            return;
        };
        self.helper_pids.append(self.allocator, pid) catch {};

        pw.stage = .waiting_target;
        pw.pending_cdp_id = 0;
        self.pending_windows.append(self.allocator, pw) catch {
            self.failPendingWindow(pw, "oom", "OutOfMemory");
            return;
        };
    }

    fn onCdpResponse(ctx: *anyopaque, id: u32, raw_json: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        for (self.pending_launches.items, 0..) |pl, i| {
            if (pl.pending_cdp_id != 0 and pl.pending_cdp_id == id) {
                const taken = self.pending_launches.swapRemove(i);
                self.advancePendingLaunch(taken, raw_json);
                return;
            }
        }
        for (self.pending_windows.items, 0..) |pw, i| {
            if (pw.pending_cdp_id != 0 and pw.pending_cdp_id == id) {
                const taken = self.pending_windows.swapRemove(i);
                self.advancePendingWindow(taken, raw_json);
                return;
            }
        }
    }

    fn sendCreateTarget(self: *Daemon, pl: *PendingLaunch) !void {
        const CreateParams = struct { url: []const u8, newWindow: bool = true };
        pl.stage = .create_target;
        pl.used_pwa = false;
        pl.standalone_display_mode = false;
        pl.pending_cdp_id = try self.cdp.sendAsyncTyped(CreateParams, "Target.createTarget", null, .{
            .url = "about:blank",
            .newWindow = true,
        });
    }

    fn sendAttachTarget(self: *Daemon, pl: *PendingLaunch, tid_raw: []const u8) !void {
        if (pl.target_id) |old| self.allocator.free(old);
        pl.target_id = try self.allocator.dupe(u8, tid_raw);
        pl.stage = .attach_target;
        pl.pending_cdp_id = try self.cdp.sendAsyncTyped(
            @import("../protocol/cdp.zig").AttachToTargetParams,
            "Target.attachToTarget",
            null,
            .{ .targetId = pl.target_id.?, .flatten = true },
        );
    }

    fn extractStringField(result_val: ?std.json.Value, key: []const u8) ?[]const u8 {
        const res = result_val orelse return null;
        if (res != .object) return null;
        const v = res.object.get(key) orelse return null;
        if (v != .string) return null;
        return v.string;
    }

    fn advancePendingLaunch(self: *Daemon, pl: *PendingLaunch, raw_json: []const u8) void {
        const cdp = @import("../protocol/cdp.zig");
        const pwa = @import("../protocol/pwa.zig");

        const GenericResp = struct {
            result: ?std.json.Value = null,
            @"error": ?cdp.CdpErrorDetail = null,
        };
        const parsed = std.json.parseFromSlice(GenericResp, self.allocator, raw_json, .{
            .ignore_unknown_fields = true,
        }) catch {
            self.failPendingLaunch(pl, "window_open_failed", "InvalidCdpResponse");
            return;
        };
        defer parsed.deinit();

        const has_err = (parsed.value.@"error" != null);
        if (has_err) {
            const err_msg = parsed.value.@"error".?.message orelse "unknown";
            log_mod.logger.warn("[daemon:{s}] CDP error in stage {s}: {s}", .{ pl.app_slug, @tagName(pl.stage), err_msg });
        }

        switch (pl.stage) {
            .pwa_launch_try => {
                const tid = if (!has_err) extractStringField(parsed.value.result, "targetId") else null;
                if (tid) |t| {
                    if (t.len > 0) {
                        pl.used_pwa = true;
                        self.sendAttachTarget(pl, t) catch |err| {
                            self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                            return;
                        };
                        self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                        return;
                    }
                }
                const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                defer self.allocator.free(manifest_id);
                const install_url = std.fmt.allocPrint(self.allocator, "{s}/", .{std.mem.trimEnd(u8, pl.origin, "/")}) catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                defer self.allocator.free(install_url);
                pl.stage = .pwa_install;
                pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.InstallParams, "PWA.install", null, .{
                    .manifestId = manifest_id,
                    .installUrlOrBundleUrl = install_url,
                }) catch {
                    self.sendCreateTarget(pl) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .pwa_install => {
                if (!has_err) {
                    const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                        self.failPendingLaunch(pl, "oom", "OutOfMemory");
                        return;
                    };
                    defer self.allocator.free(manifest_id);
                    pl.stage = .pwa_set_display_mode;
                    pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.ChangeAppUserSettingsParams, "PWA.changeAppUserSettings", null, .{
                        .manifestId = manifest_id,
                        .displayMode = .standalone,
                    }) catch {
                        pl.standalone_display_mode = false;
                        self.sendCreateTarget(pl) catch |err| {
                            self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                            return;
                        };
                        self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                }
                self.sendCreateTarget(pl) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .pwa_set_display_mode => {
                pl.standalone_display_mode = !has_err;
                if (has_err) {
                    log_mod.logger.warn("[daemon:{s}] PWA.changeAppUserSettings(standalone) failed; window identity will not be reported", .{pl.app_slug});
                }
                const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                defer self.allocator.free(manifest_id);
                pl.stage = .pwa_launch_retry;
                pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.LaunchParams, "PWA.launch", null, .{
                    .manifestId = manifest_id,
                    .url = pl.app_url,
                }) catch {
                    self.sendCreateTarget(pl) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .pwa_launch_retry => {
                const tid = if (!has_err) extractStringField(parsed.value.result, "targetId") else null;
                if (tid) |t| {
                    if (t.len > 0) {
                        pl.used_pwa = true;
                        self.sendAttachTarget(pl, t) catch |err| {
                            self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                            return;
                        };
                        self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                        return;
                    }
                }
                self.sendCreateTarget(pl) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .create_target => {
                if (has_err) {
                    self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "CdpFailed");
                    return;
                }
                const tid = extractStringField(parsed.value.result, "targetId") orelse {
                    self.failPendingLaunch(pl, "window_open_failed", "TargetNotFound");
                    return;
                };
                if (tid.len == 0) {
                    self.failPendingLaunch(pl, "window_open_failed", "TargetNotFound");
                    return;
                }
                self.sendAttachTarget(pl, tid) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .attach_target => {
                if (has_err) {
                    self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AttachFailed");
                    return;
                }
                const sid_raw = extractStringField(parsed.value.result, "sessionId") orelse {
                    self.failPendingLaunch(pl, "window_open_failed", "SessionNotFound");
                    return;
                };
                if (sid_raw.len == 0) {
                    self.failPendingLaunch(pl, "window_open_failed", "SessionNotFound");
                    return;
                }
                if (pl.used_pwa) {
                    // PWA.launch returns a "tab" target, whose session has no Page domain.
                    // Discard the tab target id and auto-attach its "page" child instead.
                    if (pl.target_id) |tab_tid| {
                        self.allocator.free(tab_tid);
                        pl.target_id = null;
                    }
                    pl.tab_session_id = self.allocator.dupe(u8, sid_raw) catch {
                        self.failPendingLaunch(pl, "oom", "OutOfMemory");
                        return;
                    };
                    pl.auto_attach_replied = false;
                    pl.stage = .pwa_auto_attach;
                    const SetAutoAttachParams = struct {
                        autoAttach: bool = true,
                        waitForDebuggerOnStart: bool = false,
                        flatten: bool = true,
                    };
                    pl.pending_cdp_id = self.cdp.sendAsyncTyped(
                        SetAutoAttachParams,
                        "Target.setAutoAttach",
                        pl.tab_session_id,
                        .{},
                    ) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                }
                pl.session_id = self.allocator.dupe(u8, sid_raw) catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                self.sendPageSetupAndAddScript(pl);
            },
            .pwa_auto_attach => {
                if (has_err) {
                    self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AutoAttachFailed");
                    return;
                }
                pl.auto_attach_replied = true;
                pl.pending_cdp_id = 0;
                if (pl.session_id != null and pl.target_id != null) {
                    self.sendPageSetupAndAddScript(pl);
                    return;
                }
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .add_script => {
                if (has_err) {
                    self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AddScriptFailed");
                    return;
                }
                pl.stage = .navigate;
                if (pl.used_pwa) {
                    pl.pending_cdp_id = self.cdp.sendAsync("Page.reload", pl.session_id, null) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                } else {
                    const NavParams = struct { url: []const u8 };
                    pl.pending_cdp_id = self.cdp.sendAsyncTyped(NavParams, "Page.navigate", pl.session_id, .{
                        .url = pl.app_url,
                    }) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                }
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
            },
            .navigate => {
                if (has_err) {
                    self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "NavigateFailed");
                    return;
                }
                self.finishPendingLaunch(pl);
            },
        }
    }

    fn computeWindowIdentity(self: *Daemon, pl: *const PendingLaunch) ?[]u8 {
        if (!pl.used_pwa or !pl.standalone_display_mode) return null;
        const pwa = @import("../protocol/pwa.zig");
        const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch return null;
        defer self.allocator.free(manifest_id);
        const app_id = pwa.appIdFromManifestId(manifest_id);
        if (!pwa.isAppInstalled(self.io, self.profile_dir, &app_id)) return null;
        return pwa.formatWindowIdentity(self.allocator, &app_id) catch null;
    }

    fn finishPendingLaunch(self: *Daemon, pl: *PendingLaunch) void {
        var grants_transferred = false;
        defer {
            if (!grants_transferred) self.revokePendingScope(pl);
            pl.deinit();
        }
        const tid = pl.target_id orelse {
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "MissingTargetId");
            return;
        };
        const sid = pl.session_id orelse {
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "MissingSessionId");
            return;
        };
        const app = self.apps_by_slug.get(pl.app_slug) orelse {
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "AppUnloaded");
            return;
        };

        const owned_tid = self.allocator.dupe(u8, tid) catch {
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const owned_sid = self.allocator.dupe(u8, sid) catch {
            self.allocator.free(owned_tid);
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const owned_ik: ?[]u8 = if (pl.instance_key) |k|
            (self.allocator.dupe(u8, k) catch null)
        else
            null;
        const owned_win_id: ?[]u8 = self.computeWindowIdentity(pl);
        var win_id_transferred = false;
        defer if (!win_id_transferred) {
            if (owned_win_id) |w| self.allocator.free(w);
        };
        const map_tid = self.allocator.dupe(u8, tid) catch {
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const map_slug = self.allocator.dupe(u8, app.slug) catch {
            self.allocator.free(map_tid);
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };

        app.targets.append(self.allocator, .{
            .target_id = owned_tid,
            .session_id = owned_sid,
            .instance_key = owned_ik,
            .window_identity = owned_win_id,
            .grant_scope = pl.grant_scope,
        }) catch {
            self.allocator.free(map_tid);
            self.allocator.free(map_slug);
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        win_id_transferred = true;
        grants_transferred = true;
        self.target_to_slug.put(map_tid, map_slug) catch {};
        self.idle_timer.onWindowOpened();

        log_mod.logger.info("[daemon:{s}] Opened window targetId={s} pwa={} origin={s} windowIdentity={s}", .{
            app.slug, tid, pl.used_pwa, app.origin, owned_win_id orelse "(none)",
        });

        if (platform.handle.isValid(pl.client_fd)) {
            self.writeJson(pl.client_fd, protocol.LaunchResponse{
                .appId = pl.app_id,
                .origin = pl.origin,
                .url = pl.app_url,
                .targetId = tid,
                .reused = false,
                .windowIdentity = owned_win_id,
            });
        }
    }

    fn detachApp(self: *Daemon, app: *DaemonApp) void {
        app.unloading = true;
        _ = self.apps_by_slug.remove(app.slug);
        _ = self.apps_by_config.remove(app.config_key);
        self.pending_unloads.append(self.allocator, app) catch {};
    }

    fn reapPendingUnloads(self: *Daemon) void {
        if (self.pending_unloads.items.len == 0) return;
        const batch = self.pending_unloads.toOwnedSlice(self.allocator) catch return;
        defer self.allocator.free(batch);

        for (batch) |app| {
            log_mod.logger.info("[daemon:{s}] Unloading native module (unloadOnClose)", .{app.slug});
            self.closeConnsForBridge(app.bridge);
            self.http.forgetGrants(app.files);
            app.deinit();
        }
    }

    fn handleControlClient(self: *Daemon, fd: platform.Handle) void {
        var owns_fd = true;
        defer if (owns_fd) {
            platform.handle.close(fd);
        };

        if (!socket_util.verifyPeer(fd)) {
            log_mod.logger.warn("[daemon] Rejected control connection from unauthorized peer UID", .{});
            self.writeError(fd, "unauthorized", "peer uid mismatch");
            return;
        }

        const line_opt = protocol.readLineFd(self.allocator, fd, protocol.MAX_MESSAGE_BYTES) catch |err| {
            self.writeError(fd, "read_error", @errorName(err));
            return;
        };
        const line = line_opt orelse return;
        defer self.allocator.free(line);

        var parsed = protocol.parseRequest(self.allocator, line) catch |err| {
            self.writeError(fd, "bad_request", @errorName(err));
            return;
        };
        defer parsed.deinit();

        switch (parsed.command) {
            .ping => self.handlePing(fd),
            .list => self.handleList(fd),
            .shutdown => {
                self.writeJson(fd, protocol.OkResponse{});
                self.stop_requested = true;
            },
            .launch => {
                owns_fd = !self.handleLaunch(fd, parsed.value());
            },
            .window => {
                owns_fd = !self.handleWindow(fd, parsed.value());
            },
            .close => self.handleClose(fd, parsed.value()),
        }
    }

    fn handleWindow(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) bool {
        const url = req.url orelse {
            self.writeError(fd, "bad_request", "MissingUrl");
            return false;
        };
        window_url.validateWindowUrl(url, self.http_port) catch |err| {
            const msg: []const u8 = switch (err) {
                error.ForbiddenDaemonPort => "Window URL must not target the daemon's own port",
                error.UnsupportedScheme => "Window URL must use the http scheme",
                error.ForbiddenHost => "Window URL host must be localhost, 127.0.0.1, or *.localhost",
                else => @errorName(err),
            };
            self.writeError(fd, "invalid_url", msg);
            return false;
        };

        self.ensureBrowserAlive() catch |err| {
            self.writeError(fd, "browser_start_failed", @errorName(err));
            return false;
        };

        platform.handle.setNonBlocking(fd);

        const url_owned = self.allocator.dupe(u8, url) catch {
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        const pw = self.allocator.create(PendingWindow) catch {
            self.allocator.free(url_owned);
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        pw.* = .{
            .allocator = self.allocator,
            .client_fd = fd,
            .url = url_owned,
            .existing_targets = std.StringHashMap(void).init(self.allocator),
            .stage = .get_targets,
            .deadline_ms = time_mod.milliTimestamp() + 15_000,
        };

        const cdp_id = self.cdp.sendAsync("Target.getTargets", null, null) catch |err| {
            pw.client_fd = platform.invalid_handle;
            pw.deinit();
            self.writeError(fd, "window_open_failed", @errorName(err));
            return false;
        };
        pw.pending_cdp_id = cdp_id;
        self.pending_windows.append(self.allocator, pw) catch {
            pw.client_fd = platform.invalid_handle;
            pw.deinit();
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        return true;
    }

    fn writeJson(self: *Daemon, fd: platform.Handle, payload: anytype) void {
        const out = protocol.encodeLine(self.allocator, payload) catch return;
        defer self.allocator.free(out);
        protocol.writeAllFd(fd, out) catch {};
    }

    fn writeError(self: *Daemon, fd: platform.Handle, code: []const u8, msg: []const u8) void {
        self.writeJson(fd, protocol.ErrorResponse{
            .code = code,
            .@"error" = msg,
        });
    }

    fn handlePing(self: *Daemon, fd: platform.Handle) void {
        const now = time_mod.milliTimestamp();
        self.writeJson(fd, protocol.PingResponse{
            .pid = @intCast(platform.process.currentPid()),
            .port = self.http_port,
            .browserAlive = self.cdp.isAlive(),
            .apps = self.apps_by_slug.count(),
            .windows = self.idle_timer.active_windows,
            .idleExitMs = self.options.idle_timeout_ms,
            .uptimeMs = @max(0, now - self.started_at_ms),
            .browserWrapper = if (self.browser_wrapper_argv) |w| w else null,
            .browserArgs = if (self.browser_args_argv) |a| a else null,
        });
    }

    fn handleClose(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) void {
        const tid = req.targetId orelse {
            self.writeError(fd, "bad_request", "MissingTargetId");
            return;
        };
        if (!self.target_to_slug.contains(tid) and self.findExternalWindowIndex(tid) == null) {
            self.writeError(fd, "not_found", "Unknown targetId");
            return;
        }
        const cdp = @import("../protocol/cdp.zig");
        _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
            .targetId = tid,
        }) catch |err| {
            self.writeError(fd, "close_failed", @errorName(err));
            return;
        };
        self.writeJson(fd, protocol.OkResponse{});
    }

    fn handleList(self: *Daemon, fd: platform.Handle) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var summaries: std.ArrayList(protocol.AppSummary) = .empty;
        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            const app = app_ptr.*;
            var tids = a.alloc([]const u8, app.targets.items.len) catch continue;
            for (app.targets.items, 0..) |t, i| {
                tids[i] = a.dupe(u8, t.target_id) catch "";
            }
            summaries.append(a, .{
                .appId = a.dupe(u8, app.app_id) catch "",
                .origin = a.dupe(u8, app.origin) catch "",
                .windows = app.targets.items.len,
                .nativeLoaded = app.native_cap != null,
                .singleInstance = app.config.singleInstance,
                .unloadOnClose = app.config.unloadOnClose,
                .targets = tids,
            }) catch continue;
        }
        self.writeJson(fd, protocol.ListResponse{
            .apps = summaries.items,
            .browserWrapper = if (self.browser_wrapper_argv) |w| w else null,
            .browserArgs = if (self.browser_args_argv) |ba| ba else null,
        });
    }

    fn ensureBrowserAlive(self: *Daemon) !void {
        if (self.cdp.isAlive()) return;
        log_mod.logger.info("[daemon] Starting (or restarting) shared Chromium instance", .{});
        try self.cdp.start(
            self.environ_map,
            self.profile_dir,
            self.options.browser_path,
            if (self.browser_wrapper_argv) |w| w else null,
            if (self.browser_args_argv) |a| a else null,
        );
    }

    fn resolveConfigPathFromRequest(self: *Daemon, req: *const protocol.Request, a: std.mem.Allocator) ![]const u8 {
        if (req.configPath) |cp| {
            if (cp.len > 0) {
                if (std.fs.path.isAbsolute(cp)) return try a.dupe(u8, cp);
                if (req.cwd) |cwd| return try std.fs.path.resolve(a, &.{ cwd, cp });
                return try std.fs.path.resolve(a, &.{cp});
            }
        }
        const dir = req.appDir orelse return error.MissingLaunchTarget;
        const abs_dir = if (std.fs.path.isAbsolute(dir))
            try a.dupe(u8, dir)
        else if (req.cwd) |cwd|
            try std.fs.path.resolve(a, &.{ cwd, dir })
        else
            try std.fs.path.resolve(a, &.{dir});

        const candidates = [_][]const u8{ "aerogel.cfg.json", "config.json" };
        for (candidates) |cand| {
            const p = try std.fs.path.join(a, &.{ abs_dir, cand });
            if (std.Io.Dir.cwd().access(self.io, p, .{})) |_| return p else |_| {}
        }
        return error.ConfigNotFound;
    }

    fn getOrLoadApp(
        self: *Daemon,
        abs_config_path: []const u8,
        variant: ?[]const u8,
        app_dir_override: ?[]const u8,
    ) !*DaemonApp {
        var key_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
        const config_key = if (variant) |v|
            (if (v.len > 0) try std.fmt.bufPrint(&key_buf, "{s}#{s}", .{ abs_config_path, v }) else abs_config_path)
        else
            abs_config_path;

        if (self.apps_by_config.get(config_key)) |existing| {
            if (!existing.unloading) return existing;
        }

        var cfg = try Config.fromFile(self.allocator, self.io, abs_config_path, variant);
        errdefer cfg.deinit();

        const base_dir = if (app_dir_override) |d|
            (if (d.len > 0) d else (std.fs.path.dirname(abs_config_path) orelse "."))
        else
            (std.fs.path.dirname(abs_config_path) orelse ".");
        const abs_wd = try std.fs.path.resolve(self.allocator, &.{base_dir});
        errdefer self.allocator.free(abs_wd);

        const raw_app_id = cfg.appId orelse std.fs.path.basename(abs_wd);
        var slug = try origin_mod.sanitizeAppSlug(self.allocator, raw_app_id);
        errdefer self.allocator.free(slug);

        if (self.apps_by_slug.contains(slug)) {
            const salted_input = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ raw_app_id, config_key });
            defer self.allocator.free(salted_input);
            self.allocator.free(slug);
            slug = try origin_mod.sanitizeAppSlug(self.allocator, salted_input);
        }

        const app_id_owned = try self.allocator.dupe(u8, raw_app_id);
        errdefer self.allocator.free(app_id_owned);
        const config_key_owned = try self.allocator.dupe(u8, config_key);
        errdefer self.allocator.free(config_key_owned);
        const app_origin = try origin_mod.formatOrigin(self.allocator, slug, self.http_port);
        errdefer self.allocator.free(app_origin);
        const ws_url = try std.fmt.allocPrint(self.allocator, "ws://{s}.localhost:{d}{s}", .{ slug, self.http_port, bridge_mod.WsPath });
        errdefer self.allocator.free(ws_url);

        var native_cap: ?NativeCapability = null;
        errdefer if (native_cap) |*nc| nc.deinit();

        if (cfg.loadLibrary) |libs| {
            if (libs.len > 0) {
                const lib_path = if (std.fs.path.isAbsolute(libs[0]))
                    try self.allocator.dupe(u8, libs[0])
                else
                    try std.fs.path.resolve(self.allocator, &.{ abs_wd, libs[0] });
                defer self.allocator.free(lib_path);

                log_mod.logger.info("[daemon:{s}] Lazy-loading native library: {s}", .{ slug, lib_path });
                if (NativeCapability.load(self.allocator, self.io, lib_path)) |cap| {
                    native_cap = cap;
                } else |err| {
                    log_mod.logger.err("[daemon:{s}] Failed to load native library {s}: {any}", .{ slug, lib_path, err });
                }
            }
        }

        const cfg_app_dir = cfg.appDirectory orelse ".";
        const resolved_app_dir = if (std.fs.path.isAbsolute(cfg_app_dir))
            try self.allocator.dupe(u8, cfg_app_dir)
        else
            try std.fs.path.resolve(self.allocator, &.{ abs_wd, cfg_app_dir });
        defer self.allocator.free(resolved_app_dir);

        const app_files = try FileGrants.init(self.allocator, self.io);
        errdefer app_files.deinit();

        const app = try self.allocator.create(DaemonApp);
        errdefer self.allocator.destroy(app);

        var builtin_fs: ?*BuiltinFs = null;
        if (cfg.builtinFs) |bc| {
            builtin_fs = BuiltinFs.init(self.allocator, abs_wd, bc, app_files, self.environ_map.get("HOME")) catch |err| blk: {
                log_mod.logger.err("[daemon:{s}] builtinFs disabled: {any}", .{ slug, err });
                break :blk null;
            };
        }

        app.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .slug = slug,
            .config_key = config_key_owned,
            .app_id = app_id_owned,
            .origin = app_origin,
            .ws_url = ws_url,
            .working_dir = abs_wd,
            .config = cfg,
            .native_cap = native_cap,
            .builtin_fs = builtin_fs,
            .files = app_files,
            .bridge = undefined,
            .sub_server = undefined,
        };
        cfg = .{};
        native_cap = null;

        const br = try BridgeServer.init(
            self.allocator,
            self.io,
            if (app.native_cap) |*nc| nc else null,
            app.origin,
            app.config.permissions,
        );
        errdefer br.deinit();
        // Native `grant_file`/`revoke_file` callbacks and `/_aerogel/file/*`
        // on this app's origin both route through this app's own registry.
        br.files = app_files;
        if (app.builtin_fs) |b| {
            br.attachBuiltinFs(b) catch |err| {
                log_mod.logger.err("[daemon:{s}] builtinFs disabled: {any}", .{ slug, err });
                b.deinit();
                app.builtin_fs = null;
            };
        }
        br.secret = socket_util.secureRandomHex16();
        br.managed_lifecycle = true;
        br.setEventLoopNotifier(self, onWorkerNotify);
        br.installHostApi();
        app.bridge = br;

        const sub = try HTTPServer.initUnbound(
            self.allocator,
            self.io,
            self.http_port,
            app.origin,
            .{ .disk = resolved_app_dir },
            app.working_dir,
            app.config.allowedPaths,
        );
        errdefer sub.deinit();
        try bridge_mount.mountWithOptions(self.allocator, sub, br, .{
            .exact_origin = true,
            .ws_upgrade_ctx = self,
            .ws_upgrade_cb = onWsUpgrade,
        });
        try sub.addDefaultMiddleware();
        app.sub_server = sub;

        try app.startWorker();

        try self.apps_by_slug.put(app.slug, app);
        try self.apps_by_config.put(app.config_key, app);

        log_mod.logger.info("[daemon:{s}] App loaded (origin={s}, native={}, workerStack={d}KB)", .{
            app.slug, app.origin, app.native_cap != null, WORKER_STACK_SIZE / 1024,
        });
        return app;
    }

    /// Returns `true` if ownership of `fd` was transferred to an async `PendingLaunch`.
    fn handleLaunch(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const abs_cfg = self.resolveConfigPathFromRequest(req, a) catch |err| {
            self.writeError(fd, "config_error", @errorName(err));
            return false;
        };

        const app = self.getOrLoadApp(abs_cfg, req.variant, req.appDir) catch |err| {
            self.writeError(fd, "app_load_failed", @errorName(err));
            return false;
        };

        self.ensureBrowserAlive() catch |err| {
            self.writeError(fd, "browser_start_failed", @errorName(err));
            return false;
        };

        const launch_id = self.next_launch_id;
        self.next_launch_id += 1;

        const argv_slice: []const []const u8 = req.argv orelse &.{};

        var reuse_tid: ?[]const u8 = null;
        var reuse_idx: ?usize = null;
        if (app.config.singleInstance or (req.instanceKey != null and req.instanceKey.?.len > 0)) {
            for (app.targets.items, 0..) |t, i| {
                if (req.instanceKey) |ik| {
                    if (ik.len > 0) {
                        if (t.instance_key) |tk| {
                            if (std.mem.eql(u8, tk, ik)) {
                                reuse_tid = t.target_id;
                                reuse_idx = i;
                                break;
                            }
                        }
                        continue;
                    }
                }
                if (app.config.singleInstance) {
                    reuse_tid = t.target_id;
                    reuse_idx = i;
                    break;
                }
            }
        }

        // Build the explicit grant list for this launch. Bare `argv` entries are
        // only considered when the app config explicitly opts in.
        var launch_file_entries: std.ArrayList(protocol.LaunchFile) = .empty;
        if (req.files) |files| {
            launch_file_entries.appendSlice(a, files) catch {
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            };
        }
        appendConfiguredLaunchFiles(
            a,
            &launch_file_entries,
            argv_slice,
            req.cwd,
            app.config.launch.grantArgFiles,
        ) catch |err| {
            log_mod.logger.warn("[daemon:{s}] Failed to enumerate config launch files: {any}", .{ app.slug, err });
        };

        // Launcher-granted file arguments live in a scope owned by the target
        // window (revoked when it closes or is reused for another launch).
        const has_launch_files = launch_file_entries.items.len > 0;
        const grant_scope: u64 = if (has_launch_files) self.next_grant_scope else 0;
        if (has_launch_files) self.next_grant_scope += 1;
        if (reuse_idx) |idx| {
            const target = &app.targets.items[idx];
            if (target.grant_scope != 0) _ = app.files.revokeScope(target.grant_scope);
            target.grant_scope = grant_scope;
        }
        // For a new window, ownership of the scope transfers to the PendingLaunch
        // and then to the TargetEntry. Any earlier exit revokes it here.
        var scope_owned = false;
        defer if (!scope_owned and grant_scope != 0 and reuse_idx == null) {
            _ = app.files.revokeScope(grant_scope);
        };

        const granted_files = launch_args.grantFiles(a, app.slug, app.files, launch_file_entries.items, grant_scope);

        const launch_payload = launch_args.LaunchPayload{
            .launchId = launch_id,
            .argv = argv_slice,
            .cwd = req.cwd,
            .env = req.env,
            .reused = reuse_tid != null,
            .instanceKey = req.instanceKey,
            .files = if (granted_files.len > 0) granted_files else null,
        };
        const launch_json = std.fmt.allocPrint(a, "{f}", .{
            std.json.fmt(launch_payload, .{ .emit_null_optional_fields = false }),
        }) catch |err| {
            self.writeError(fd, "encode_error", @errorName(err));
            return false;
        };

        const app_url = std.fmt.allocPrint(a, "{s}/", .{app.origin}) catch |err| {
            self.writeError(fd, "alloc_error", @errorName(err));
            return false;
        };

        if (reuse_tid) |tid| {
            scope_owned = true;
            const tid_copy = a.dupe(u8, tid) catch {
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            };
            const FocusParams = struct { targetId: []const u8 };
            _ = self.cdp.sendAsyncTyped(FocusParams, "Target.activateTarget", null, .{ .targetId = tid_copy }) catch |err| {
                log_mod.logger.warn("[daemon:{s}] focusTarget failed: {any}", .{ app.slug, err });
            };
            app.bridge.enqueueMessage("launch", launch_json);
            self.flushBridgeQueues();
            self.writeJson(fd, protocol.LaunchResponse{
                .appId = app.app_id,
                .origin = app.origin,
                .url = app_url,
                .targetId = tid_copy,
                .reused = true,
                .windowIdentity = if (reuse_idx) |idx| app.targets.items[idx].window_identity else null,
            });
            return false;
        }

        const shim_source = js_api.buildJSApiSourceWithLaunch(
            self.allocator,
            app.ws_url,
            app.origin,
            &app.bridge.secret,
            launch_json,
        ) catch |err| {
            self.writeError(fd, "shim_error", @errorName(err));
            return false;
        };

        const pl = self.allocator.create(PendingLaunch) catch {
            self.allocator.free(shim_source);
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        pl.* = .{
            .allocator = self.allocator,
            .client_fd = fd,
            .app_slug = self.allocator.dupe(u8, app.slug) catch {
                self.allocator.free(shim_source);
                self.allocator.destroy(pl);
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            },
            .app_id = self.allocator.dupe(u8, app.app_id) catch {
                self.allocator.free(pl.app_slug);
                self.allocator.free(shim_source);
                self.allocator.destroy(pl);
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            },
            .origin = self.allocator.dupe(u8, app.origin) catch {
                self.allocator.free(pl.app_id);
                self.allocator.free(pl.app_slug);
                self.allocator.free(shim_source);
                self.allocator.destroy(pl);
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            },
            .app_url = self.allocator.dupe(u8, app_url) catch {
                self.allocator.free(pl.origin);
                self.allocator.free(pl.app_id);
                self.allocator.free(pl.app_slug);
                self.allocator.free(shim_source);
                self.allocator.destroy(pl);
                self.writeError(fd, "oom", "OutOfMemory");
                return false;
            },
            .shim_source = shim_source,
            .instance_key = if (req.instanceKey) |ik|
                (if (ik.len > 0) (self.allocator.dupe(u8, ik) catch null) else null)
            else
                null,
            .grant_scope = grant_scope,
            .stage = if (app.config.pwa) .pwa_launch_try else .create_target,
            .deadline_ms = time_mod.milliTimestamp() + 15_000,
        };

        const CreateParams = struct { url: []const u8, newWindow: bool = true };
        const send_res = blk: {
            if (app.config.pwa) {
                const pwa = @import("../protocol/pwa.zig");
                if (pwa.resolveManifestId(a, app.origin, "/")) |manifest_id| {
                    break :blk self.cdp.sendAsyncTyped(pwa.LaunchParams, "PWA.launch", null, .{
                        .manifestId = manifest_id,
                        .url = app_url,
                    });
                } else |_| {
                    pl.stage = .create_target;
                }
            }
            break :blk self.cdp.sendAsyncTyped(CreateParams, "Target.createTarget", null, .{
                .url = "about:blank",
                .newWindow = true,
            });
        };

        const cdp_id = send_res catch |err| {
            pl.client_fd = platform.invalid_handle;
            pl.deinit();
            self.writeError(fd, "window_open_failed", @errorName(err));
            return false;
        };
        pl.pending_cdp_id = cdp_id;
        self.pending_launches.append(self.allocator, pl) catch {
            pl.client_fd = platform.invalid_handle;
            pl.deinit();
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        scope_owned = true;
        return true;
    }

    pub fn deinit(self: *Daemon) void {
        const allocator = self.allocator;
        if (platform.handle.isValid(self.control_fd)) {
            platform.handle.close(self.control_fd);
            self.control_fd = platform.invalid_handle;
        }
        socket_util.unlinkQuiet(allocator, self.paths.socket);

        self.failAllPendingLaunches("daemon_shutdown", "Daemon shutting down");
        self.pending_launches.deinit(allocator);
        self.failAllPendingWindows("daemon_shutdown", "Daemon shutting down");
        self.pending_windows.deinit(allocator);
        self.closeAllExternalWindows();
        self.external_windows.deinit(allocator);
        self.helper_pids.deinit(allocator);
        self.cdp.deinit();

        for (self.ws_conns.items) |conn| conn.deinit();
        self.ws_conns.deinit(allocator);
        // Before apps go: finishes an in-flight save and frees upload jobs.
        self.http.deinit();

        self.reapPendingUnloads();

        var apps_to_free: std.ArrayList(*DaemonApp) = .empty;
        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            apps_to_free.append(allocator, app_ptr.*) catch {};
        }
        self.apps_by_slug.clearRetainingCapacity();
        self.apps_by_config.clearRetainingCapacity();
        var tit = self.target_to_slug.iterator();
        while (tit.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            allocator.free(kv.value_ptr.*);
        }
        self.target_to_slug.clearRetainingCapacity();

        for (apps_to_free.items) |app| app.deinit();
        apps_to_free.deinit(allocator);
        self.pending_unloads.deinit(allocator);
        self.apps_by_slug.deinit();
        self.apps_by_config.deinit();
        self.target_to_slug.deinit();

        self.http_server.deinit();
        self.wake.deinit();
        if (self.browser_wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);
        if (self.browser_args_argv) |a| wrapper_mod.freeArgv(allocator, a);
        allocator.free(self.profile_dir);
        self.paths.deinit(allocator);
        allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Unit tests: per-app file-grant registries, window scoping, launch-arg grants
// ---------------------------------------------------------------------------

fn makeTestDaemonApp(
    alloc: std.mem.Allocator,
    io: std.Io,
    slug: []const u8,
    port: u16,
    dir: []const u8,
) !*DaemonApp {
    const app = try alloc.create(DaemonApp);
    errdefer alloc.destroy(app);
    const slug_owned = try alloc.dupe(u8, slug);
    errdefer alloc.free(slug_owned);
    const config_key = try alloc.dupe(u8, slug);
    errdefer alloc.free(config_key);
    const app_id = try alloc.dupe(u8, slug);
    errdefer alloc.free(app_id);
    const origin = try origin_mod.formatOrigin(alloc, slug, port);
    errdefer alloc.free(origin);
    const ws_url = try std.fmt.allocPrint(alloc, "ws://{s}.localhost:{d}{s}", .{ slug, port, bridge_mod.WsPath });
    errdefer alloc.free(ws_url);
    const working_dir = try alloc.dupe(u8, dir);
    errdefer alloc.free(working_dir);

    const fg = try FileGrants.init(alloc, io);
    errdefer fg.deinit();

    app.* = .{
        .allocator = alloc,
        .io = io,
        .slug = slug_owned,
        .config_key = config_key,
        .app_id = app_id,
        .origin = origin,
        .ws_url = ws_url,
        .working_dir = working_dir,
        .config = .{},
        .files = fg,
        .bridge = undefined,
        .sub_server = undefined,
    };

    const br = try BridgeServer.init(alloc, io, null, origin, null);
    errdefer br.deinit();
    br.files = fg;
    br.secret = socket_util.secureRandomHex16();
    app.bridge = br;

    const sub = try HTTPServer.initUnbound(alloc, io, port, origin, .{ .disk = dir }, dir, null);
    errdefer sub.deinit();
    try bridge_mount.mountWithOptions(alloc, sub, br, .{ .exact_origin = true });
    try sub.addDefaultMiddleware();
    app.sub_server = sub;
    return app;
}

const TestRouterCtx = struct {
    port: u16,
    apps: std.StringHashMap(*DaemonApp),
};

fn testRouterHandler(
    ctx: ?*anyopaque,
    req: *server_mod.Request,
    res: *server_mod.Response,
    next: *const server_mod.Next,
) anyerror!void {
    _ = next;
    const self: *TestRouterCtx = @ptrCast(@alignCast(ctx.?));
    return dispatchByHost(self.port, &self.apps, req, res);
}

const TestRouterRun = struct {
    fn run(s: *HTTPServer) void {
        s.run() catch {};
    }
};

fn testHttpExchange(alloc: std.mem.Allocator, io: std.Io, port: u16, raw_req: []const u8) ![]u8 {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(raw_req);
    try writer.interface.flush();

    var rbuf: [8192]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        try out.appendSlice(alloc, tmp[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

fn testHttpRequest(
    alloc: std.mem.Allocator,
    io: std.Io,
    port: u16,
    comptime fmt: []const u8,
    args: anytype,
) ![]u8 {
    const req = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(req);
    return testHttpExchange(alloc, io, port, req);
}

fn testResponseBody(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

const RouterHarness = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    router: *HTTPServer,
    port: u16,
    ctx: *TestRouterCtx,
    future: std.Io.Future(void),

    fn start(alloc: std.mem.Allocator, io: std.Io) !*RouterHarness {
        const self = try alloc.create(RouterHarness);
        errdefer alloc.destroy(self);

        const router = try HTTPServer.init(alloc, io, 0, "http://127.0.0.1:0", .{ .disk = "." }, null, null);
        errdefer router.deinit();
        const port = router.port;

        const ctx = try alloc.create(TestRouterCtx);
        errdefer alloc.destroy(ctx);
        ctx.* = .{
            .port = port,
            .apps = std.StringHashMap(*DaemonApp).init(alloc),
        };
        errdefer ctx.apps.deinit();

        try router.add(.{
            .name = "daemon_router_test",
            .ctx = ctx,
            .handler = testRouterHandler,
        });
        try router.addDefaultMiddleware();

        const future = try io.concurrent(TestRouterRun.run, .{router});
        self.* = .{
            .alloc = alloc,
            .io = io,
            .router = router,
            .port = port,
            .ctx = ctx,
            .future = future,
        };
        return self;
    }

    fn addApp(self: *RouterHarness, app: *DaemonApp) !void {
        try self.ctx.apps.put(app.slug, app);
    }

    fn deinit(self: *RouterHarness) void {
        self.router.stop();
        _ = self.future.await(self.io);
        self.router.deinit();
        self.ctx.apps.deinit();
        self.alloc.destroy(self.ctx);
        self.alloc.destroy(self);
    }
};

test "daemon: file grants are isolated across app origins" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "HELLO_DAEMON_FILE" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.txt" });
    defer alloc.free(file_abs);

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();

    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    const app_b = try makeTestDaemonApp(alloc, io, "app-b", h.port, dir_abs);
    defer app_b.deinit();
    try h.addApp(app_a);
    try h.addApp(app_b);

    const tok_a = try app_a.files.grant(file_abs, .{ .read = true, .write = true });
    const tok_b = try app_b.files.grant(file_abs, .{ .read = true });

    // App A's own origin resolves its token.
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\nOrigin: http://app-a.localhost:{d}\r\n\r\n", .{ tok_a, h.port, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("HELLO_DAEMON_FILE", testResponseBody(r));
    }

    // App B's origin presenting App A's valid token -> 404.
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-b.localhost:{d}\r\nOrigin: http://app-b.localhost:{d}\r\n\r\n", .{ tok_a, h.port, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }

    // Same for HEAD and PUT: never cross origins.
    {
        const r = try testHttpRequest(alloc, io, h.port, "HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: app-b.localhost:{d}\r\n\r\n", .{ tok_a, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        const r = try testHttpRequest(alloc, io, h.port, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: app-b.localhost:{d}\r\nX-Aerogel-Force: 1\r\nContent-Length: 0\r\n\r\n", .{ tok_a, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }

    // App A's token also splits by method/rights and ranges as expected.
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\nRange: bytes=0-4\r\n\r\n", .{ tok_a, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 206 "));
        try std.testing.expectEqualStrings("HELLO", testResponseBody(r));
    }
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ tok_b, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
}

test "daemon: window close and app unload revoke file grants" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "w.txt", .data = "WINDOW_SCOPED" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "w.txt" });
    defer alloc.free(file_abs);

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();

    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    try h.addApp(app_a);

    const app_tok = try app_a.files.grant(file_abs, .{ .read = true });
    const win_info = try app_a.files.grantWithInfoScoped(file_abs, .{ .read = true }, 42);
    defer alloc.free(win_info.path);

    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ win_info.token, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
    }

    // Window close (Target.targetDestroyed / detached -> removeTarget) revokes
    // that window's scope only.
    var entry: TargetEntry = .{
        .target_id = undefined,
        .session_id = undefined,
        .grant_scope = 42,
    };
    revokeWindowGrants(app_a, &entry);
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ win_info.token, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ app_tok, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
    }

    // App unload (DaemonApp.deinit -> files.deinit -> revokeAll) drops
    // everything, including app-wide/native grants.
    app_a.files.revokeAll();
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ app_tok, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    try std.testing.expectEqual(@as(usize, 0), app_a.files.count());
}

test "daemon: launch-argument files are granted and exposed in launchArgs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4 launch arg" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(file_abs);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();
    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    try h.addApp(app_a);

    // Non-absolute and non-regular entries are refused by the daemon.
    const requested = [_]protocol.LaunchFile{
        .{ .path = file_abs, .read = true, .write = true },
        .{ .path = "doc.pdf", .read = true }, // relative -> skipped
        .{ .path = dir_abs, .read = true }, // directory -> skipped
    };
    const grants = launch_args.grantFiles(a, app_a.slug, app_a.files, &requested, 9);
    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings(file_abs, grants[0].path);
    try std.testing.expectEqual(@as(u64, "%PDF-1.4 launch arg".len), grants[0].size);
    try std.testing.expect(grants[0].mtimeMs > 0);
    try std.testing.expect(grants[0].read and grants[0].write);

    // Serialized launchArgs.files carries the token/etag metadata.
    const payload = launch_args.LaunchPayload{
        .launchId = 1,
        .argv = &.{file_abs},
        .cwd = dir_abs,
        .files = grants,
    };
    const json = try std.fmt.allocPrint(a, "{f}", .{
        std.json.fmt(payload, .{ .emit_null_optional_fields = false }),
    });
    const Parsed = struct {
        files: ?[]const struct {
            path: []const u8,
            token: []const u8,
            etag: []const u8,
            size: u64,
            mtimeMs: i64,
            mode: u32,
            read: bool,
            write: bool,
        } = null,
    };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const jf = parsed.value.files.?;
    try std.testing.expectEqual(@as(usize, 1), jf.len);
    try std.testing.expectEqualStrings(file_abs, jf[0].path);
    try std.testing.expectEqualStrings(grants[0].token, jf[0].token);
    try std.testing.expectEqualStrings(grants[0].etag, jf[0].etag);
    try std.testing.expectEqual(@as(u64, "%PDF-1.4 launch arg".len), jf[0].size);

    // The token from launchArgs resolves on the app's origin.
    {
        const r = try testHttpRequest(alloc, io, h.port, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: app-a.localhost:{d}\r\n\r\n", .{ jf[0].token, h.port });
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("%PDF-1.4 launch arg", testResponseBody(r));
    }
}

test "daemon: config launch.grantArgFiles defaults to none and caps positional access" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ro.txt", .data = "read only" });
    try tmp.dir.setFilePermissions(io, "ro.txt", .fromMode(0o444), .{});
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(file_abs);
    const ro_abs = try std.fs.path.join(alloc, &.{ dir_abs, "ro.txt" });
    defer alloc.free(ro_abs);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const argv = [_][]const u8{ "doc.pdf", "--page=2", "missing.pdf", "ro.txt" };

    // Default: positional argv files are not granted.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .none);
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }

    // Opt-in read: canonical paths, flags/missing skipped, never write.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .read);
        try std.testing.expectEqual(@as(usize, 2), entries.items.len);
        try std.testing.expectEqualStrings(file_abs, entries.items[0].path);
        try std.testing.expect(entries.items[0].read and !entries.items[0].write);
        try std.testing.expectEqualStrings(ro_abs, entries.items[1].path);
        try std.testing.expect(entries.items[1].read and !entries.items[1].write);
    }

    // Opt-in read_write: writable file gets write; read-only file is downgraded.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .read_write);
        try std.testing.expectEqual(@as(usize, 2), entries.items.len);
        try std.testing.expect(entries.items[0].read and entries.items[0].write);
        try std.testing.expect(entries.items[1].read and !entries.items[1].write);
    }

    // Duplicates against explicit launch requests are not re-granted/escalated.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try entries.append(a, .{ .path = file_abs, .read = true, .write = false });
        try appendConfiguredLaunchFiles(a, &entries, &.{file_abs}, dir_abs, .read_write);
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expect(entries.items[0].read and !entries.items[0].write);
    }
}

test "daemon: external window lifecycle updates idle timer and sends closed event" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const sock_path = "/tmp/aerogel-test-ext-win.sock";
    platform.ipc.removeEndpoint(alloc, sock_path);
    defer platform.ipc.removeEndpoint(alloc, sock_path);

    const listener = try platform.ipc.listen(alloc, sock_path);
    defer platform.handle.close(listener);
    const client_fd = try platform.ipc.connect(sock_path);
    defer platform.handle.close(client_fd);
    const server_fd = platform.ipc.accept(listener) orelse return error.AcceptFailed;

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    var d = Daemon{
        .allocator = alloc,
        .io = io,
        .environ_map = &env,
        .options = .{},
        .paths = .{
            .dir = try alloc.dupe(u8, "/tmp"),
            .socket = try alloc.dupe(u8, sock_path),
            .lock = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win.lock"),
            .log = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win.log"),
        },
        .profile_dir = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win-profile"),
        .http_server = undefined,
        .http_port = 23456,
        .cdp = undefined,
        .http = undefined,
        .apps_by_slug = std.StringHashMap(*DaemonApp).init(alloc),
        .apps_by_config = std.StringHashMap(*DaemonApp).init(alloc),
        .target_to_slug = std.StringHashMap([]u8).init(alloc),
        .idle_timer = idle_mod.IdleTimer.init(5000, 100),
        .started_at_ms = 100,
    };
    defer {
        d.failAllPendingWindows("test", "cleanup");
        d.pending_windows.deinit(alloc);
        d.closeAllExternalWindows();
        d.external_windows.deinit(alloc);
        d.helper_pids.deinit(alloc);
        d.apps_by_slug.deinit();
        d.apps_by_config.deinit();
        d.target_to_slug.deinit();
        alloc.free(d.profile_dir);
        d.paths.deinit(alloc);
    }

    const pw = try alloc.create(PendingWindow);
    pw.* = .{
        .allocator = alloc,
        .client_fd = server_fd,
        .url = try alloc.dupe(u8, "http://localhost:45678/page.html"),
        .existing_targets = std.StringHashMap(void).init(alloc),
        .stage = .waiting_target,
        .deadline_ms = 9999999999,
    };
    try pw.existing_targets.put(try alloc.dupe(u8, "OLD-TARGET"), {});
    try d.pending_windows.append(alloc, pw);

    // Pre-existing target and wrong URL are ignored.
    Daemon.onTargetInfo(&d, "OLD-TARGET", "page", "http://localhost:45678/page.html");
    Daemon.onTargetInfo(&d, "NEW-OTHER", "page", "http://localhost:45678/other.html");
    Daemon.onTargetInfo(&d, "NEW-IFRAME", "iframe", "http://localhost:45678/page.html");
    try std.testing.expectEqual(@as(usize, 1), d.pending_windows.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.idle_timer.active_windows);

    // Matching new page target completes the open and counts for idle exit.
    Daemon.onTargetInfo(&d, "NEW-PAGE-1", "page", "http://localhost:45678/page.html#ready");
    try std.testing.expectEqual(@as(usize, 0), d.pending_windows.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.external_windows.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.idle_timer.active_windows);
    try std.testing.expect(!d.idle_timer.shouldExit(100_000));

    const open_line = (try protocol.readLineFd(alloc, client_fd, 4096)).?;
    defer alloc.free(open_line);
    const open_parsed = try std.json.parseFromSlice(protocol.ClientResponse, alloc, open_line, .{ .ignore_unknown_fields = true });
    defer open_parsed.deinit();
    try std.testing.expect(open_parsed.value.ok);
    try std.testing.expectEqualStrings("NEW-PAGE-1", open_parsed.value.targetId.?);

    // Target destruction sends {"event":"closed"} and decrements idle count.
    d.removeTarget("NEW-PAGE-1");
    try std.testing.expectEqual(@as(usize, 0), d.external_windows.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.idle_timer.active_windows);

    const closed_line = (try protocol.readLineFd(alloc, client_fd, 4096)).?;
    defer alloc.free(closed_line);
    try std.testing.expectEqualStrings("{\"event\":\"closed\"}", closed_line);
    try std.testing.expectEqual(@as(?[]u8, null), try protocol.readLineFd(alloc, client_fd, 4096));
}
