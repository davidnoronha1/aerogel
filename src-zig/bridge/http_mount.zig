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
const platform = @import("../platform/platform.zig");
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
const files_mod = @import("../files/grants.zig");
const log_mod = @import("../util/log.zig");
const sync = @import("../util/sync.zig");

const shim_paths = [_][]const u8{ "/_aerogel/aerogel.js", "/_aerogel/shim.js" };

pub const BridgeMount = struct {
    allocator: std.mem.Allocator,
    server: *HTTPServer,
    bridge: *BridgeServer,

    exact_origin: bool = false,
    ws_upgrade_ctx: ?*anyopaque = null,
    ws_upgrade_cb: ?WsUpgradeCallback = null,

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

        var url_buf: [256]u8 = undefined;
        const url = blk: {
            if (std.mem.startsWith(u8, server.origin, "https://")) {
                break :blk std.fmt.bufPrint(&url_buf, "wss://{s}{s}", .{ server.origin["https://".len..], bridge_mod.WsPath }) catch "";
            }
            if (std.mem.startsWith(u8, server.origin, "http://")) {
                break :blk std.fmt.bufPrint(&url_buf, "ws://{s}{s}", .{ server.origin["http://".len..], bridge_mod.WsPath }) catch "";
            }
            break :blk std.fmt.bufPrint(&url_buf, "ws://localhost:{d}{s}", .{ server.port, bridge_mod.WsPath }) catch "";
        };
        // The served script is fetchable by any local process on the port, so
        // it carries no launch args (file grant tokens and paths), just like
        // the bridge secret above. A page gets its `launchArgs` from the
        // CDP-injected copy, which runs first and makes this script a no-op
        // (see the guard in js_api.zig). Without CDP injection, `launchArgs`
        // is null.
        const js = try js_api.buildJSApiSourceWithLaunch(self.allocator, url, server.origin, null, null);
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
            const match = if (self.exact_origin)
                std.ascii.eqlIgnoreCase(orig, br.origin)
            else
                std.ascii.eqlIgnoreCase(orig, br.origin) or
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
        if (self.ws_upgrade_cb) |cb| {
            cb(self.ws_upgrade_ctx, self.bridge, res.sock.stream.socket.handle, leftover);
            return;
        }
        var ws = try WebSocket.fromUpgraded(self.server.allocator, self.server.io, res.sock, leftover);
        defer ws.deinit();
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
        const is_file = std.mem.startsWith(u8, req.path, files_mod.FilePathPrefix);
        const is_shim = isShimPath(req.path);
        if (!is_ws and !is_blob and !is_file and !is_shim) return next.run();

        if (is_file) {
            const fg = self.bridge.files orelse {
                try res.send(404, "text/plain; charset=utf-8", "Not Found");
                return;
            };
            const token = req.path[files_mod.FilePathPrefix.len..];
            return fg.handleRequest(req, res, token, self.bridge.origin, self.bridge.permissions.strictOrigin);
        }

        if (!std.mem.eql(u8, req.method, "GET")) {
            log_mod.logger.debug("[HTTP] 405 Method Not Allowed: {s} {s}", .{ req.method, req.raw_url });
            try res.send(405, "text/plain; charset=utf-8", "Method Not Allowed");
            return;
        }

        if (is_ws) return self.handleWs(req, res);
        if (is_blob) {
            const id_str = req.path[bridge_mod.BlobPathPrefix.len..];
            log_mod.logger.debug("[HTTP] 200 OK: Blob {s}", .{req.raw_url});
            return self.bridge.blobs.serve(res, id_str, req.acceptsGzip());
        }
        return self.handleShim(req, res);
    }
};

pub const WsUpgradeCallback = *const fn (
    ctx: ?*anyopaque,
    bridge: *BridgeServer,
    fd: platform.Handle,
    leftover: []const u8,
) void;

pub const MountOptions = struct {
    /// Require an exact (case-insensitive) Origin match without aliasing
    /// `localhost` <-> `127.0.0.1`. Used by daemon mode for strict per-app isolation.
    exact_origin: bool = false,
    /// When set, upgraded WebSocket sockets are handed off to this callback
    /// instead of blocking the calling thread (used by the daemon event loop).
    ws_upgrade_ctx: ?*anyopaque = null,
    ws_upgrade_cb: ?WsUpgradeCallback = null,
};

