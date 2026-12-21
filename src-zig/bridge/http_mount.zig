//! Mounts a `BridgeServer` onto an `HTTPServer` as a regular middleware.
//!
//! The HTTP server knows nothing about the bridge. This module wires them
//! together through the server's generic hooks:
//!   * a middleware (`"bridge"`) serving the WebSocket upgrade, blob downloads
//!     and the JS shim,
//!   * `setHtmlInjection` so served HTML pulls in the shim and bridge token,
//!   * `setCsp` so the bridge's CSP permission applies to every response,
//!   * `on_stop` / `on_deinit` so connections close and memory is released.

const std = @import("std");
const bridge_mod = @import("bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const http = @import("../server/http_server.zig");
const HTTPServer = http.HTTPServer;
const Request = http.Request;
const Response = http.Response;
const Next = http.Next;
const WebSocket = @import("../net/websocket.zig").WebSocket;
const js_api = @import("../browser/js_api.zig");
const compress_mod = @import("../util/compress.zig");
const log_mod = @import("../util/log.zig");
const sync = @import("../util/sync.zig");

const shim_paths = [_][]const u8{ "/_aerogel/aerogel.js", "/_aerogel/shim.js" };

pub const BridgeMount = struct {
    allocator: std.mem.Allocator,
    server: *HTTPServer,
    bridge: *BridgeServer,

    /// Guards the shim cache below. Requests build it lazily on first use.
    lock: sync.Mutex = .{},
    shim_js: ?[]u8 = null,
    shim_js_gz: ?[]u8 = null,
    /// The origin/port the cached shim was built for. The cache is rebuilt if
    /// the server's origin changes (`HTTPServer.setOrigin`, only legal before
    /// `run()` starts worker threads), so a stale origin is never served.
    shim_origin: ?[]u8 = null,
    shim_port: u16 = 0,

    const Shim = struct { js: []const u8, gz: ?[]const u8 };

    /// Return the cached shim, building it if missing or built for an older
    /// origin. The returned slices stay valid until the origin changes, which
    /// cannot happen once the server is running.
    fn shim(self: *BridgeMount) !Shim {
        self.lock.lock();
        defer self.lock.unlock();

        const server = self.server;
        if (self.shim_js) |js| {
            if (self.shim_port == server.port and std.mem.eql(u8, self.shim_origin.?, server.origin)) {
                return .{ .js = js, .gz = self.shim_js_gz };
            }
        }
        self.clearShim();

        var url_buf: [128]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "ws://localhost:{d}{s}", .{ server.port, bridge_mod.WsPath }) catch "";
        const js = try js_api.buildJSApiSource(self.allocator, url, server.origin, null);
        errdefer self.allocator.free(js);
        const origin = try self.allocator.dupe(u8, server.origin);

        self.shim_js = js;
        self.shim_origin = origin;
        self.shim_port = server.port;
        if (js.len > 256) self.shim_js_gz = compress_mod.tryCompressGzip(self.allocator, js);
        return .{ .js = js, .gz = self.shim_js_gz };
    }

    fn clearShim(self: *BridgeMount) void {
        if (self.shim_js) |s| self.allocator.free(s);
        if (self.shim_js_gz) |gz| self.allocator.free(gz);
        if (self.shim_origin) |o| self.allocator.free(o);
        self.shim_js = null;
        self.shim_js_gz = null;
        self.shim_origin = null;
    }

    fn onStop(ctx: ?*anyopaque) void {
        const self: *BridgeMount = @ptrCast(@alignCast(ctx.?));
        // Close active bridge WebSockets so their worker loops terminate.
        self.bridge.closeAllConnections();
    }

    fn onDeinit(ctx: ?*anyopaque) void {
        const self: *BridgeMount = @ptrCast(@alignCast(ctx.?));
        self.clearShim();
        self.allocator.destroy(self);
    }

    fn isShimPath(path: []const u8) bool {
        inline for (shim_paths) |p| {
            if (std.mem.eql(u8, path, p)) return true;
        }
        return false;
    }

    fn originAllowed(self: *const BridgeMount, origin_val: ?[]const u8) bool {
        const br = self.bridge;
        if (br.permissions.strictOrigin) {
            const orig = origin_val orelse {
                log_mod.logger.warn("Rejected bridge connection: missing Origin header", .{});
                return false;
            };
            const localhost = "http://localhost:";
            const loopback = "http://127.0.0.1:";
            const match = std.ascii.eqlIgnoreCase(orig, br.origin) or
                (std.mem.startsWith(u8, br.origin, localhost) and std.mem.startsWith(u8, orig, loopback) and
                    std.mem.eql(u8, br.origin[localhost.len..], orig[loopback.len..])) or
                (std.mem.startsWith(u8, br.origin, loopback) and std.mem.startsWith(u8, orig, localhost) and
                    std.mem.eql(u8, br.origin[loopback.len..], orig[localhost.len..]));
            if (!match) {
                log_mod.logger.warn("Rejected bridge connection from disallowed origin '{s}' (expected '{s}')", .{ orig, br.origin });
            }
            return match;
        }
        if (origin_val) |orig| {
            if (!std.mem.eql(u8, orig, "null") and !std.ascii.eqlIgnoreCase(orig, br.origin)) {
                log_mod.logger.warn("Rejected bridge connection from origin {s}", .{orig});
                return false;
            }
        }
        return true;
    }

    fn handleWs(self: *BridgeMount, req: *Request, res: *Response) !void {
        const sec_key = switch (res.http.upgradeRequested()) {
            .websocket => |key_opt| key_opt orelse {
                log_mod.logger.debug("[HTTP] 400 Bad Request: Missing Sec-WebSocket-Key on {s}", .{req.raw_url});
                try res.send(400, "text/plain; charset=utf-8", "Bad Request");
                return;
            },
            else => {
                log_mod.logger.debug("[HTTP] 400 Bad Request: Invalid WebSocket upgrade on {s}", .{req.raw_url});
                try res.send(400, "text/plain; charset=utf-8", "Bad Request");
                return;
            },
        };

        if (!self.originAllowed(req.header("Origin"))) {
            try res.send(403, "text/plain; charset=utf-8", "Forbidden");
            return;
        }

        log_mod.logger.debug("[HTTP] 101 Switching Protocols: WebSocket connected on {s}", .{req.raw_url});
        var std_ws = try res.http.respondWebSocket(.{ .key = sec_key });
        try std_ws.flush();
        res.sent = true;
        res.socket_released = true;

        const leftover = std_ws.input.buffered();
        var ws = WebSocket.fromUpgraded(self.server.io, res.sock, leftover);
        defer ws.close();
        try self.bridge.handleWebSocketConnection(&ws);
    }

    fn handleShim(self: *BridgeMount, req: *Request, res: *Response) !void {
        const s = try self.shim();
        if (req.acceptsGzip()) {
            if (s.gz) |gz| {
                log_mod.logger.debug("[HTTP] 200 OK: {s} -> cached bridge shim gzip ({d} bytes)", .{ req.raw_url, gz.len });
                try self.server.sendWithSecurityHeaders(res, "application/javascript", gz, "gzip");
                return;
            }
        }
        log_mod.logger.debug("[HTTP] 200 OK: {s} -> cached bridge shim ({d} bytes)", .{ req.raw_url, s.js.len });
        try self.server.sendWithSecurityHeaders(res, "application/javascript", s.js, null);
    }

    fn middleware(ctx: ?*anyopaque, req: *Request, res: *Response, next: *const Next) anyerror!void {
        const self: *BridgeMount = @ptrCast(@alignCast(ctx.?));

        const is_ws = std.mem.eql(u8, req.path, bridge_mod.WsPath);
        const is_blob = std.mem.startsWith(u8, req.path, bridge_mod.BlobPathPrefix);
        const is_shim = isShimPath(req.path);
        if (!is_ws and !is_blob and !is_shim) return next.run();

        if (!std.mem.eql(u8, req.method, "GET")) {
            log_mod.logger.debug("[HTTP] 405 Method Not Allowed: {s} {s}", .{ req.method, req.raw_url });
            try res.send(405, "text/plain; charset=utf-8", "Method Not Allowed");
            return;
        }

        if (is_ws) return self.handleWs(req, res);
        if (is_blob) {
            const id_str = req.path[bridge_mod.BlobPathPrefix.len..];
            log_mod.logger.debug("[HTTP] 200 OK: Blob {s}", .{req.raw_url});
            return self.bridge.serveBlob(res, id_str, req.acceptsGzip());
        }
        return self.handleShim(req, res);
    }
};

