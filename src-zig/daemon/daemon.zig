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
const builtin = @import("builtin");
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
const js_api = @import("../browser/js_api.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const origin_mod = @import("origin.zig");
const idle_mod = @import("idle.zig");
const socket_util = @import("socket_util.zig");
const cdp_host_mod = @import("cdp_host.zig");
const CdpHost = cdp_host_mod.CdpHost;
const ws_conn_mod = @import("ws_conn.zig");
const WsConn = ws_conn_mod.WsConn;

pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 5 * 60 * 1000; // 5 minutes
/// Explicit small stack size for per-app native worker threads (default is 16 MB).
pub const WORKER_STACK_SIZE: usize = 512 * 1024;

pub const Options = struct {
    socket_path: ?[]const u8 = null,
    port: u16 = 0,
    idle_timeout_ms: u64 = DEFAULT_IDLE_TIMEOUT_MS,
    profile_dir: ?[]const u8 = null,
    browser_path: ?[]const u8 = null,
};

const TargetEntry = struct {
    target_id: []u8,
    session_id: []u8,
    instance_key: ?[]u8 = null,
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
    bridge: *BridgeServer,
    sub_server: *HTTPServer,
    worker_thread: ?std.Thread = null,

    targets: std.ArrayList(TargetEntry) = .empty,
    unloading: bool = false,

    fn workerMain(self: *DaemonApp) void {
        if (self.config.permissions.sandbox.enabled) {
            sandbox_mod.applySandbox(
                self.allocator,
                self.io,
                self.config.permissions.sandbox,
                self.config.allowedPaths,
                self.working_dir,
            ) catch |err| {
                log_mod.logger.warn("[daemon:{s}] Failed to apply Landlock sandbox: {any}", .{ self.slug, err });
            };
        }
        while (self.bridge.waitForNativeCall()) |req| {
            self.bridge.executeNativeCall(req);
        }
    }

    fn startWorker(self: *DaemonApp) !void {
        if (self.native_cap == null or self.worker_thread != null) return;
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
        }
        self.targets.deinit(self.allocator);

        self.sub_server.deinit();
        self.bridge.deinit();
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
    pwa_launch_retry,
    create_target,
    attach_target,
    add_script,
    navigate,
};

const PendingLaunch = struct {
    allocator: std.mem.Allocator,
    client_fd: std.posix.fd_t,
    app_slug: []u8,
    app_id: []u8,
    origin: []u8,
    app_url: []u8,
    shim_source: []u8,
    instance_key: ?[]u8 = null,
    target_id: ?[]u8 = null,
    session_id: ?[]u8 = null,
    used_pwa: bool = false,
    stage: LaunchStage,
    pending_cdp_id: u32 = 0,
    deadline_ms: i64,

    fn closeClient(self: *PendingLaunch) void {
        if (self.client_fd >= 0) {
            _ = std.c.close(self.client_fd);
            self.client_fd = -1;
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
        self.allocator.destroy(self);
    }
};

const LaunchPayloadJson = struct {
    launchId: u64,
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: ?std.json.ArrayHashMap([]const u8) = null,
    reused: bool = false,
    instanceKey: ?[]const u8 = null,
};

var global_stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn handleSignal(_: std.c.SIG) callconv(.c) void {
    global_stop_requested.store(true, .release);
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return;
    var act = std.c.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.mem.zeroes(std.c.sigset_t),
        .flags = 0,
    };
    _ = std.c.sigemptyset(&act.mask);
    _ = std.c.sigaction(.INT, &act, null);
    _ = std.c.sigaction(.TERM, &act, null);
}

fn createWakeFd() !std.posix.fd_t {
    if (builtin.os.tag == .linux) {
        const EFD_CLOEXEC: u32 = 0o2000000;
        const EFD_NONBLOCK: u32 = 0o4000;
        const rc = std.os.linux.eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return error.EventFdFailed;
        return @intCast(signed);
    }
    return error.UnsupportedOs;
}

fn signalWakeFd(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    var one: u64 = 1;
    _ = std.c.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
}

fn drainWakeFd(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    var val: u64 = 0;
    while (true) {
        const n = std.c.read(fd, std.mem.asBytes(&val).ptr, @sizeOf(u64));
        if (n <= 0) break;
    }
}

pub const Daemon = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    options: Options,
    paths: socket_util.RuntimePaths,
    profile_dir: []u8,

    http_server: *HTTPServer,
    http_port: u16,
    http_listen_fd: std.posix.fd_t = -1,
    control_fd: std.posix.fd_t = -1,
    wake_fd: std.posix.fd_t = -1,

    cdp: CdpHost,

    // All state below is owned exclusively by the single event-loop thread.
    apps_by_slug: std.StringHashMap(*DaemonApp),
    apps_by_config: std.StringHashMap(*DaemonApp),
    target_to_slug: std.StringHashMap([]u8),
    pending_unloads: std.ArrayList(*DaemonApp) = .empty,
    pending_launches: std.ArrayList(*PendingLaunch) = .empty,
    ws_conns: std.ArrayList(*WsConn) = .empty,
    next_conn_id: u64 = 1,

    idle_timer: idle_mod.IdleTimer,
    next_launch_id: u64 = 1,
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
            if (process_init.environ_map.get("XDG_DATA_HOME")) |xdg| {
                break :blk try std.fs.path.join(allocator, &.{ xdg, "aerogel", "daemon-browser" });
            }
            const home = process_init.environ_map.get("HOME") orelse "/tmp";
            break :blk try std.fs.path.join(allocator, &.{ home, ".local", "share", "aerogel", "daemon-browser" });
        };
        errdefer allocator.free(profile_dir);

        const control_fd = try socket_util.listenUnix(allocator, paths.socket);
        errdefer {
            _ = std.c.close(control_fd);
            socket_util.unlinkQuiet(allocator, paths.socket);
        }

        const wake_fd = try createWakeFd();
        errdefer _ = std.c.close(wake_fd);

        const http_server = try HTTPServer.init(
            allocator,
            io,
            options.port,
            "http://localhost:0",
            .{ .disk = "." },
            null,
            null,
        );
        errdefer http_server.deinit();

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
            .http_server = http_server,
            .http_port = http_server.port,
            .http_listen_fd = http_listen_fd,
            .control_fd = control_fd,
            .wake_fd = wake_fd,
            .cdp = undefined,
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
        });

        try http_server.useNamed("daemon_router", self, daemonRouterMiddleware);

        const server_origin = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.http_port});
        defer allocator.free(server_origin);
        try http_server.setOrigin(server_origin);

        return self;
    }

    fn onWorkerNotify(ctx: ?*anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        signalWakeFd(self.wake_fd);
    }

    fn onWsUpgrade(
        ctx: ?*anyopaque,
        bridge: *BridgeServer,
        fd: std.posix.fd_t,
        leftover: []const u8,
    ) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx orelse return));
        const conn_id = self.next_conn_id;
        self.next_conn_id += 1;
        const conn = WsConn.init(self.allocator, conn_id, fd, leftover, bridge) catch {
            _ = std.c.close(fd);
            return;
        };
        self.ws_conns.append(self.allocator, conn) catch {
            conn.deinit();
            return;
        };
        // Process any bytes that arrived right after the HTTP 101 headers.
        if (conn.rx_buf.items.len > 0) {
            conn.processBufferedFrames();
        }
    }

    pub fn run(self: *Daemon) !void {
        global_stop_requested.store(false, .release);
        installSignalHandlers();

        log_mod.logger.info(
            "Aerogel daemon listening (pid={d}, socket={s}, http=127.0.0.1:{d}, idleTimeoutMs={d}, mode=event-loop)",
            .{ std.c.getpid(), self.paths.socket, self.http_port, self.options.idle_timeout_ms },
        );

        var pollfds: std.ArrayList(std.c.pollfd) = .empty;
        defer pollfds.deinit(self.allocator);

        while (!self.stop_requested and !global_stop_requested.load(.acquire)) {
            self.flushBridgeQueues();
            self.reapClosedWsConns();
            self.reapPendingUnloads();
            self.sweepPendingLaunches();

            const now = time_mod.milliTimestamp();
            if (self.pending_launches.items.len == 0 and self.idle_timer.shouldExit(now)) {
                log_mod.logger.info("Idle timeout reached with no open windows; exiting cleanly", .{});
                break;
            }

            pollfds.clearRetainingCapacity();
            // Fixed slots: 0=control, 1=http, 2=wake, optional cdp_read_fd.
            try pollfds.append(self.allocator, .{ .fd = self.control_fd, .events = std.c.POLL.IN, .revents = 0 });
            try pollfds.append(self.allocator, .{ .fd = self.http_listen_fd, .events = std.c.POLL.IN, .revents = 0 });
            try pollfds.append(self.allocator, .{ .fd = self.wake_fd, .events = std.c.POLL.IN, .revents = 0 });

            const cdp_idx: ?usize = if (self.cdp.readFd()) |cfd| blk: {
                const idx = pollfds.items.len;
                try pollfds.append(self.allocator, .{ .fd = cfd, .events = std.c.POLL.IN, .revents = 0 });
                break :blk idx;
            } else null;

            const ws_start = pollfds.items.len;
            for (self.ws_conns.items) |conn| {
                var ev: i16 = std.c.POLL.IN;
                if (conn.hasPendingWrite()) ev |= std.c.POLL.OUT;
                try pollfds.append(self.allocator, .{ .fd = conn.fd, .events = ev, .revents = 0 });
            }

            const timeout_ms: c_int = blk: {
                if (self.pending_launches.items.len > 0) break :blk 50;
                const rem = self.idle_timer.remainingMs(now) orelse break :blk 200;
                break :blk @intCast(@min(@as(u64, 200), @max(@as(u64, 1), rem)));
            };

            const prc = std.c.poll(pollfds.items.ptr, @intCast(pollfds.items.len), timeout_ms);
            if (prc < 0) {
                if (std.posix.errno(prc) == .INTR) continue;
                break;
            }
            if (prc == 0) continue;

            // 1. Wake fd (worker thread finished call or enqueued topic message).
            if ((pollfds.items[2].revents & std.c.POLL.IN) != 0) {
                drainWakeFd(self.wake_fd);
                self.flushBridgeQueues();
            }

            // 2. WebSocket connections.
            const ws_count = self.ws_conns.items.len;
            var wi: usize = 0;
            while (wi < ws_count and ws_start + wi < pollfds.items.len) : (wi += 1) {
                const rev = pollfds.items[ws_start + wi].revents;
                if (rev == 0) continue;
                const conn = self.ws_conns.items[wi];
                if ((rev & (std.c.POLL.ERR | std.c.POLL.HUP | std.c.POLL.NVAL)) != 0) {
                    if ((rev & std.c.POLL.IN) != 0) conn.onReadable();
                    conn.closed = true;
                    continue;
                }
                if ((rev & std.c.POLL.IN) != 0) conn.onReadable();
                if ((rev & std.c.POLL.OUT) != 0) conn.flushWritable();
            }

            // 3. HTTP listener (accept all queued connections synchronously; zero threads spawned).
            if ((pollfds.items[1].revents & std.c.POLL.IN) != 0) {
                self.acceptHttpConnections();
            }

            // 4. CDP pipe (events & crash detection).
            if (cdp_idx) |cidx| {
                const rev = pollfds.items[cidx].revents;
                if ((rev & (std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR)) != 0) {
                    self.cdp.pumpReadable();
                }
            }

            // 5. Control Unix socket.
            if ((pollfds.items[0].revents & std.c.POLL.IN) != 0) {
                while (true) {
                    const client_fd = std.c.accept(self.control_fd, null, null);
                    if (client_fd < 0) break;
                    self.handleControlClient(client_fd);
                }
            }
        }
    }

    fn acceptHttpConnections(self: *Daemon) void {
        const listener = if (self.http_server.listener) |*l| l else return;
        while (true) {
            const sock = listener.accept(self.io) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            self.http_server.handleConnection(sock) catch {};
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
        const slug = origin_mod.routeHostToSlug(req.header("Host"), self.http_port, true) orelse {
            try res.send(404, "text/plain; charset=utf-8", "Unknown Aerogel app host");
            return;
        };

        const app = self.apps_by_slug.get(slug) orelse {
            try res.send(404, "text/plain; charset=utf-8", "Aerogel app not loaded");
            return;
        };
        if (app.unloading) {
            try res.send(404, "text/plain; charset=utf-8", "Aerogel app unloading");
            return;
        }
        try app.sub_server.dispatchFrom(0, req, res);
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

    fn removeTarget(self: *Daemon, target_id: []const u8) void {
        const now = time_mod.milliTimestamp();
        const kv = self.target_to_slug.fetchRemove(target_id) orelse return;
        const slug = kv.value;
        defer self.allocator.free(kv.key);
        defer self.allocator.free(slug);

        self.idle_timer.onWindowClosed(now);

        if (self.apps_by_slug.get(slug)) |app| {
            for (app.targets.items, 0..) |t, i| {
                if (std.mem.eql(u8, t.target_id, target_id)) {
                    self.allocator.free(t.target_id);
                    self.allocator.free(t.session_id);
                    if (t.instance_key) |k| self.allocator.free(k);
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
            for (app.targets.items) |t| {
                self.allocator.free(t.target_id);
                self.allocator.free(t.session_id);
                if (t.instance_key) |k| self.allocator.free(k);
            }
            app.targets.clearRetainingCapacity();
            if (app.config.unloadOnClose) {
                to_unload.append(self.allocator, app) catch {};
            }
        }
        for (to_unload.items) |app| self.detachApp(app);
        self.failAllPendingLaunches("browser_disconnected", "Chromium disconnected during launch");
        self.idle_timer.onAllWindowsLost(now);
    }

    fn failPendingLaunch(self: *Daemon, pl: *PendingLaunch, code: []const u8, msg: []const u8) void {
        if (pl.client_fd >= 0) {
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

    fn onCdpResponse(ctx: *anyopaque, id: u32, raw_json: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        var idx_opt: ?usize = null;
        for (self.pending_launches.items, 0..) |pl, i| {
            if (pl.pending_cdp_id == id) {
                idx_opt = i;
                break;
            }
        }
        const idx = idx_opt orelse return;
        const pl = self.pending_launches.swapRemove(idx);
        self.advancePendingLaunch(pl, raw_json);
    }

    fn sendCreateTarget(self: *Daemon, pl: *PendingLaunch) !void {
        const CreateParams = struct { url: []const u8, newWindow: bool = true };
        pl.stage = .create_target;
        pl.used_pwa = false;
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
                    _ = self.cdp.sendAsyncTyped(pwa.ChangeAppUserSettingsParams, "PWA.changeAppUserSettings", null, .{
                        .manifestId = manifest_id,
                        .displayMode = .standalone,
                    }) catch {};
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
                    return;
                }
                self.sendCreateTarget(pl) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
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
                pl.session_id = self.allocator.dupe(u8, sid_raw) catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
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

    fn finishPendingLaunch(self: *Daemon, pl: *PendingLaunch) void {
        defer pl.deinit();
        const tid = pl.target_id orelse {
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "window_open_failed", "MissingTargetId");
            return;
        };
        const sid = pl.session_id orelse {
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "window_open_failed", "MissingSessionId");
            return;
        };
        const app = self.apps_by_slug.get(pl.app_slug) orelse {
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "window_open_failed", "AppUnloaded");
            return;
        };

        const owned_tid = self.allocator.dupe(u8, tid) catch {
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const owned_sid = self.allocator.dupe(u8, sid) catch {
            self.allocator.free(owned_tid);
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const owned_ik: ?[]u8 = if (pl.instance_key) |k|
            (self.allocator.dupe(u8, k) catch null)
        else
            null;
        const map_tid = self.allocator.dupe(u8, tid) catch {
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        const map_slug = self.allocator.dupe(u8, app.slug) catch {
            self.allocator.free(map_tid);
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };

        app.targets.append(self.allocator, .{
            .target_id = owned_tid,
            .session_id = owned_sid,
            .instance_key = owned_ik,
        }) catch {
            self.allocator.free(map_tid);
            self.allocator.free(map_slug);
            self.allocator.free(owned_tid);
            self.allocator.free(owned_sid);
            if (owned_ik) |k| self.allocator.free(k);
            if (pl.client_fd >= 0) self.writeError(pl.client_fd, "oom", "OutOfMemory");
            return;
        };
        self.target_to_slug.put(map_tid, map_slug) catch {};
        self.idle_timer.onWindowOpened();

        log_mod.logger.info("[daemon:{s}] Opened window targetId={s} pwa={} origin={s}", .{
            app.slug, tid, pl.used_pwa, app.origin,
        });

        if (pl.client_fd >= 0) {
            self.writeJson(pl.client_fd, protocol.LaunchResponse{
                .appId = pl.app_id,
                .origin = pl.origin,
                .url = pl.app_url,
                .targetId = tid,
                .reused = false,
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
            app.deinit();
        }
    }

    fn handleControlClient(self: *Daemon, fd: std.posix.fd_t) void {
        var owns_fd = true;
        defer if (owns_fd) {
            _ = std.c.close(fd);
        };

        if (!socket_util.verifyPeerUid(fd)) {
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
        }
    }

    fn writeJson(self: *Daemon, fd: std.posix.fd_t, payload: anytype) void {
        const out = protocol.encodeLine(self.allocator, payload) catch return;
        defer self.allocator.free(out);
        protocol.writeAllFd(fd, out) catch {};
    }

    fn writeError(self: *Daemon, fd: std.posix.fd_t, code: []const u8, msg: []const u8) void {
        self.writeJson(fd, protocol.ErrorResponse{
            .code = code,
            .@"error" = msg,
        });
    }

    fn handlePing(self: *Daemon, fd: std.posix.fd_t) void {
        const now = time_mod.milliTimestamp();
        self.writeJson(fd, protocol.PingResponse{
            .pid = @intCast(std.c.getpid()),
            .port = self.http_port,
            .browserAlive = self.cdp.isAlive(),
            .apps = self.apps_by_slug.count(),
            .windows = self.idle_timer.active_windows,
            .idleExitMs = self.options.idle_timeout_ms,
            .uptimeMs = @max(0, now - self.started_at_ms),
        });
    }

    fn handleList(self: *Daemon, fd: std.posix.fd_t) void {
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
        self.writeJson(fd, protocol.ListResponse{ .apps = summaries.items });
    }

    fn ensureBrowserAlive(self: *Daemon) !void {
        if (self.cdp.isAlive()) return;
        log_mod.logger.info("[daemon] Starting (or restarting) shared Chromium instance", .{});
        try self.cdp.start(self.environ_map, self.profile_dir, self.options.browser_path);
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

        const app = try self.allocator.create(DaemonApp);
        errdefer self.allocator.destroy(app);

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
    fn handleLaunch(self: *Daemon, fd: std.posix.fd_t, req: *const protocol.Request) bool {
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
        if (app.config.singleInstance or (req.instanceKey != null and req.instanceKey.?.len > 0)) {
            for (app.targets.items) |t| {
                if (req.instanceKey) |ik| {
                    if (ik.len > 0) {
                        if (t.instance_key) |tk| {
                            if (std.mem.eql(u8, tk, ik)) {
                                reuse_tid = t.target_id;
                                break;
                            }
                        }
                        continue;
                    }
                }
                if (app.config.singleInstance) {
                    reuse_tid = t.target_id;
                    break;
                }
            }
        }

        const launch_payload = LaunchPayloadJson{
            .launchId = launch_id,
            .argv = argv_slice,
            .cwd = req.cwd,
            .env = req.env,
            .reused = reuse_tid != null,
            .instanceKey = req.instanceKey,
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
            pl.client_fd = -1;
            pl.deinit();
            self.writeError(fd, "window_open_failed", @errorName(err));
            return false;
        };
        pl.pending_cdp_id = cdp_id;
        self.pending_launches.append(self.allocator, pl) catch {
            pl.client_fd = -1;
            pl.deinit();
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        return true;
    }

    pub fn deinit(self: *Daemon) void {
        const allocator = self.allocator;
        if (self.control_fd >= 0) {
            _ = std.c.close(self.control_fd);
            self.control_fd = -1;
        }
        socket_util.unlinkQuiet(allocator, self.paths.socket);

        self.failAllPendingLaunches("daemon_shutdown", "Daemon shutting down");
        self.pending_launches.deinit(allocator);
        self.cdp.deinit();

        for (self.ws_conns.items) |conn| conn.deinit();
        self.ws_conns.deinit(allocator);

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
        if (self.wake_fd >= 0) {
            _ = std.c.close(self.wake_fd);
            self.wake_fd = -1;
        }
        allocator.free(self.profile_dir);
        self.paths.deinit(allocator);
        allocator.destroy(self);
    }
};
