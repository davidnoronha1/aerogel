//! Optional generic channel hub inside the shared Aerogel daemon (`--hub`).
//!
//! Each named channel (`[a-zA-Z0-9._-]+`, 1..64 bytes) stores:
//!   - `latest_json`: the most recent JSON payload pushed via HTTP POST/PUT,
//!     a connected producer WebSocket, or `hub.set` on the control socket.
//!   - `updated_at_ms`: timestamp of the last update.
//!
//! External producers talk to `http://127.0.0.1:<port>/_hub/<channel>` (HTTP
//! GET/POST/PUT or WebSocket). Browser extensions authenticate via `Origin`
//! (`chrome-extension://...`, or exact matches from `--hub-origin`). Local
//! scripts without an `Origin` header authenticate via `--hub-token` when set.
//! Local desktop tools read snapshots, push updates, send commands back down
//! producer WebSockets, and subscribe to live `hub.event` lines over the
//! existing `0600` Unix control socket (`daemon.sock`).
//!
//! The hub listens on its own port (`Server`, default 47311), not on the
//! daemon's app port. App origins are `http://<slug>.localhost:<app port>`, so
//! putting the hub there would move every app to a new origin, and away from
//! its stored data, whenever the hub was switched on or off.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const frame = @import("../net/ws_frame.zig");
const server_mod = @import("../server/bridge_http_server.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const message = @import("../protocol/message.zig");
const protocol = @import("protocol.zig");
const EventLoop = @import("../server/event_loop.zig").EventLoop;

pub const path_prefix = "/_hub/";
pub const default_port: u16 = 47311;
pub const max_channel_bytes: usize = 64;
pub const max_payload_bytes: usize = 4 * 1024 * 1024;
pub const max_clients: usize = 32;
pub const max_subscribers: usize = 64;
pub const max_channels: usize = 128;

pub const Options = struct {
    /// Comma-separated exact `Origin` allowlist (e.g. `chrome-extension://<id>`).
    /// When null, any `chrome-extension://` origin is accepted; regular web
    /// origins (`http://`, `https://`, `null`) are always rejected.
    origin: ?[]const u8 = null,
    /// Optional Bearer token required for requests without an `Origin` header.
    token: ?[]const u8 = null,
};

pub const Channel = struct {
    name: []u8,
    latest_json: ?[]u8 = null,
    updated_at_ms: i64 = 0,

    fn deinit(self: *Channel, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.latest_json) |j| allocator.free(j);
    }
};

pub const HubClient = struct {
    fd: platform.Handle,
    channel: []u8,
    decoder: frame.Decoder = .{},
    tx_buf: std.ArrayList(u8) = .empty,
    tx_pos: usize = 0,
    closed: bool = false,

    fn hasPendingWrite(self: *const HubClient) bool {
        return self.tx_pos < self.tx_buf.items.len;
    }

    fn queueRaw(self: *HubClient, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (self.closed or bytes.len == 0) return;
        try self.tx_buf.appendSlice(allocator, bytes);
        self.flushWritable();
    }

    fn queueFrame(self: *HubClient, allocator: std.mem.Allocator, opcode: frame.Opcode, payload: []const u8) !void {
        if (self.closed) return;
        try frame.appendFrame(allocator, &self.tx_buf, opcode, payload);
        self.flushWritable();
    }

    fn flushWritable(self: *HubClient) void {
        while (self.tx_pos < self.tx_buf.items.len) {
            const avail = self.tx_buf.items[self.tx_pos..];
            const n = platform.handle.write(self.fd, avail) catch |err| {
                if (err == error.WouldBlock) return;
                self.closed = true;
                return;
            };
            if (n == 0) {
                self.closed = true;
                return;
            }
            self.tx_pos += @intCast(n);
        }
        if (self.tx_pos > 0) {
            self.tx_buf.clearRetainingCapacity();
            self.tx_pos = 0;
        }
    }

    fn deinit(self: *HubClient, allocator: std.mem.Allocator) void {
        platform.handle.close(self.fd);
        allocator.free(self.channel);
        self.decoder.deinit(allocator);
        self.tx_buf.deinit(allocator);
        allocator.destroy(self);
    }
};

pub const Subscriber = struct {
    fd: platform.Handle,
    channel: []u8,
    closed: bool = false,

    fn deinit(self: *Subscriber, allocator: std.mem.Allocator) void {
        platform.handle.close(self.fd);
        allocator.free(self.channel);
        allocator.destroy(self);
    }
};