/// Attach `bridge` to `server`. Registers the `"bridge"` middleware at the
/// current end of the middleware list, so call this before
/// `server.addDefaultMiddleware()` to have bridge routes win over static files.
/// The mount is owned by the server and freed in `server.deinit()`.
pub fn mount(allocator: std.mem.Allocator, server: *HTTPServer, bridge: *BridgeServer) !void {
    return mountWithOptions(allocator, server, bridge, .{});
}

pub fn mountWithOptions(allocator: std.mem.Allocator, server: *HTTPServer, bridge: *BridgeServer, options: MountOptions) !void {
    const self = try allocator.create(BridgeMount);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .server = server,
        .bridge = bridge,
        .exact_origin = options.exact_origin,
        .ws_upgrade_ctx = options.ws_upgrade_ctx,
        .ws_upgrade_cb = options.ws_upgrade_cb,
    };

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

fn httpTestExchange(alloc: std.mem.Allocator, io: std.Io, port: u16, raw_req: []const u8) ![]u8 {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    // The reply is read until EOF, so ask for the connection to be closed.
    const line_end = std.mem.indexOf(u8, raw_req, "\r\n").? + 2;
    try writer.interface.writeAll(raw_req[0..line_end]);
    try writer.interface.writeAll("Connection: close\r\n");
    try writer.interface.writeAll(raw_req[line_end..]);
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
    return try out.toOwnedSlice(alloc);
}

