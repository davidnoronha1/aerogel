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
const BridgeServer = bridge_mod.BridgeServer;
const bridge_wire = @import("../bridge/wire.zig");
const server_mod = @import("../server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const wrapper_mod = @import("../browser/wrapper.zig");
const log_mod = @import("../util/log.zig");
const socket_mod = @import("../net/socket.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const origin_mod = @import("origin.zig");
const idle_mod = @import("idle.zig");
const socket_util = @import("socket_util.zig");
const cdp_host_mod = @import("cdp_host.zig");
const CdpHost = cdp_host_mod.CdpHost;
const ws_conn_mod = @import("ws_conn.zig");
const WsConn = ws_conn_mod.WsConn;
const http_conn = @import("http_conn.zig");
const apps_mod = @import("hosted_app.zig");
const launch_mod = @import("launch.zig");
const windows_mod = @import("windows.zig");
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

/// Host-header routing shared by the daemon router middleware and its tests:
/// `<slug>.localhost:<port>` selects the app's own unbound BridgeHttpServer, so
/// `/_aerogel/file/<token>` is resolved only against that app's registry.
pub fn dispatchByHost(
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

    http_server: *BridgeHttpServer,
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
    pub const extractStringField = launch_mod.extractStringField;
    pub const advancePendingLaunch = launch_mod.advancePendingLaunch;
    pub const computeWindowIdentity = launch_mod.computeWindowIdentity;
    pub const finishPendingLaunch = launch_mod.finishPendingLaunch;
    pub const handleLaunch = launch_mod.handleLaunch;
    pub const writeBestEffort = windows_mod.writeBestEffort;
    pub const sendClosedAndClose = windows_mod.sendClosedAndClose;
    pub const findExternalWindowIndex = windows_mod.findExternalWindowIndex;
    pub const closeExternalWindowByIndex = windows_mod.closeExternalWindowByIndex;
    pub const closeAllExternalWindows = windows_mod.closeAllExternalWindows;
    pub const failPendingWindow = windows_mod.failPendingWindow;
    pub const failAllPendingWindows = windows_mod.failAllPendingWindows;
    pub const sweepPendingWindows = windows_mod.sweepPendingWindows;
    pub const isClientDisconnected = windows_mod.isClientDisconnected;
    pub const processPendingWindowPolls = windows_mod.processPendingWindowPolls;
    pub const processExternalWindowPolls = windows_mod.processExternalWindowPolls;
    pub const onTargetInfo = windows_mod.onTargetInfo;
    pub const advancePendingWindow = windows_mod.advancePendingWindow;
    pub const handleWindow = windows_mod.handleWindow;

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
        const http_server = try BridgeHttpServer.init(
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
        platform.handle.setNonBlocking(http_listen_fd);
        platform.handle.setNonBlocking(control_fd);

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

    pub fn onWorkerNotify(ctx: ?*anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        self.wake.signal();
    }

    pub fn onWsUpgrade(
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
    pub fn onHttpSocketReleased(ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        for (self.ws_conns.items) |conn| {
            if (conn.fd != fd or conn.closed) continue;
            conn.queueRawEncoded(pending) catch {
                conn.closed = true;
                return;
            };
            conn.processBufferedFrames();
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

    pub fn flushBridgeQueues(self: *Daemon) void {
        var frames: std.ArrayList(bridge_mod.OutboundFrame) = .empty;
        defer frames.deinit(self.allocator);
        var msgs: std.ArrayList(bridge_mod.QueuedMessage) = .empty;
        defer msgs.deinit(self.allocator);

        var it = self.apps_by_slug.valueIterator();
        while (it.next()) |app_ptr| {
            const br = app_ptr.*.bridge;

            frames.clearRetainingCapacity();
            br.outbox.drainFrames(&frames);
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
            br.outbox.drainMessages(&msgs);
            for (msgs.items) |m| {
                defer br.outbox.freeMessage(m);
                const frame = bridge_wire.encodeMessage(self.allocator, m.topic, m.data) catch continue;
                defer self.allocator.free(frame);
                for (self.ws_conns.items) |conn| {
                    if (conn.closed or !conn.authenticated or conn.bridge != br) continue;
                    conn.queueFrame(.binary, frame) catch {
                        conn.closed = true;
                    };
                }
            }
        }
    }

    pub fn reapClosedWsConns(self: *Daemon) void {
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

    pub fn closeConnsForBridge(self: *Daemon, br: *BridgeServer) void {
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

    pub fn daemonRouterMiddleware(
        ctx: ?*anyopaque,
        req: *server_mod.Request,
        res: *server_mod.Response,
        next: *const server_mod.Next,
    ) anyerror!void {
        _ = next;
        const self: *Daemon = @ptrCast(@alignCast(ctx.?));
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

    pub fn onBrowserDisconnected(ctx: *anyopaque) void {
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

    pub fn writeJson(self: *Daemon, fd: platform.Handle, payload: anytype) void {
        const out = protocol.encodeLine(self.allocator, payload) catch return;
        defer self.allocator.free(out);
        protocol.writeAllFd(fd, out) catch {};
    }

    pub fn writeError(self: *Daemon, fd: platform.Handle, code: []const u8, msg: []const u8) void {
        self.writeJson(fd, protocol.ErrorResponse{
            .code = code,
            .@"error" = msg,
        });
    }

    pub fn handlePing(self: *Daemon, fd: platform.Handle) void {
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

    pub fn handleClose(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) void {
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

    pub fn handleList(self: *Daemon, fd: platform.Handle) void {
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

    pub fn ensureBrowserAlive(self: *Daemon) !void {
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

    pub fn resolveConfigPathFromRequest(self: *Daemon, req: *const protocol.Request, a: std.mem.Allocator) ![]const u8 {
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

test {
    _ = @import("daemon_test.zig");
}
