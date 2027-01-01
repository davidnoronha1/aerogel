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
const bridge_mod = @import("../bridge/bridge.zig");
const server_mod = @import("../server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const EventLoop = @import("../server/event_loop.zig").EventLoop;
const wrapper_mod = @import("../browser/wrapper.zig");
const log_mod = @import("../util/log.zig");
const socket_mod = @import("../net/socket.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const message = @import("../protocol/message.zig");
const config_mod = @import("../config.zig");
const origin_mod = @import("origin.zig");
const idle_mod = @import("idle.zig");
const socket_util = @import("socket_util.zig");
const cdp_host_mod = @import("cdp_host.zig");
const CdpHost = cdp_host_mod.CdpHost;
const apps_mod = @import("hosted_app.zig");
const launch_mod = @import("launch.zig");
const windows_mod = @import("windows.zig");
const hub_mod = @import("hub.zig");
const file_search = @import("file_search.zig");
const DaemonApp = apps_mod.DaemonApp;
const revokeWindowGrants = apps_mod.revokeWindowGrants;
const PendingLaunch = launch_mod.PendingLaunch;
const PendingWindow = windows_mod.PendingWindow;
const ExternalWindow = windows_mod.ExternalWindow;

pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 5 * 60 * 1000; // 5 minutes
/// Explicit small stack size for per-app native worker threads (default is 16 MB).
pub const WORKER_STACK_SIZE: usize = 512 * 1024;

pub const Options = struct {
    socket_path: ?[]const u8 = null,
    /// When false, no Unix control socket is opened (single-app mode).
    control_socket: bool = true,
    /// When true, exit as soon as the last open window closes (no idle wait).
    exit_on_last_window: bool = false,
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
    /// Enable the generic `/_hub/<channel>` endpoint and `hub.*` control methods.
    hub: bool = false,
    /// The hub's own fixed port, next to the apps' one.
    hub_port: u16 = hub_mod.default_port,
    /// Comma-separated exact `Origin` allowlist for `/_hub/<channel>`.
    hub_origin: ?[]const u8 = null,
    /// Optional Bearer token required for `/_hub/<channel>` requests without `Origin`.
    hub_token: ?[]const u8 = null,
};

/// Host-header routing shared by the daemon router middleware and its tests:
/// `<slug>.localhost:<port>` selects the app's own unbound BridgeHttpServer, so
/// `/_aerogel/file/<token>` is resolved only against that app's registry.
pub fn dispatchByHost(
    port: u16,
    apps: *std.StringHashMap(*DaemonApp),
    req: *server_mod.Request,
    res: *server_mod.Response,
) anyerror!void {
    const slug = origin_mod.routeHostToSlug(req.header("Host"), port) orelse {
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
    try app.sub_server.dispatch(req, res);
}

var global_stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub const Daemon = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    options: Options,
    paths: ?socket_util.RuntimePaths = null,
    profile_dir: []u8,
    browser_wrapper_argv: ?[][]const u8 = null,
    browser_args_argv: ?[][]const u8 = null,

    http_server: *BridgeHttpServer,
    http_port: u16,
    control_fd: platform.Handle = platform.invalid_handle,

    cdp: CdpHost,
    /// Shared non-blocking HTTP/WebSocket event loop (server/event_loop.zig).
    loop: *EventLoop,

    // All state below is owned exclusively by the single event-loop thread.
    /// Set in single-app mode (`App`): handles `localhost:<port>` / `127.0.0.1:<port>`.
    single_app: ?*DaemonApp = null,
    apps_by_slug: std.StringHashMap(*DaemonApp),
    apps_by_config: std.StringHashMap(*DaemonApp),
    target_to_slug: std.StringHashMap([]u8),
    pending_unloads: std.ArrayList(*DaemonApp) = .empty,
    pending_launches: std.ArrayList(*PendingLaunch) = .empty,
    pending_windows: std.ArrayList(*PendingWindow) = .empty,
    external_windows: std.ArrayList(ExternalWindow) = .empty,
    helper_pids: std.ArrayList(platform.process.Pid) = .empty,
    hub: ?hub_mod.Hub = null,
    hub_listener: ?socket_mod.Listener = null,
    file_search: file_search.FileSearch,

    idle_timer: idle_mod.IdleTimer,
    next_launch_id: u64 = 1,
    next_grant_scope: u64 = 1,
    started_at_ms: i64,
    had_window: bool = false,
    stop_requested: bool = false,

    pub const attachSingleApp = apps_mod.attachSingleApp;
    pub const getOrLoadApp = apps_mod.getOrLoadApp;
    pub const detachApp = apps_mod.detachApp;
    pub const reapPendingUnloads = apps_mod.reapPendingUnloads;
    pub const revokePendingScope = launch_mod.revokePendingScope;
    pub const failPendingLaunch = launch_mod.failPendingLaunch;
    pub const failAllPendingLaunches = launch_mod.failAllPendingLaunches;
    pub const sweepPendingLaunches = launch_mod.sweepPendingLaunches;
    pub const onTargetAttached = launch_mod.onTargetAttached;
    pub const sendPageSetupAndAddScript = launch_mod.sendPageSetupAndAddScript;
    pub const sendCreateTarget = launch_mod.sendCreateTarget;
    pub const sendAttachTarget = launch_mod.sendAttachTarget;
    pub const advancePendingLaunch = launch_mod.advancePendingLaunch;
    pub const computeWindowIdentity = launch_mod.computeWindowIdentity;
    pub const finishPendingLaunch = launch_mod.finishPendingLaunch;
    pub const launchAttachedApp = launch_mod.launchAttachedApp;
    pub const handleLaunch = launch_mod.handleLaunch;
    pub const findExternalWindowIndex = windows_mod.findExternalWindowIndex;
    pub const closeExternalWindowByIndex = windows_mod.closeExternalWindowByIndex;
    pub const closeAllExternalWindows = windows_mod.closeAllExternalWindows;
    pub const failPendingWindow = windows_mod.failPendingWindow;
    pub const failAllPendingWindows = windows_mod.failAllPendingWindows;
    pub const sweepPendingWindows = windows_mod.sweepPendingWindows;
    pub const processPendingWindowPolls = windows_mod.processPendingWindowPolls;
    pub const processExternalWindowPolls = windows_mod.processExternalWindowPolls;
    pub const onTargetInfo = windows_mod.onTargetInfo;
    pub const advancePendingWindow = windows_mod.advancePendingWindow;
    pub const handleWindow = windows_mod.handleWindow;

    pub fn init(process_init: std.process.Init, options: Options) !*Daemon {
        const allocator = process_init.gpa;
        const io = process_init.io;
        time_mod.setIo(io);

        var paths: ?socket_util.RuntimePaths = null;
        errdefer if (paths) |*p| p.deinit(allocator);
        var control_fd: platform.Handle = platform.invalid_handle;
        errdefer if (platform.handle.isValid(control_fd)) {
            platform.handle.close(control_fd);
            if (paths) |*p| platform.ipc.removeEndpoint(allocator, p.socket);
        };

        if (options.control_socket) {
            paths = try socket_util.resolveRuntimePaths(allocator, process_init.environ_map, options.socket_path);
            try platform.fs.ensurePrivateDir(allocator, io, paths.?.dir);
            control_fd = try platform.ipc.listen(allocator, paths.?.socket);
            platform.handle.setNonBlocking(control_fd);
        }

        const profile_dir = blk: {
            if (options.profile_dir) |pd| break :blk try allocator.dupe(u8, pd);
            break :blk try platform.process.userDataDir(allocator, process_init.environ_map, &.{ "aerogel", "daemon-browser" });
        };
        errdefer allocator.free(profile_dir);

        const browser_wrapper_argv = try wrapper_mod.parseFromEnv(allocator, io, process_init.environ_map, options.browser_wrapper, .wrapper);
        errdefer if (browser_wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);

        const browser_args_argv = try wrapper_mod.parseFromEnv(allocator, io, process_init.environ_map, options.browser_args, .args);
        errdefer if (browser_args_argv) |a| wrapper_mod.freeArgv(allocator, a);

        // A stable port keeps each app's origin, and so its stored data,
        // across daemon restarts.
        const preferred_port = if (options.port != 0)
            options.port
        else
            socket_mod.stablePort(profile_dir);
        const http_server = try BridgeHttpServer.init(allocator, io, .{
            .port = preferred_port,
            .origin = "http://localhost:0",
            .assets = .{ .disk = "." },
        });
        errdefer http_server.deinit();
        if (http_server.port != preferred_port) {
            log_mod.logger.warn("[daemon] Port {d} is taken; using {d}. Pages get new origins and will not see stored data until it is free again.", .{ preferred_port, http_server.port });
        }

        const loop = try EventLoop.init(allocator, io, http_server, null);
        errdefer loop.stopAndDestroy();

        const self = try allocator.create(Daemon);
        errdefer allocator.destroy(self);

        const now = time_mod.milliTimestamp();

        var hub_listener: ?socket_mod.Listener = if (options.hub and options.hub_port != http_server.port)
            socket_mod.Listener.bindAndListen(io, options.hub_port) catch |err| blk: {
                log_mod.logger.warn("[hub] Could not listen on port {d}: {t}. Browser extensions will not reach the hub.", .{ options.hub_port, err });
                break :blk null;
            }
        else
            null;
        errdefer if (hub_listener) |*l| l.close(io);
        if (hub_listener) |l| platform.handle.setNonBlocking(l.server.socket.handle);

        const hub_opt: ?hub_mod.Hub = if (options.hub)
            try hub_mod.Hub.init(allocator, .{ .origin = options.hub_origin, .token = options.hub_token })
        else
            null;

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
            .control_fd = control_fd,
            .cdp = undefined,
            .loop = loop,
            .hub = hub_opt,
            .hub_listener = hub_listener,
            .file_search = .{ .allocator = allocator, .io = io },
            .apps_by_slug = std.StringHashMap(*DaemonApp).init(allocator),
            .apps_by_config = std.StringHashMap(*DaemonApp).init(allocator),
            .target_to_slug = std.StringHashMap([]u8).init(allocator),
            .idle_timer = idle_mod.IdleTimer.init(options.idle_timeout_ms, now),
            .started_at_ms = now,
        };

        if (self.hub != null) {
            self.loop.released_extra_ctx = self;
            self.loop.released_extra_fn = onExtraSocketReleased;
        }

        self.cdp = CdpHost.init(allocator, io, .{
            .ctx = self,
            .on_target_destroyed = onTargetDestroyed,
            .on_target_detached = onTargetDetached,
            .on_browser_disconnected = onBrowserDisconnected,
            .on_response = onCdpResponse,
            .on_target_attached = onTargetAttached,
            .on_target_info = onTargetInfo,
        });

        try http_server.use(self, daemonRouterMiddleware);

        const server_origin = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.http_port});
        defer allocator.free(server_origin);
        try http_server.setOrigin(server_origin);

        return self;
    }

    pub fn run(self: *Daemon) !void {
        global_stop_requested.store(false, .release);
        platform.process.installStopHandler(&global_stop_requested);

        if (self.paths) |*p| {
            log_mod.logger.info(
                "Aerogel daemon listening (pid={d}, socket={s}, http=127.0.0.1:{d}, idleTimeoutMs={d}, mode=event-loop)",
                .{ platform.process.currentPid(), p.socket, self.http_port, self.options.idle_timeout_ms },
            );
        } else {
            log_mod.logger.info(
                "Aerogel listening (pid={d}, http=127.0.0.1:{d}, mode=single-app)",
                .{ platform.process.currentPid(), self.http_port },
            );
        }

        const POLL = platform.event.POLL;
        const pollFd = platform.event.pollFd;
        var pollfds: std.ArrayList(platform.event.PollFd) = .empty;
        defer pollfds.deinit(self.allocator);

        while (!self.stop_requested and !global_stop_requested.load(.acquire)) {
            self.flushBridgeQueues();
            self.reapPendingUnloads();
            self.reapHelperPids();
            self.sweepPendingLaunches();
            self.sweepPendingWindows();
            if (self.hub) |*h| h.sweep();
            self.loop.sweep();

            const now = time_mod.milliTimestamp();
            if (self.pending_launches.items.len == 0 and self.pending_windows.items.len == 0) {
                if (self.options.exit_on_last_window) {
                    if (self.had_window and self.idle_timer.active_windows == 0) {
                        log_mod.logger.info("Last window closed; exiting cleanly", .{});
                        break;
                    }
                } else if (self.idle_timer.shouldExit(now)) {
                    log_mod.logger.info("Idle timeout reached with no open windows; exiting cleanly", .{});
                    break;
                }
            }

            pollfds.clearRetainingCapacity();
            // Fixed slots: 0=control (optional), 1=http, 2=wake, optional cdp_read_fd.
            try pollfds.append(self.allocator, pollFd(self.control_fd, if (platform.handle.isValid(self.control_fd)) POLL.IN else 0));
            try pollfds.append(self.allocator, pollFd(self.loop.engine.listenHandle(), POLL.IN));
            try pollfds.append(self.allocator, pollFd(self.loop.wake.pollHandle(), POLL.IN));

            const cdp_idx: ?usize = if (self.cdp.readFd()) |cfd| blk: {
                const idx = pollfds.items.len;
                try pollfds.append(self.allocator, pollFd(cfd, POLL.IN));
                break :blk idx;
            } else null;

            try self.loop.appendPollFds(&pollfds);
            if (self.hub) |*h| try h.appendPollFds(&pollfds);
            const hub_listen_idx = pollfds.items.len;
            if (self.hub_listener) |l| try pollfds.append(self.allocator, pollFd(l.server.socket.handle, POLL.IN));

            const pw_start = pollfds.items.len;
            const pw_count = self.pending_windows.items.len;
            for (self.pending_windows.items) |pw| {
                const fd = if (!pw.client_disconnected and pw.client.connected()) pw.client.fd else platform.invalid_handle;
                try pollfds.append(self.allocator, pollFd(fd, if (platform.handle.isValid(fd)) POLL.IN else 0));
            }

            const ew_start = pollfds.items.len;
            const ew_count = self.external_windows.items.len;
            for (self.external_windows.items) |ew| {
                try pollfds.append(self.allocator, pollFd(ew.fd, POLL.IN));
            }

            const tasks_at = pollfds.items.len;
            try self.loop.tasks.append(&pollfds);

            const idle_ms: i32 = blk: {
                if (self.pending_launches.items.len > 0 or self.pending_windows.items.len > 0) break :blk 50;
                const rem = self.idle_timer.remainingMs(now) orelse break :blk 200;
                break :blk @intCast(@min(@as(u64, 200), @max(@as(u64, 1), rem)));
            };

            const prc = platform.event.poll(pollfds.items, self.loop.tasks.timeout(idle_ms)) catch |err| {
                if (err == error.Interrupted) continue;
                break;
            };
            if (prc == 0) {
                self.loop.tasks.dispatch(pollfds.items[tasks_at..]);
                continue;
            }

            // 1. Wake signal (worker thread finished call or enqueued topic message).
            if ((pollfds.items[2].revents & POLL.IN) != 0) {
                self.loop.drainWake();
                self.flushBridgeQueues();
            }

            // 2. WebSocket and HTTP connections.
            self.loop.processReady(pollfds.items, (pollfds.items[1].revents & POLL.IN) != 0);
            if (self.hub) |*h| h.processReady(pollfds.items);
            if (self.hub_listener) |l| {
                if ((pollfds.items[hub_listen_idx].revents & POLL.IN) != 0) self.loop.engine.acceptFrom(l.server.socket.handle);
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
            if (platform.handle.isValid(self.control_fd) and (pollfds.items[0].revents & POLL.IN) != 0) {
                while (true) {
                    const client_fd = platform.ipc.accept(self.control_fd) orelse break;
                    self.handleControlClient(client_fd);
                }
            }

            // 7. What native code has scheduled.
            self.loop.tasks.dispatch(pollfds.items[tasks_at..]);
        }
    }

    pub fn flushBridgeQueues(self: *Daemon) void {
        var frames: std.ArrayList(bridge_mod.OutboundFrame) = .empty;
        defer frames.deinit(self.allocator);

        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            self.loop.flushBridge(app_ptr.*.bridge, &frames);
        }
    }

    pub fn onExtraSocketReleased(ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        if (self.hub) |*h| _ = h.onSocketReleased(fd, pending);
    }

    pub fn daemonRouterMiddleware(
        ctx: ?*anyopaque,
        req: *server_mod.Request,
        res: *server_mod.Response,
        next: *const server_mod.Next,
    ) anyerror!void {
        _ = next;
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
        if (self.hub) |*h| {
            if (std.mem.startsWith(u8, req.path, hub_mod.path_prefix)) {
                return h.handleHttp(&.{ self.http_port, self.options.hub_port }, req, res);
            }
        }
        if (self.single_app) |app| {
            if (origin_mod.routeHostToSlug(req.header("Host"), self.http_port) == null) {
                return app.sub_server.dispatch(req, res);
            }
        }
        return dispatchByHost(self.http_port, &self.apps_by_slug, req, res);
    }

    pub fn onTargetDestroyed(ctx: *anyopaque, target_id: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        self.removeTarget(target_id);
    }

    pub fn onTargetDetached(ctx: *anyopaque, session_id: []const u8, target_id_opt: ?[]const u8) void {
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

    pub fn reapHelperPids(self: *Daemon) void {
        var i: usize = 0;
        while (i < self.helper_pids.items.len) {
            if (platform.process.hasExited(self.helper_pids.items[i])) {
                _ = self.helper_pids.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn removeTarget(self: *Daemon, target_id: []const u8) void {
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
                    t.deinit(self.allocator);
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

    fn clearTargetSlugs(self: *Daemon) void {
        var it = self.target_to_slug.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.target_to_slug.clearRetainingCapacity();
    }

    pub fn onBrowserDisconnected(ctx: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const now = time_mod.milliTimestamp();

        self.clearTargetSlugs();

        var to_unload: std.ArrayList(*DaemonApp) = .empty;
        defer to_unload.deinit(self.allocator);

        var ait = self.apps_by_slug.valueIterator();
        while (ait.next()) |app_ptr| {
            const app = app_ptr.*;
            for (app.targets.items) |*t| {
                revokeWindowGrants(app, t);
                t.deinit(self.allocator);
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
        if (self.options.exit_on_last_window) self.had_window = true;
    }

    pub fn onCdpResponse(ctx: *anyopaque, id: u32, raw_json: []const u8) void {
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

    pub fn handleControlClient(self: *Daemon, fd: platform.Handle) void {
        var client: protocol.Client = .{ .fd = fd };
        var owns_fd = true;
        defer if (owns_fd) {
            platform.handle.close(fd);
        };

        if (!platform.ipc.peerIsSameUser(fd)) {
            log_mod.logger.warn("[daemon] Rejected control connection from unauthorized peer UID", .{});
            self.writeError(client, "unauthorized", "peer uid mismatch");
            return;
        }

        // Clients send their request at once. This is on the loop that serves every app, so
        // one that sends nothing must not hold it up for long.
        const line_opt = protocol.readLineFd(self.allocator, fd, protocol.MAX_MESSAGE_BYTES, .{ .timeout_ms = 500 }) catch |err| {
            self.writeError(client, "read_error", @errorName(err));
            return;
        };
        const line = line_opt orelse return;
        defer self.allocator.free(line);

        var parsed = protocol.parseRequest(self.allocator, line) catch |err| {
            self.writeError(client, "bad_request", @errorName(err));
            return;
        };
        defer parsed.deinit();
        client.id = parsed.id();

        switch (parsed.command) {
            .ping => self.handlePing(client),
            .list => self.handleList(client),
            .shutdown => {
                self.writeResult(client, message.Empty{});
                self.stop_requested = true;
            },
            .launch => {
                owns_fd = !self.handleLaunch(client, parsed.value());
            },
            .window => {
                owns_fd = !self.handleWindow(client, parsed.value());
            },
            .close => self.handleClose(client, parsed.value()),
            .@"hub.list" => self.handleHubList(client),
            .@"hub.get" => self.handleHubGet(client, parsed.value()),
            .@"hub.set" => self.handleHubSet(client, parsed.value()),
            .@"hub.send" => self.handleHubSend(client, parsed.value()),
            .@"hub.subscribe" => {
                owns_fd = !self.handleHubSubscribe(client, parsed.value());
            },
            .@"files.search" => {
                if (self.file_search.start(&self.loop.tasks, client, line)) {
                    owns_fd = false;
                } else |err| self.writeError(client, "search_failed", @errorName(err));
            },
        }
    }

    fn requireHubChannel(self: *Daemon, client: protocol.Client, req: *const protocol.Params) ?struct { hub: *hub_mod.Hub, channel: []const u8 } {
        const h = if (self.hub) |*hp| hp else {
            self.writeError(client, "hub_disabled", "Hub not enabled (start daemon with --hub)");
            return null;
        };
        const ch = req.channel orelse {
            self.writeError(client, "bad_request", "MissingChannel");
            return null;
        };
        if (!hub_mod.isValidChannel(ch)) {
            self.writeError(client, "bad_request", "InvalidChannel");
            return null;
        }
        return .{ .hub = h, .channel = ch };
    }

    pub fn handleHubList(self: *Daemon, client: protocol.Client) void {
        const h = if (self.hub) |*hp| hp else {
            self.writeError(client, "hub_disabled", "Hub not enabled (start daemon with --hub)");
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const Summary = struct {
            name: []const u8,
            hasValue: bool,
            clients: usize,
            subscribers: usize,
            updatedAtMs: i64,
        };
        var list: std.ArrayList(Summary) = .empty;
        var it = h.channels.valueIterator();
        while (it.next()) |ch_ptr| {
            const ch = ch_ptr.*;
            list.append(a, .{
                .name = ch.name,
                .hasValue = ch.latest_json != null,
                .clients = h.clientCount(ch.name),
                .subscribers = h.subscriberCount(ch.name),
                .updatedAtMs = ch.updated_at_ms,
            }) catch continue;
        }
        self.writeResult(client, .{ .channels = list.items });
    }

    pub fn handleHubGet(self: *Daemon, client: protocol.Client, req: *const protocol.Params) void {
        const ctx = self.requireHubChannel(client, req) orelse return;
        const ch = ctx.hub.channels.get(ctx.channel);
        const raw = if (ch) |c| c.latest_json orelse "null" else "null";
        self.writeResult(client, .{
            .channel = ctx.channel,
            .value = message.Raw{ .text = raw },
            .connected = ctx.hub.clientCount(ctx.channel) > 0,
            .updatedAtMs = if (ch) |c| c.updated_at_ms else @as(i64, 0),
        });
    }

    pub fn handleHubSet(self: *Daemon, client: protocol.Client, req: *const protocol.Params) void {
        const ctx = self.requireHubChannel(client, req) orelse return;
        const val = req.value orelse {
            self.writeError(client, "bad_request", "MissingValue");
            return;
        };
        const json_text = std.json.Stringify.valueAlloc(self.allocator, val, .{}) catch {
            self.writeError(client, "out_of_memory", "OutOfMemory");
            return;
        };
        defer self.allocator.free(json_text);
        if (json_text.len > hub_mod.max_payload_bytes) {
            self.writeError(client, "too_large", "PayloadTooLarge");
            return;
        }
        ctx.hub.setValue(ctx.channel, json_text, true) catch |err| {
            self.writeError(client, "hub_error", @errorName(err));
            return;
        };
        self.writeResult(client, .{ .ok = true });
    }

    pub fn handleHubSend(self: *Daemon, client: protocol.Client, req: *const protocol.Params) void {
        const ctx = self.requireHubChannel(client, req) orelse return;
        const val = req.value orelse {
            self.writeError(client, "bad_request", "MissingValue");
            return;
        };
        const json_text = std.json.Stringify.valueAlloc(self.allocator, val, .{}) catch {
            self.writeError(client, "out_of_memory", "OutOfMemory");
            return;
        };
        defer self.allocator.free(json_text);
        const sent = ctx.hub.sendToClients(ctx.channel, json_text);
        self.writeResult(client, .{ .sent = sent });
    }

    pub fn handleHubSubscribe(self: *Daemon, client: protocol.Client, req: *const protocol.Params) bool {
        const ctx = self.requireHubChannel(client, req) orelse return false;
        const ch = ctx.hub.channels.get(ctx.channel);
        const raw = if (ch) |c| c.latest_json orelse "null" else "null";
        self.writeResult(client, .{
            .channel = ctx.channel,
            .value = message.Raw{ .text = raw },
            .connected = ctx.hub.clientCount(ctx.channel) > 0,
            .updatedAtMs = if (ch) |c| c.updated_at_ms else @as(i64, 0),
        });
        ctx.hub.addSubscriber(client.fd, ctx.channel) catch {
            return false;
        };
        return true;
    }

    pub fn writeResult(self: *Daemon, client: protocol.Client, value: anytype) void {
        self.writeLine(client.fd, .{ .id = client.id, .result = value });
    }

    pub fn writeError(self: *Daemon, client: protocol.Client, code: []const u8, msg: []const u8) void {
        self.writeLine(client.fd, .{ .id = client.id, .@"error" = message.Error{ .code = code, .message = msg } });
    }

    fn writeLine(self: *Daemon, fd: platform.Handle, value: anytype) void {
        const out = protocol.encodeLine(self.allocator, value) catch return;
        defer self.allocator.free(out);
        platform.handle.writeAll(fd, out) catch {};
    }

    pub fn handlePing(self: *Daemon, client: protocol.Client) void {
        const now = time_mod.milliTimestamp();
        self.writeResult(client, protocol.PingResult{
            .pid = @intCast(platform.process.currentPid()),
            .port = self.http_port,
            .browserAlive = self.cdp.isAlive(),
            .apps = self.apps_by_slug.count(),
            .windows = self.idle_timer.active_windows,
            .idleExitMs = self.options.idle_timeout_ms,
            .uptimeMs = @max(0, now - self.started_at_ms),
            .browserWrapper = self.browser_wrapper_argv,
            .browserArgs = self.browser_args_argv,
        });
    }

    pub fn handleClose(self: *Daemon, client: protocol.Client, req: *const protocol.Params) void {
        const tid = req.targetId orelse {
            self.writeError(client, "bad_request", "MissingTargetId");
            return;
        };
        if (!self.target_to_slug.contains(tid) and self.findExternalWindowIndex(tid) == null) {
            self.writeError(client, "not_found", "Unknown targetId");
            return;
        }
        self.cdp.closeTarget(tid) catch |err| {
            self.writeError(client, "close_failed", @errorName(err));
            return;
        };
        self.writeResult(client, message.Empty{});
    }

    pub fn handleList(self: *Daemon, client: protocol.Client) void {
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
                .nativeLoaded = app.native_caps.items.len > 0,
                .singleInstance = app.config.singleInstance,
                .unloadOnClose = app.config.unloadOnClose,
                .targets = tids,
            }) catch continue;
        }
        self.writeResult(client, protocol.ListResult{
            .apps = summaries.items,
            .browserWrapper = self.browser_wrapper_argv,
            .browserArgs = self.browser_args_argv,
        });
    }

    pub fn ensureBrowserAlive(self: *Daemon) !void {
        if (self.cdp.isAlive()) return;
        log_mod.logger.info("[daemon] Starting (or restarting) shared Chromium instance", .{});
        try self.cdp.start(
            self.environ_map,
            self.profile_dir,
            self.options.browser_path,
            self.browser_wrapper_argv,
            self.browser_args_argv,
        );
    }

    pub fn resolveConfigPathFromRequest(self: *Daemon, req: *const protocol.Params, a: std.mem.Allocator) ![]const u8 {
        if (req.configPath) |cp| {
            if (cp.len > 0) return protocol.absolutePath(a, req.cwd, cp);
        }
        const dir = req.appDir orelse return error.MissingLaunchTarget;
        const abs_dir = try protocol.absolutePath(a, req.cwd, dir);
        const name = config_mod.findDefaultName(self.io, abs_dir) orelse return error.ConfigNotFound;
        return std.fs.path.join(a, &.{ abs_dir, name });
    }

    pub fn deinit(self: *Daemon) void {
        const allocator = self.allocator;
        if (platform.handle.isValid(self.control_fd)) {
            platform.handle.close(self.control_fd);
            self.control_fd = platform.invalid_handle;
        }
        if (self.paths) |*p| platform.ipc.removeEndpoint(allocator, p.socket);

        self.failAllPendingLaunches("daemon_shutdown", "Daemon shutting down");
        self.pending_launches.deinit(allocator);
        self.failAllPendingWindows("daemon_shutdown", "Daemon shutting down");
        self.pending_windows.deinit(allocator);
        self.closeAllExternalWindows();
        self.external_windows.deinit(allocator);
        self.helper_pids.deinit(allocator);
        self.cdp.deinit();

        // Before apps go: closes WebSockets, finishes in-flight saves and frees upload jobs.
        self.loop.stopAndDestroy();
        self.file_search.deinit();
        if (self.hub) |*h| h.deinit();
        self.hub = null;
        if (self.hub_listener) |*l| l.close(self.io);
        self.hub_listener = null;

        self.reapPendingUnloads();

        var apps_to_free: std.ArrayList(*DaemonApp) = .empty;
        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            apps_to_free.append(allocator, app_ptr.*) catch {};
        }
        self.apps_by_slug.clearRetainingCapacity();
        self.apps_by_config.clearRetainingCapacity();
        self.clearTargetSlugs();

        for (apps_to_free.items) |app| app.deinit();
        apps_to_free.deinit(allocator);
        self.pending_unloads.deinit(allocator);
        self.apps_by_slug.deinit();
        self.apps_by_config.deinit();
        self.target_to_slug.deinit();

        self.http_server.deinit();
        if (self.browser_wrapper_argv) |w| wrapper_mod.freeArgv(allocator, w);
        if (self.browser_args_argv) |a| wrapper_mod.freeArgv(allocator, a);
        allocator.free(self.profile_dir);
        if (self.paths) |*p| p.deinit(allocator);
        allocator.destroy(self);
    }
};