fn extractHeaderVal(resp: []const u8, name: []const u8) ?[]const u8 {
    const hdr_end = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse resp.len;
    var lines = std.mem.splitSequence(u8, resp[0..hdr_end], "\r\n");
    _ = lines.next(); // status line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn responseBody(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

test "file capability HTTP integration: 200/206/416/304/412/409/404/403, PUT, append, 1GiB sparse" {
    try fileCapabilityScenario(false);
}

test "file capability HTTP integration on the daemon's non-blocking event loop" {
    try fileCapabilityScenario(true);
}

/// The same requests and expectations against standalone mode's blocking
/// server and against the daemon's event loop (`daemon/http_conn.zig`).
fn fileCapabilityScenario(comptime via_event_loop: bool) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const pfs = platform.fs;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);

    // 1. Regular text file (compressible extension to prove endpoint never compresses).
    const initial = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = initial });
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "sample.txt" });
    defer alloc.free(file_abs);
    const file_z = try alloc.dupeSentinel(u8, file_abs, 0);
    defer alloc.free(file_z);
    try pfs.chmod(file_z.ptr, 0o640);

    // 2. 1 GiB sparse file with a marker at 500 MiB.
    const sparse_abs = try std.fs.path.join(alloc, &.{ dir_abs, "huge.bin" });
    defer alloc.free(sparse_abs);
    const sparse_z = try alloc.dupeSentinel(u8, sparse_abs, 0);
    defer alloc.free(sparse_z);
    const one_gib: u64 = 1024 * 1024 * 1024;
    const marker_off: u64 = 500 * 1024 * 1024;
    const marker = "SPARSE_MARKER_42";
    {
        var sf = try tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer sf.close(io);
        try sf.setLength(io, one_gib);
        try sf.writePositionalAll(io, marker, marker_off);
    }

    const fg = try files_mod.FileGrants.init(alloc, io);
    defer fg.deinit();
    const rw_tok = try fg.grant(file_abs, .{ .read = true, .write = true });
    const ro_tok = try fg.grant(file_abs, .{ .read = true, .write = false });
    const sp_tok = try fg.grant(sparse_abs, .{ .read = true, .write = false });

    const br = try BridgeServer.init(alloc, io, null, "http://localhost:8080", null);
    defer br.deinit();
    br.files = fg;

    var srv = try HTTPServer.init(alloc, io, 0, "http://localhost:8080", .{ .disk = dir_abs }, null, null);
    defer srv.deinit();
    try mount(alloc, srv, br);
    try srv.addDefaultMiddleware();
    // Rewrite origin to actual ephemeral port.
    var orig_buf: [64]u8 = undefined;
    const orig = try std.fmt.bufPrint(&orig_buf, "http://localhost:{d}", .{srv.port});
    try br.setOrigin(orig);
    try srv.setOrigin(orig);

    const http_conn = @import("../daemon/http_conn.zig");
    const ThreadCtx = struct {
        fn run(s: *HTTPServer) void {
            s.run() catch {};
        }
    };
    const loop: ?*http_conn.TestLoop = if (via_event_loop) try http_conn.TestLoop.start(alloc, io, srv) else null;
    defer if (loop) |l| l.stopAndDestroy();
    if (loop) |l| try l.run();
    var srv_future: ?std.Io.Future(void) = if (via_event_loop) null else try io.concurrent(ThreadCtx.run, .{srv});
    defer if (srv_future) |*f| {
        srv.stop();
        _ = f.await(io);
    };

    // 404 unknown token & traversal
    {
        const r = try httpTestExchange(alloc, io, srv.port, "GET /_aerogel/file/00000000000000000000000000000000 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        const r = try httpTestExchange(alloc, io, srv.port, "GET /_aerogel/file/../etc/passwd HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }

    // 403 disallowed Origin
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://evil.example\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 "));
    }

    // OPTIONS preflight for allowed Origin
    {
        const req = try std.fmt.allocPrint(alloc, "OPTIONS /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: {s}\r\n\r\n", .{ rw_tok, orig });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 204 "));
        try std.testing.expectEqualStrings(orig, extractHeaderVal(r, "Access-Control-Allow-Origin").?);
    }

    // 200 full GET (even with Accept-Encoding: gzip -> never compressed!)
    var etag1_owned: []u8 = undefined;
    defer alloc.free(etag1_owned);
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept-Encoding: gzip\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expect(extractHeaderVal(r, "Content-Encoding") == null);
        try std.testing.expectEqualStrings("bytes", extractHeaderVal(r, "Accept-Ranges").?);
        try std.testing.expectEqualStrings("no-store", extractHeaderVal(r, "Cache-Control").?);
        try std.testing.expectEqualStrings(initial, responseBody(r));
        etag1_owned = try alloc.dupe(u8, extractHeaderVal(r, "ETag").?);
    }

    // 304 If-None-Match
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: {s}\r\n\r\n", .{ rw_tok, etag1_owned });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 304 "));
    }

    // 206 partial range + If-Range match
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=10-19\r\nIf-Range: {s}\r\n\r\n", .{ rw_tok, etag1_owned });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 206 "));
        try std.testing.expectEqualStrings("bytes 10-19/62", extractHeaderVal(r, "Content-Range").?);
        try std.testing.expectEqualStrings("ABCDEFGHIJ", responseBody(r));
    }

    // If-Range mismatch -> 200 full
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=10-19\r\nIf-Range: \"stale\"\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings(initial, responseBody(r));
    }

    // 416 unsatisfiable
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=999-1000\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 416 "));
        try std.testing.expectEqualStrings("bytes */62", extractHeaderVal(r, "Content-Range").?);
    }

    // 403 PUT on read-only grant
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\nIf-Match: {s}\r\n\r\nabc", .{ ro_tok, etag1_owned });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 "));
    }

    // 412 PUT without If-Match
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\n\r\nabc", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 412 "));
    }

    // 200 PUT full atomic save (preserving 0o640 mode)
    const replaced = "BASE_PREFIX_0123456789";
    var etag2_owned: []u8 = undefined;
    defer alloc.free(etag2_owned);
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-Match: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ rw_tok, etag1_owned, replaced.len, replaced });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        etag2_owned = try alloc.dupe(u8, extractHeaderVal(r, "ETag").?);

        const st = try pfs.stat(file_z.ptr);
        try std.testing.expectEqual(@as(u32, 0o640), st.mode);
    }

    // 409 append PUT with wrong SHA-256
    {
        const bad_sha = "0000000000000000000000000000000000000000000000000000000000000000";
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-Match: {s}\r\nX-Aerogel-Base-Length: 12\r\nX-Aerogel-Base-Sha256: {s}\r\nContent-Length: 4\r\n\r\n_END", .{ rw_tok, etag2_owned, bad_sha });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 409 "));
    }

    // 200 append PUT with matching SHA-256 (copy_file_range prefix + new tail)
    {
        var dig: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(replaced[0..12], &dig, .{});
        const good_sha = std.fmt.bytesToHex(dig, .lower);
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-Match: {s}\r\nX-Aerogel-Base-Length: 12\r\nX-Aerogel-Base-Sha256: {s}\r\nContent-Length: 7\r\n\r\n_APPEND", .{ rw_tok, etag2_owned, good_sha });
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        const disk = try tmp.dir.readFileAlloc(io, "sample.txt", alloc, .limited(1024));
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("BASE_PREFIX__APPEND", disk);
    }

    // 412 GET after external modification
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "EXTERNALLY_MODIFIED" });
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 412 "));
    }

    // 1 GiB sparse file HEAD + deep range read (bounded memory!)
    {
        const hreq = try std.fmt.allocPrint(alloc, "HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{sp_tok});
        defer alloc.free(hreq);
        const hr = try httpTestExchange(alloc, io, srv.port, hreq);
        defer alloc.free(hr);
        try std.testing.expect(std.mem.startsWith(u8, hr, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("1073741824", extractHeaderVal(hr, "Content-Length").?);
        try std.testing.expectEqual(@as(usize, 0), responseBody(hr).len);

        const rreq = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes={d}-{d}\r\n\r\n", .{ sp_tok, marker_off, marker_off + marker.len - 1 });
        defer alloc.free(rreq);
        const rr = try httpTestExchange(alloc, io, srv.port, rreq);
        defer alloc.free(rr);
        try std.testing.expect(std.mem.startsWith(u8, rr, "HTTP/1.1 206 "));
        try std.testing.expectEqualStrings(marker, responseBody(rr));
    }

    // Revoke -> 404
    try std.testing.expect(fg.revoke(&rw_tok));
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try httpTestExchange(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
}

/// Serve the bridge shim over HTTP with a file grant in the launch args.
/// Returns the mounted server's pieces the caller needs; the caller owns the
/// server thread (`run`) and must stop it.
const LaunchFixture = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    dir_abs: [:0]u8,
    file_abs: []u8,
    token: []u8,
    launch_json: []u8,
    fg: *files_mod.FileGrants,
    br: *BridgeServer,
    srv: *HTTPServer,

    fn init(alloc: std.mem.Allocator, io: std.Io) !LaunchFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        errdefer alloc.free(dir_abs);
        try tmp.dir.writeFile(io, .{ .sub_path = "secret-notes.txt", .data = "hello" });
        const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "secret-notes.txt" });
        errdefer alloc.free(file_abs);

        const fg = try files_mod.FileGrants.init(alloc, io);
        errdefer fg.deinit();
        const tok = try fg.grant(file_abs, .{ .read = true, .write = true });
        const token = try std.fmt.allocPrint(alloc, "{s}", .{tok});
        errdefer alloc.free(token);
        const launch_json = try std.fmt.allocPrint(
            alloc,
            "{{\"launchId\":1,\"argv\":[],\"files\":[{{\"path\":\"{s}\",\"token\":\"{s}\",\"etag\":\"e\",\"size\":5,\"mtimeMs\":0,\"mode\":384,\"read\":true,\"write\":true}}]}}",
            .{ file_abs, token },
        );
        errdefer alloc.free(launch_json);

        const br = try BridgeServer.init(alloc, io, null, "http://localhost:8080", null);
        errdefer br.deinit();
        br.files = fg;
        br.launch_args_json = launch_json;

        const srv = try HTTPServer.init(alloc, io, 0, "http://localhost:8080", .{ .disk = dir_abs }, null, null);
        errdefer srv.deinit();
        try mount(alloc, srv, br);
        try srv.addDefaultMiddleware();
        var orig_buf: [64]u8 = undefined;
        const orig = try std.fmt.bufPrint(&orig_buf, "http://127.0.0.1:{d}", .{srv.port});
        try br.setOrigin(orig);
        try srv.setOrigin(orig);

        return .{
            .alloc = alloc,
            .io = io,
            .tmp = tmp,
            .dir_abs = dir_abs,
            .file_abs = file_abs,
            .token = token,
            .launch_json = launch_json,
            .fg = fg,
            .br = br,
            .srv = srv,
        };
    }

    fn deinit(self: *LaunchFixture) void {
        self.srv.deinit();
        self.br.deinit();
        self.fg.deinit();
        self.alloc.free(self.launch_json);
        self.alloc.free(self.token);
        self.alloc.free(self.file_abs);
        self.alloc.free(self.dir_abs);
        self.tmp.cleanup();
    }

    fn origin(self: *const LaunchFixture, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.srv.port});
    }
};