pub fn isValidChannel(name: []const u8) bool {
    if (name.len == 0 or name.len > max_channel_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn extractChannel(path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, path_prefix)) return null;
    const name = path[path_prefix.len..];
    if (!isValidChannel(name)) return null;
    return name;
}

pub fn isLoopbackHost(host_header: ?[]const u8, port: u16) bool {
    const host = host_header orelse return false;
    var buf_ip: [32]u8 = undefined;
    var buf_lh: [32]u8 = undefined;
    const exp_ip = std.fmt.bufPrint(&buf_ip, "127.0.0.1:{d}", .{port}) catch return false;
    const exp_lh = std.fmt.bufPrint(&buf_lh, "localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(host, exp_ip) or std.ascii.eqlIgnoreCase(host, exp_lh);
}

pub fn isAuthorized(opts: Options, origin: ?[]const u8, authorization: ?[]const u8) bool {
    if (origin) |orig| {
        if (opts.origin) |allowlist| {
            var it = std.mem.splitScalar(u8, allowlist, ',');
            while (it.next()) |raw| {
                const allowed = std.mem.trim(u8, raw, " \t");
                if (allowed.len > 0 and std.mem.eql(u8, orig, allowed)) return true;
            }
            return false;
        }
        return std.mem.startsWith(u8, orig, "chrome-extension://");
    }
    if (opts.token) |tok| {
        if (tok.len == 0) return true;
        const auth = authorization orelse return false;
        const prefix = "Bearer ";
        if (!std.mem.startsWith(u8, auth, prefix)) return false;
        const presented = auth[prefix.len..];
        if (presented.len != tok.len) return false;
        var diff: u8 = 0;
        for (presented, tok) |a, b| diff |= a ^ b;
        return diff == 0;
    }
    return true;
}

pub const Hub = struct {
    allocator: std.mem.Allocator,
    options: Options,
    channels: std.StringHashMap(*Channel),
    clients: std.ArrayList(*HubClient) = .empty,
    subscribers: std.ArrayList(*Subscriber) = .empty,
    clients_start: usize = 0,
    subscribers_start: usize = 0,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Hub {
        const origin_copy: ?[]const u8 = if (options.origin) |o| try allocator.dupe(u8, o) else null;
        errdefer if (origin_copy) |o| allocator.free(o);
        const token_copy: ?[]const u8 = if (options.token) |t| try allocator.dupe(u8, t) else null;
        return .{
            .allocator = allocator,
            .options = .{ .origin = origin_copy, .token = token_copy },
            .channels = std.StringHashMap(*Channel).init(allocator),
        };
    }

    pub fn deinit(self: *Hub) void {
        for (self.clients.items) |c| c.deinit(self.allocator);
        self.clients.deinit(self.allocator);
        for (self.subscribers.items) |s| s.deinit(self.allocator);
        self.subscribers.deinit(self.allocator);
        var it = self.channels.valueIterator();
        while (it.next()) |ch| {
            ch.*.deinit(self.allocator);
            self.allocator.destroy(ch.*);
        }
        self.channels.deinit();
        if (self.options.origin) |o| self.allocator.free(o);
        if (self.options.token) |t| self.allocator.free(t);
    }

    pub fn handleHttp(self: *Hub, port: u16, req: *server_mod.Request, res: *server_mod.Response) !void {
        if (!isLoopbackHost(req.header("Host"), port)) {
            return res.send(403, "text/plain; charset=utf-8", "Forbidden host");
        }
        const channel = extractChannel(req.path) orelse {
            return res.send(400, "text/plain; charset=utf-8", "Invalid hub channel");
        };
        if (!isAuthorized(self.options, req.header("Origin"), req.header("Authorization"))) {
            log_mod.logger.warn("[hub] Rejected request to '{s}' (origin='{s}')", .{
                channel, req.header("Origin") orelse "(none)",
            });
            return res.send(403, "text/plain; charset=utf-8", "Forbidden");
        }

        if (std.mem.eql(u8, req.method, "GET")) {
            if (req.header("Upgrade")) |upg| {
                if (std.ascii.eqlIgnoreCase(upg, "websocket")) {
                    return self.upgradeClient(channel, req, res);
                }
            }
            const json_text = if (self.channels.get(channel)) |ch| ch.latest_json orelse "null" else "null";
            return res.send(200, "application/json; charset=utf-8", json_text);
        }

        if (std.mem.eql(u8, req.method, "POST") or std.mem.eql(u8, req.method, "PUT")) {
            if (req.body.len > max_payload_bytes) {
                return res.send(413, "text/plain; charset=utf-8", "Payload too large");
            }
            if (!(std.json.validate(self.allocator, req.body) catch false)) {
                return res.send(400, "text/plain; charset=utf-8", "Invalid JSON");
            }
            self.setValue(channel, req.body, true) catch |err| {
                if (err == error.TooManyChannels) {
                    return res.send(429, "text/plain; charset=utf-8", "Too many channels");
                }
                return err;
            };
            return res.send(200, "application/json; charset=utf-8", "{\"ok\":true}");
        }

        return res.send(405, "text/plain; charset=utf-8", "Method Not Allowed");
    }

    fn upgradeClient(self: *Hub, channel: []const u8, req: *server_mod.Request, res: *server_mod.Response) !void {
        if (self.clients.items.len >= max_clients) {
            return res.send(503, "text/plain; charset=utf-8", "Too many hub clients");
        }
        const key = req.header("Sec-WebSocket-Key") orelse {
            return res.send(400, "text/plain; charset=utf-8", "Missing Sec-WebSocket-Key");
        };
        const ch_copy = try self.allocator.dupe(u8, channel);
        errdefer self.allocator.free(ch_copy);
        const client = try self.allocator.create(HubClient);
        errdefer self.allocator.destroy(client);
        client.* = .{ .fd = res.fd, .channel = ch_copy };
        try self.clients.append(self.allocator, client);
        errdefer _ = self.clients.pop();

        var std_ws = try res.http.respondWebSocket(.{ .key = key });
        try std_ws.flush();
        res.sent = true;
        res.socket_released = true;

        platform.handle.setNonBlocking(res.fd);
        const leftover = std_ws.input.buffered();
        if (leftover.len > 0) {
            client.decoder.feed(self.allocator, leftover) catch {
                client.closed = true;
            };
        }
        log_mod.logger.debug("[hub] WebSocket connected on channel '{s}'", .{channel});
    }

    pub fn onSocketReleased(self: *Hub, fd: platform.Handle, pending: []const u8) bool {
        for (self.clients.items) |c| {
            if (c.fd == fd) {
                if (pending.len > 0) {
                    c.queueRaw(self.allocator, pending) catch {
                        c.closed = true;
                    };
                }
                self.processClientFrames(c);
                return true;
            }
        }
        return false;
    }

    pub fn setValue(self: *Hub, channel_name: []const u8, json_bytes: []const u8, broadcast_ws: bool) !void {
        const ch = try self.getOrCreateChannel(channel_name);
        const owned = try self.allocator.dupe(u8, json_bytes);
        if (ch.latest_json) |old| self.allocator.free(old);
        ch.latest_json = owned;
        ch.updated_at_ms = time_mod.milliTimestamp();
        self.notifySubscribers(channel_name, owned);
        if (broadcast_ws) _ = self.sendToClients(channel_name, owned);
    }

    pub fn sendToClients(self: *Hub, channel_name: []const u8, json_bytes: []const u8) usize {
        var sent: usize = 0;
        for (self.clients.items) |c| {
            if (c.closed or !std.mem.eql(u8, c.channel, channel_name)) continue;
            c.queueFrame(self.allocator, .text, json_bytes) catch {
                c.closed = true;
                continue;
            };
            sent += 1;
        }
        return sent;
    }

    pub fn clientCount(self: *const Hub, channel_name: []const u8) usize {
        var count: usize = 0;
        for (self.clients.items) |c| {
            if (!c.closed and std.mem.eql(u8, c.channel, channel_name)) count += 1;
        }
        return count;
    }

    pub fn subscriberCount(self: *const Hub, channel_name: []const u8) usize {
        var count: usize = 0;
        for (self.subscribers.items) |s| {
            if (!s.closed and std.mem.eql(u8, s.channel, channel_name)) count += 1;
        }
        return count;
    }

    pub fn addSubscriber(self: *Hub, fd: platform.Handle, channel_name: []const u8) !void {
        if (self.subscribers.items.len >= max_subscribers) return error.TooManySubscribers;
        platform.handle.setNonBlocking(fd);
        const ch_copy = try self.allocator.dupe(u8, channel_name);
        errdefer self.allocator.free(ch_copy);
        const sub = try self.allocator.create(Subscriber);
        errdefer self.allocator.destroy(sub);
        sub.* = .{ .fd = fd, .channel = ch_copy };
        try self.subscribers.append(self.allocator, sub);
    }

    fn getOrCreateChannel(self: *Hub, name: []const u8) !*Channel {
        if (self.channels.get(name)) |existing| return existing;
        if (self.channels.count() >= max_channels) return error.TooManyChannels;
        const ch = try self.allocator.create(Channel);
        errdefer self.allocator.destroy(ch);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        ch.* = .{ .name = name_copy };
        try self.channels.put(name_copy, ch);
        return ch;
    }

    fn notifySubscribers(self: *Hub, channel_name: []const u8, raw_json: []const u8) void {
        if (self.subscribers.items.len == 0) return;
        const EventParams = struct {
            channel: []const u8,
            value: message.Raw,
        };
        const EventLine = struct {
            method: []const u8 = "hub.event",
            params: EventParams,
        };
        const line = protocol.encodeLine(self.allocator, EventLine{
            .params = .{ .channel = channel_name, .value = .{ .text = raw_json } },
        }) catch return;
        defer self.allocator.free(line);

        for (self.subscribers.items) |sub| {
            if (sub.closed or !std.mem.eql(u8, sub.channel, channel_name)) continue;
            platform.handle.writeAll(sub.fd, line) catch {
                sub.closed = true;
            };
        }
    }

    pub fn sweep(self: *Hub) void {
        var i: usize = 0;
        while (i < self.clients.items.len) {
            if (self.clients.items[i].closed) {
                const c = self.clients.swapRemove(i);
                c.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
        var j: usize = 0;
        while (j < self.subscribers.items.len) {
            if (self.subscribers.items[j].closed) {
                const s = self.subscribers.swapRemove(j);
                s.deinit(self.allocator);
            } else {
                j += 1;
            }
        }
    }

    pub fn appendPollFds(self: *Hub, pollfds: *std.ArrayList(platform.event.PollFd)) !void {
        const POLL = platform.event.POLL;
        self.clients_start = pollfds.items.len;
        for (self.clients.items) |c| {
            var ev: i16 = POLL.IN;
            if (c.hasPendingWrite()) ev |= POLL.OUT;
            try pollfds.append(self.allocator, platform.event.pollFd(c.fd, ev));
        }
        self.subscribers_start = pollfds.items.len;
        for (self.subscribers.items) |s| {
            try pollfds.append(self.allocator, platform.event.pollFd(s.fd, POLL.IN));
        }
    }

    pub fn processReady(self: *Hub, pollfds: []const platform.event.PollFd) void {
        const POLL = platform.event.POLL;
        for (self.clients.items, 0..) |c, i| {
            const idx = self.clients_start + i;
            if (idx >= pollfds.len) break;
            const rev = pollfds[idx].revents;
            if (rev == 0) continue;
            if ((rev & (POLL.ERR | POLL.HUP | POLL.NVAL)) != 0) {
                if ((rev & POLL.IN) != 0) self.readClient(c);
                c.closed = true;
                continue;
            }
            if ((rev & POLL.IN) != 0) self.readClient(c);
            if ((rev & POLL.OUT) != 0) c.flushWritable();
        }
        for (self.subscribers.items, 0..) |s, i| {
            const idx = self.subscribers_start + i;
            if (idx >= pollfds.len) break;
            const rev = pollfds[idx].revents;
            if (rev == 0) continue;
            if ((rev & (POLL.ERR | POLL.HUP | POLL.NVAL)) != 0) {
                s.closed = true;
                continue;
            }
            if ((rev & POLL.IN) != 0) {
                var buf: [256]u8 = undefined;
                const n = platform.handle.read(s.fd, &buf) catch |err| {
                    if (err != error.WouldBlock) s.closed = true;
                    continue;
                };
                if (n == 0) s.closed = true;
            }
        }
    }

    fn readClient(self: *Hub, c: *HubClient) void {
        if (c.closed) return;
        var temp: [8192]u8 = undefined;
        while (true) {
            const n = platform.handle.read(c.fd, &temp) catch |err| {
                if (err == error.WouldBlock) break;
                c.closed = true;
                return;
            };
            if (n == 0) {
                c.closed = true;
                return;
            }
            c.decoder.feed(self.allocator, temp[0..@intCast(n)]) catch {
                c.closed = true;
                return;
            };
            self.processClientFrames(c);
            if (c.closed) return;
        }
    }

    fn processClientFrames(self: *Hub, c: *HubClient) void {
        while (!c.closed) {
            const msg = c.decoder.next(self.allocator) catch {
                c.closed = true;
                return;
            } orelse return;
            defer self.allocator.free(msg.data);
            switch (msg.opcode) {
                .text => {
                    if (msg.data.len > max_payload_bytes) {
                        c.closed = true;
                        return;
                    }
                    if (!(std.json.validate(self.allocator, msg.data) catch false)) continue;
                    self.setValue(c.channel, msg.data, false) catch {};
                },
                .ping => {
                    c.queueFrame(self.allocator, .pong, msg.data) catch {
                        c.closed = true;
                        return;
                    };
                },
                .connection_close => {
                    c.queueFrame(self.allocator, .connection_close, msg.data) catch {};
                    c.closed = true;
                    return;
                },
                else => {},
            }
        }
    }
};

/// The hub with its own loopback HTTP listener and event loop. The daemon
/// polls it alongside its own sockets on the same thread, so all hub state is
/// still touched by one thread only.
pub const Server = struct {
    allocator: std.mem.Allocator,
    hub: Hub,
    http_server: *server_mod.BridgeHttpServer,
    loop: *EventLoop,
    /// The port actually bound (the preferred one unless it was taken).
    port: u16,
    listen_idx: usize = 0,
    wake_idx: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, preferred_port: u16, options: Options) !*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);

        var hub = try Hub.init(allocator, options);
        errdefer hub.deinit();

        const http_server = try server_mod.BridgeHttpServer.init(allocator, io, .{
            .port = preferred_port,
            .origin = "http://localhost:0",
            .assets = .{ .disk = "." },
        });
        errdefer http_server.deinit();
        if (preferred_port != 0 and http_server.port != preferred_port) {
            log_mod.logger.warn("[hub] Port {d} is taken; the hub listens on {d}. Clients that expect {d} will not connect.", .{ preferred_port, http_server.port, preferred_port });
        }

        const loop = try EventLoop.init(allocator, io, http_server, null);
        errdefer loop.stopAndDestroy();

        self.* = .{
            .allocator = allocator,
            .hub = hub,
            .http_server = http_server,
            .loop = loop,
            .port = http_server.port,
        };
        loop.released_extra_ctx = self;
        loop.released_extra_fn = onSocketReleasedHook;

        try http_server.use(self, routerMiddleware);
        const origin = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.port});
        defer allocator.free(origin);
        try http_server.setOrigin(origin);
        return self;
    }

    pub fn deinit(self: *Server) void {
        // The loop first: it owns the HTTP connections that may still hold hub sockets.
        self.loop.stopAndDestroy();
        self.hub.deinit();
        self.http_server.deinit();
        self.allocator.destroy(self);
    }

    fn routerMiddleware(
        ctx: ?*anyopaque,
        req: *server_mod.Request,
        res: *server_mod.Response,
        next: *const server_mod.Next,
    ) anyerror!void {
        _ = next;
        const self: *Server = @ptrCast(@alignCast(ctx.?));
        if (std.mem.startsWith(u8, req.path, path_prefix)) {
            return self.hub.handleHttp(self.port, req, res);
        }
        return res.send(404, "text/plain; charset=utf-8", "Not Found");
    }

    fn onSocketReleasedHook(ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void {
        const self: *Server = @ptrCast(@alignCast(ctx orelse return));
        _ = self.hub.onSocketReleased(fd, pending);
    }

    pub fn sweep(self: *Server) void {
        self.hub.sweep();
        self.loop.sweep();
    }

    pub fn appendPollFds(self: *Server, pollfds: *std.ArrayList(platform.event.PollFd)) !void {
        const POLL = platform.event.POLL;
        self.listen_idx = pollfds.items.len;
        try pollfds.append(self.allocator, platform.event.pollFd(self.loop.engine.listenHandle(), POLL.IN));
        self.wake_idx = pollfds.items.len;
        try pollfds.append(self.allocator, platform.event.pollFd(self.loop.wake.pollHandle(), POLL.IN));
        try self.loop.appendPollFds(pollfds);
        try self.hub.appendPollFds(pollfds);
    }

    pub fn processReady(self: *Server, pollfds: []const platform.event.PollFd) void {
        const POLL = platform.event.POLL;
        if (self.wake_idx < pollfds.len and (pollfds[self.wake_idx].revents & POLL.IN) != 0) {
            self.loop.drainWake();
        }
        const accept_ready = self.listen_idx < pollfds.len and (pollfds[self.listen_idx].revents & POLL.IN) != 0;
        self.loop.processReady(pollfds, accept_ready);
        self.hub.processReady(pollfds);
    }
};