/// Attach `bridge` to `server`. Registers the `"bridge"` middleware at the
/// current end of the middleware list, so call this before
/// `server.addDefaultMiddleware()` to have bridge routes win over static files.
/// The mount is owned by the server and freed in `server.deinit()`.
pub fn mount(allocator: std.mem.Allocator, server: *HTTPServer, bridge: *BridgeServer) !void {
    const self = try allocator.create(BridgeMount);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator, .server = server, .bridge = bridge };

    var tag_buf: [256]u8 = undefined;
    const tag = try std.fmt.bufPrint(
        &tag_buf,
        "<meta name=\"aerogel-bridge-token\" content=\"{s}\"><script src=\"/_aerogel/aerogel.js\"></script>",
        .{bridge.secret},
    );
    try server.setHtmlInjection(tag);
    try server.setCsp(bridge.permissions.csp);

    try server.add(.{
        .name = "bridge",
        .ctx = self,
        .handler = BridgeMount.middleware,
        .on_stop = BridgeMount.onStop,
        .on_deinit = BridgeMount.onDeinit,
    });
}

test "bridge mount: registers middleware and injects token into HTML" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br = try BridgeServer.init(alloc, io, null, "http://localhost:8080", null);
    defer br.deinit();

    var srv = try HTTPServer.init(alloc, io, 0, "http://localhost:8080", .{ .disk = "." }, null, null);
    defer srv.deinit();

    try mount(alloc, srv, br);
    try srv.addDefaultMiddleware();
    try std.testing.expectEqual(@as(usize, 2), srv.middlewares.items.len);
    try std.testing.expectEqualStrings("bridge", srv.middlewares.items[0].name);
    try std.testing.expectEqualStrings("file_server", srv.middlewares.items[1].name);

    const injected = try srv.injectShim("<!DOCTYPE html><html><head><title>T</title></head><body></body></html>");
    defer alloc.free(injected);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<meta name=\"aerogel-bridge-token\" content=\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<script src=\"/_aerogel/aerogel.js\"></script>") != null);
}