const ServerRunner = struct {
    fn run(s: *HTTPServer) void {
        s.run() catch {};
    }
};

test "served bridge shim carries no launch args, tokens or paths" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try LaunchFixture.init(alloc, io);
    defer fx.deinit();
    const srv = fx.srv;

    var future = try io.concurrent(ServerRunner.run, .{srv});
    defer {
        srv.stop();
        _ = future.await(io);
    }

    // The launch really carries the grant, so the absence below is meaningful.
    try std.testing.expect(std.mem.indexOf(u8, fx.br.launch_args_json.?, fx.token) != null);
    try std.testing.expect(std.mem.indexOf(u8, fx.br.launch_args_json.?, fx.file_abs) != null);

    const req = "GET /_aerogel/aerogel.js HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const r = try httpTestExchange(alloc, io, srv.port, req);
    defer alloc.free(r);
    try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
    const body = responseBody(r);
    try std.testing.expect(std.mem.indexOf(u8, body, "launchArgs:null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.token) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.file_abs) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "secret-notes.txt") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"files\"") == null);

    // The same holds for the gzip-encoded copy.
    const greq = "GET /_aerogel/aerogel.js HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept-Encoding: gzip\r\n\r\n";
    const gr = try httpTestExchange(alloc, io, srv.port, greq);
    defer alloc.free(gr);
    try std.testing.expectEqualStrings("gzip", extractHeaderVal(gr, "Content-Encoding").?);
}

