//! The single non-blocking `poll()` event loop shared by `Daemon`, `App`,
//! `web_app`, `pwa_install`, and tests. Owns `http_conn.Engine`, the wake
//! signal, and every upgraded bridge `WsConn`.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const server_mod = @import("bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const ws_conn_mod = @import("../bridge/ws_conn.zig");
const WsConn = ws_conn_mod.WsConn;
const http_conn = @import("../daemon/http_conn.zig");
const Tasks = @import("tasks.zig").Tasks;

pub const EventLoop = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    bridge: ?*BridgeServer = null,
    engine: http_conn.Engine,
    /// What native code has scheduled on this loop.
    tasks: Tasks,
    wake: platform.event.WakeSignal,
    ws_conns: std.ArrayList(*WsConn) = .empty,
    next_conn_id: u64 = 1,
    ws_start: usize = 0,
    released_extra_ctx: ?*anyopaque = null,
    released_extra_fn: ?*const fn (ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    /// Create an event loop around an already-listening `BridgeHttpServer`.
    /// When `bridge_opt` is set (single-app mode), its WebSocket handoff and
    /// outbox wake hook are wired automatically.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        server: *BridgeHttpServer,
        bridge_opt: ?*BridgeServer,
    ) !*EventLoop {
        const self = try allocator.create(EventLoop);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .bridge = bridge_opt,
            .engine = undefined,
            .wake = try platform.event.WakeSignal.init(),
            .tasks = undefined,
        };
        errdefer self.wake.deinit();
        self.tasks = try .init(allocator, io);
        errdefer self.tasks.deinit();

        self.engine = try http_conn.Engine.init(allocator, io, server, self, notify);
        errdefer self.engine.deinit();
        self.engine.released_ctx = self;
        self.engine.released_fn = onHttpSocketReleased;
        platform.handle.setNonBlocking(self.engine.listenHandle());

        if (bridge_opt) |br| {
            server.ws_handoff = self.wsHandoff();
            self.attachOutbox(br);
        }
        return self;
    }

    pub fn notify(ctx: ?*anyopaque) void {
        const self: *EventLoop = @ptrCast(@alignCast(ctx orelse return));
        self.wake.signal();
    }

    pub fn wsHandoff(self: *EventLoop) server_mod.WsHandoff {
        return .{ .ctx = self, .callback = onWsUpgrade };
    }

    pub fn attachOutbox(self: *EventLoop, br: *BridgeServer) void {
        br.outbox.notify_ctx = self;
        br.outbox.notify_fn = notify;
    }

    pub fn onWsUpgrade(
        ctx: ?*anyopaque,
        br: *BridgeServer,
        fd: platform.Handle,
        leftover: []const u8,
    ) void {
        const self: *EventLoop = @ptrCast(@alignCast(ctx orelse return));
        const conn_id = self.next_conn_id;
        self.next_conn_id += 1;
        const conn = WsConn.init(self.allocator, conn_id, fd, leftover, br) catch {
            platform.handle.close(fd);
            return;
        };
        self.ws_conns.append(self.allocator, conn) catch {
            conn.deinit();
            return;
        };
    }

    pub fn onHttpSocketReleased(ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void {
        const self: *EventLoop = @ptrCast(@alignCast(ctx orelse return));
        for (self.ws_conns.items) |conn| {
            if (conn.fd == fd) {
                ws_conn_mod.onReleased(self.ws_conns.items, fd, pending);
                return;
            }
        }
        if (self.released_extra_fn) |f| f(self.released_extra_ctx, fd, pending);
    }

    pub fn reapClosedWsConns(self: *EventLoop) void {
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

    pub fn closeConnsForBridge(self: *EventLoop, br: *BridgeServer) void {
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

    pub fn flushBridge(
        self: *EventLoop,
        br: *BridgeServer,
        frames: *std.ArrayList(bridge_mod.OutboundFrame),
    ) void {
        ws_conn_mod.flushOutbox(self.allocator, br, self.ws_conns.items, frames);
    }

    pub fn sweep(self: *EventLoop) void {
        self.reapClosedWsConns();
        self.engine.sweep();
    }

    pub fn appendPollFds(self: *EventLoop, pollfds: *std.ArrayList(platform.event.PollFd)) !void {
        self.ws_start = try ws_conn_mod.appendPollFds(self.ws_conns.items, pollfds, self.allocator);
        try self.engine.appendPollFds(pollfds, self.allocator);
    }

    pub fn drainWake(self: *EventLoop) void {
        self.wake.drain();
        self.engine.onWake();
    }

    pub fn processReady(self: *EventLoop, pollfds: []const platform.event.PollFd, accept_ready: bool) void {
        ws_conn_mod.processReady(self.ws_conns.items, pollfds, self.ws_start, self.ws_conns.items.len);
        self.engine.processReady(pollfds);
        if (accept_ready) self.engine.acceptReady();
    }

    pub fn startThread(self: *EventLoop) !void {
        if (self.thread != null) return;
        self.stop.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, runThread, .{self});
    }

    fn runThread(self: *EventLoop) void {
        const POLL = platform.event.POLL;
        var fds: std.ArrayList(platform.event.PollFd) = .empty;
        defer fds.deinit(self.allocator);
        var frames: std.ArrayList(bridge_mod.OutboundFrame) = .empty;
        defer frames.deinit(self.allocator);

        while (!self.stop.load(.acquire)) {
            if (self.bridge) |br| self.flushBridge(br, &frames);
            self.sweep();

            fds.clearRetainingCapacity();
            fds.append(self.allocator, platform.event.pollFd(self.engine.listenHandle(), POLL.IN)) catch return;
            fds.append(self.allocator, platform.event.pollFd(self.wake.pollHandle(), POLL.IN)) catch return;
            self.appendPollFds(&fds) catch return;
            const tasks_at = fds.items.len;
            self.tasks.append(&fds) catch return;

            const n = platform.event.poll(fds.items, self.tasks.timeout(20)) catch |err| {
                if (err == error.Interrupted) continue;
                return;
            };
            if (n == 0) {
                self.tasks.dispatch(fds.items[tasks_at..]);
                continue;
            }

            if ((fds.items[1].revents & POLL.IN) != 0) {
                self.drainWake();
                if (self.bridge) |br| self.flushBridge(br, &frames);
            }
            self.processReady(fds.items, (fds.items[0].revents & POLL.IN) != 0);
            self.tasks.dispatch(fds.items[tasks_at..]);
        }
    }

    pub fn stopAndDestroy(self: *EventLoop) void {
        self.stop.store(true, .release);
        self.wake.signal();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        if (self.bridge) |br| {
            if (br.outbox.notify_ctx == @as(?*anyopaque, self)) {
                br.outbox.notify_fn = null;
                br.outbox.notify_ctx = null;
            }
        }
        for (self.ws_conns.items) |conn| conn.deinit();
        self.ws_conns.deinit(self.allocator);
        self.engine.deinit();
        self.tasks.deinit();
        self.wake.deinit();
        self.allocator.destroy(self);
    }
};