test "launchArgs from the CDP-injected shim survive the served shim loading (headless Chromium)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try LaunchFixture.init(alloc, io);
    defer fx.deinit();
    const srv = fx.srv;

    var future = try io.concurrent(ServerRunner.run, .{srv});
    defer {
        srv.stop();
        _ = future.await(io);
    }

    var origin_buf: [64]u8 = undefined;
    const origin = try fx.origin(&origin_buf);
    const ws_url = try std.fmt.allocPrint(alloc, "ws://127.0.0.1:{d}{s}", .{ srv.port, bridge_mod.WsPath });
    defer alloc.free(ws_url);

    // What browser/launch.zig injects through CDP before any page script runs.
    const injected = try js_api.buildJSApiSourceWithLaunch(alloc, ws_url, origin, null, fx.launch_json);
    defer alloc.free(injected);

    // The page: a placeholder, the injected shim, then the served shim as a
    // real <script src>. `onload` records that the served script loaded, so a
    // pass cannot come from the served script simply failing to load.
    const page = try std.fmt.allocPrint(alloc,
        \\<!DOCTYPE html><html><head><meta charset="utf-8"></head><body>
        \\<pre id="out" data-loaded="0"></pre>
        \\<script>{s}</script>
        \\<script src="{s}/_aerogel/aerogel.js" onload="document.getElementById('out').setAttribute('data-loaded','1')"></script>
        \\<script>document.getElementById('out').textContent = JSON.stringify(window.aerogel && window.aerogel.launchArgs);</script>
        \\</body></html>
    , .{ injected, origin });
    defer alloc.free(page);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "page.html", .data = page });
    const page_url = try std.fmt.allocPrint(alloc, "file://{s}/page.html", .{fx.dir_abs});
    defer alloc.free(page_url);
    const profile = try std.fmt.allocPrint(alloc, "--user-data-dir={s}/profile", .{fx.dir_abs});
    defer alloc.free(profile);

    // Headless only: nothing is shown on the user's screen. Skipped when no
    // Chromium is installed.
    const result = std.process.run(alloc, io, .{
        .argv = &.{ "chromium", "--headless=new", "--disable-gpu", "--no-first-run", "--disable-extensions", "--virtual-time-budget=2000", profile, "--dump-dom", page_url },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    const dom = result.stdout;
    if (std.mem.indexOf(u8, dom, "data-loaded=\"1\"") == null) {
        std.debug.print("chromium stderr:\n{s}\n", .{result.stderr});
        return error.TestUnexpectedResult;
    }
    // The launch args the page reads are the injected ones, token and path included.
    try std.testing.expect(std.mem.indexOf(u8, dom, fx.token) != null);
    try std.testing.expect(std.mem.indexOf(u8, dom, fx.file_abs) != null);
    try std.testing.expect(std.mem.indexOf(u8, dom, "\"files\":[{") != null);
}
