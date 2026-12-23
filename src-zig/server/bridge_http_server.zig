//! One app's HTTP server: its pages and files, the bridge its pages talk to
//! (WebSocket, blobs, file grants and the JS shim), and any middleware the host
//! adds. Without a bridge it is a plain file server.

const std = @import("std");
const package_mod = @import("../packager/package.zig");
const PackageReader = package_mod.PackageReader;
const mime = @import("../util/mime.zig");
const socket_mod = @import("../net/socket.zig");
const Socket = socket_mod.Socket;
const Listener = socket_mod.Listener;
const log_mod = @import("../util/log.zig");
const compress_mod = @import("../util/compress.zig");
const platform = @import("../platform/platform.zig");
const files_mod = @import("../files/grants.zig");
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const WebSocket = @import("../net/websocket.zig").WebSocket;
const js_api = @import("../browser/js_api.zig");

const arena_retain_limit: usize = 32 * 1024;
const upload_chunk_bytes: usize = 256 * 1024;
const gzip_cache_max_bytes: usize = 4 * 1024 * 1024;
const gzip_cache_max_entry_bytes: usize = 2 * 1024 * 1024;

const GzipCacheEntry = struct {
    mtime_ns: i96,
    orig_size: u64,
    gz: []u8,
};

pub const AssetSource = union(enum) {
    disk: []const u8,
    package: *PackageReader,
};

/// Takes over upgraded WebSockets, so that they do not block the calling thread.
pub const WsHandoff = struct {
    ctx: ?*anyopaque,
    callback: *const fn (ctx: ?*anyopaque, bridge: *BridgeServer, fd: platform.Handle, leftover: []const u8) void,
};

pub const Options = struct {
    /// Preferred port, or the host's port if `listen` is false.
    port: u16 = 0,
    origin: []const u8,
    assets: AssetSource,
    working_dir: ?[]const u8 = null,
    allowed_paths: ?[]const []const u8 = null,
    /// False if the host listens and passes requests to `dispatch` (daemon apps).
    listen: bool = true,
    /// Borrowed; must outlive the server.
    bridge: ?*BridgeServer = null,
    /// Without it, each WebSocket is served on its connection's thread.
    ws_handoff: ?WsHandoff = null,
};

/// The bridge's client script as pages load it with `<script src>`.
const Shim = struct {
    js: []u8,
    gz: ?[]u8,

    /// Any local process can fetch this script, so it carries no secret and no
    /// launch args (file grant tokens and paths). A page gets its `launchArgs`
    /// from the CDP-injected copy, which runs first and makes this one a no-op
    /// (see the guard in shim.js); without that copy they are null.
    fn build(allocator: std.mem.Allocator, origin: []const u8) !Shim {
        if (!std.mem.startsWith(u8, origin, "http")) return error.InvalidOrigin;
        // http -> ws, https -> wss
        const ws_url = try std.fmt.allocPrint(allocator, "ws{s}{s}", .{ origin["http".len..], bridge_mod.WsPath });
        defer allocator.free(ws_url);
        const js = try js_api.buildJSApiSourceWithLaunch(allocator, ws_url, origin, null, null);
        return .{ .js = js, .gz = compress_mod.tryCompressGzip(allocator, js) };
    }

    fn deinit(self: Shim, allocator: std.mem.Allocator) void {
        allocator.free(self.js);
        if (self.gz) |gz| allocator.free(gz);
    }
};

pub const MiddlewareHandlerFn = *const fn (ctx: ?*anyopaque, req: *Request, res: *Response, next: *const Next) anyerror!void;
pub const SimpleMiddlewareFn = *const fn (req: *Request, res: *Response, next: *const Next) anyerror!void;
pub const RouteHandlerFn = *const fn (ctx: ?*anyopaque, req: *Request, res: *Response) anyerror!void;
pub const PlainHandlerFn = *const fn (req: *Request, res: *Response) anyerror!void;

pub const Request = struct {
    server: *BridgeHttpServer,
    arena: std.mem.Allocator,
    method: []const u8,
    raw_url: []const u8,
    path: []const u8,
    query: []const u8,
    headers: []const u8,
    body: []const u8,
    /// True when the server deferred body reading so a streaming middleware
    /// (e.g. `PUT /_aerogel/file/<token>`) can consume `req.http` directly.
    body_deferred: bool = false,
    /// Underlying std.http.Server request for advanced use.
    http: *std.http.Server.Request,

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        var it = std.http.HeaderIterator.init(self.headers);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn acceptsGzip(self: *const Request) bool {
        const ae = self.header("Accept-Encoding") orelse return false;
        return std.mem.indexOf(u8, ae, "gzip") != null;
    }
};

/// An open file range to send after the response head. Whoever sends it closes
/// `handle`.
pub const DeferredFile = struct {
    handle: platform.Handle,
    offset: u64,
    length: u64,
};

/// Slow work a handler leaves for the server to finish. The daemon's event loop
/// runs it without blocking other connections; standalone mode runs it in place
/// on the connection's thread.
pub const Deferred = union(enum) {
    none,
    /// The head is written; send this file range as the body.
    file: DeferredFile,
    /// A file-grant PUT: the server feeds the body and sends the reply.
    upload: *files_mod.UploadJob,
    /// A static file not yet gzipped: run the job, then dispatch the request
    /// again with the result in `Response.gzipped`.
    gzip: *GzipJob,
};

/// First-time gzip of a static file, run on the daemon's worker thread. It
/// holds no pointer to the server, so the app may unload meanwhile; the
/// server's cache is filled on the loop thread when the request is replayed.
pub const GzipJob = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    mtime_ns: i96,
    size: u64,
    /// Markup to insert after `<head>` (HTML pages).
    injection: ?[]u8,
    /// Null until run, or if compression failed or did not shrink the file.
    gz: ?[]u8 = null,

    pub fn run(self: *GzipJob, io: std.Io) void {
        const data = std.Io.Dir.cwd().readFileAlloc(io, self.path, self.allocator, .limited(gzip_cache_max_entry_bytes + 1)) catch return;
        defer self.allocator.free(data);
        if (data.len != self.size) return;
        if (self.injection) |tag| {
            const split = splitForShim(data);
            const slices = [_][]const u8{ split.prefix, tag, split.suffix };
            self.gz = compress_mod.tryCompressGzipSlices(self.allocator, &slices);
        } else {
            self.gz = compress_mod.tryCompressGzip(self.allocator, data);
        }
    }

    fn isFor(self: *const GzipJob, path: []const u8, mtime_ns: i96, size: u64) bool {
        return self.mtime_ns == mtime_ns and self.size == size and std.mem.eql(u8, self.path, path);
    }

    pub fn destroy(self: *GzipJob) void {
        const a = self.allocator;
        a.free(self.path);
        if (self.injection) |i| a.free(i);
        if (self.gz) |g| a.free(g);
        a.destroy(self);
    }
};

pub const Response = struct {
    server: *BridgeHttpServer,
    arena: std.mem.Allocator,
    http: *std.http.Server.Request,
    sock: Socket,
    sent: bool = false,
    socket_released: bool = false,
    deferred: Deferred = .none,
    /// Set by the daemon loop when this request's connection may be reused.
    /// Error responses still close it.
    keep_alive: bool = false,
    /// The finished job when such a request is replayed.
    gzipped: ?*const GzipJob = null,

    /// Send a response with already-parsed headers (no allocation).
    pub fn sendWithHeaderSlice(self: *Response, status: u16, body: []const u8, extra_headers: []const std.http.Header) !void {
        if (self.sent) return error.ResponseAlreadySent;
        self.sent = true;
        try self.http.respond(body, .{
            .status = statusFromU16(status),
            .keep_alive = self.keep_alive and status < 400,
            .extra_headers = extra_headers,
        });
    }

    pub fn send(self: *Response, status: u16, content_type: []const u8, body: []const u8) !void {
        const hdrs = [_]std.http.Header{.{ .name = "Content-Type", .value = content_type }};
        try self.sendWithHeaderSlice(status, body, &hdrs);
    }

    pub fn sendWithHeaders(self: *Response, status: u16, content_type: []const u8, body: []const u8, extra_headers: []const u8) !void {
        if (extra_headers.len == 0) {
            return self.send(status, content_type, body);
        }
        var stack_headers: [16]std.http.Header = undefined;
        stack_headers[0] = .{ .name = "Content-Type", .value = content_type };
        var stack_len: usize = 1;
        var heap_headers: std.ArrayList(std.http.Header) = .empty;

        var lines = std.mem.splitSequence(u8, extra_headers, "\r\n");
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (name.len == 0) return error.InvalidHeader;
            const hdr = std.http.Header{ .name = name, .value = value };
            if (heap_headers.items.len > 0) {
                try heap_headers.append(self.arena, hdr);
            } else if (stack_len < stack_headers.len) {
                stack_headers[stack_len] = hdr;
                stack_len += 1;
            } else {
                try heap_headers.ensureTotalCapacity(self.arena, stack_len + 4);
                heap_headers.appendSliceAssumeCapacity(stack_headers[0..stack_len]);
                heap_headers.appendAssumeCapacity(hdr);
            }
        }
        const final_headers = if (heap_headers.items.len > 0) heap_headers.items else stack_headers[0..stack_len];
        try self.sendWithHeaderSlice(status, body, final_headers);
    }

    pub fn sendEmpty(self: *Response, status: u16) !void {
        try self.sendWithHeaderSlice(status, "", &.{});
    }

    pub fn text(self: *Response, body: []const u8) !void {
        try self.send(200, "text/plain; charset=utf-8", body);
    }

    pub fn html(self: *Response, body: []const u8) !void {
        try self.send(200, "text/html; charset=utf-8", body);
    }

    pub fn json(self: *Response, value: anytype) !void {
        try self.jsonStatus(200, value);
    }

    pub fn jsonStatus(self: *Response, status: u16, value: anytype) !void {
        var stack_buf: [1024]u8 = undefined;
        const body = std.fmt.bufPrint(&stack_buf, "{f}", .{std.json.fmt(value, .{})}) catch |err| switch (err) {
            error.NoSpaceLeft => try std.fmt.allocPrint(self.arena, "{f}", .{std.json.fmt(value, .{})}),
        };
        try self.send(status, "application/json", body);
    }

    pub fn notFound(self: *Response, body: []const u8) !void {
        try self.send(404, "text/plain; charset=utf-8", body);
    }

    pub fn redirect(self: *Response, location: []const u8) !void {
        const hdrs = [_]std.http.Header{.{ .name = "Location", .value = location }};
        try self.sendWithHeaderSlice(302, "", &hdrs);
    }
};

pub const Next = struct {
    server: *BridgeHttpServer,
    index: usize,
    req: *Request,
    res: *Response,

    pub fn run(self: *const Next) anyerror!void {
        try self.server.dispatchFrom(self.index, self.req, self.res);
    }
};

pub const Middleware = struct {
    name: []const u8 = "",
    ctx: ?*anyopaque = null,
    handler: ?MiddlewareHandlerFn = null,
    fn_handler: ?SimpleMiddlewareFn = null,
    route_handler: ?RouteHandlerFn = null,
    plain_handler: ?PlainHandlerFn = null,
    method: ?[]const u8 = null,
    path: ?[]const u8 = null,
    owns_route: bool = false,
};

fn statusFromU16(status: u16) std.http.Status {
    if (status > std.math.maxInt(u10)) return .internal_server_error;
    return @fromBackingInt(@intCast(@as(u10, @intCast(status))));
}

pub fn decodeUrlPath(allocator: std.mem.Allocator, raw_path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw_path, '%') == null) return raw_path;
    const owned = try allocator.dupe(u8, raw_path);
    return std.Uri.percentDecodeInPlace(owned);
}

fn isUnderRoot(abs_target: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, abs_target, root)) return true;
    if (!std.mem.startsWith(u8, abs_target, root)) return false;
    if (root.len == 0 or root[root.len - 1] == '/' or root[root.len - 1] == '\\') return true;
    return abs_target.len > root.len and (abs_target[root.len] == '/' or abs_target[root.len] == '\\');
}

const ShimSplit = struct {
    prefix: []const u8,
    suffix: []const u8,
};

fn splitForShim(html: []const u8) ShimSplit {
    const insert_pos: usize = blk: {
        if (std.mem.indexOf(u8, html, "<head>")) |idx| break :blk idx + "<head>".len;
        if (std.mem.indexOf(u8, html, "<head ")) |idx| {
            if (std.mem.indexOfPos(u8, html, idx, ">")) |end_idx| break :blk end_idx + 1;
        }
        if (std.mem.indexOf(u8, html, "<html>")) |idx| break :blk idx + "<html>".len;
        break :blk 0;
    };
    return .{
        .prefix = html[0..insert_pos],
        .suffix = html[insert_pos..],
    };
}

pub const BridgeHttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    origin: []const u8,
    assets: AssetSource,
    allowed_roots: std.array_list.Managed([]const u8),
    listener: ?Listener = null,
    running: bool = false,
    tasks: std.Io.Group = .init,
    middlewares: std.array_list.Managed(Middleware),
    defaults_added: bool = false,
    bridge: ?*BridgeServer,
    ws_handoff: ?WsHandoff,
    /// Set if there is a bridge.
    shim: ?Shim,
    /// Markup inserted right after `<head>` of every served HTML page: the
    /// bridge's token and shim. Owned.
    html_injection: ?[]u8,
    arena_lock: std.Io.Mutex = .init,
    cached_arena: ?std.heap.ArenaAllocator = null,
    gzip_cache_lock: std.Io.Mutex = .init,
    gzip_cache: std.StringHashMap(GzipCacheEntry),
    gzip_cache_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !*BridgeHttpServer {
        const self = try allocator.create(BridgeHttpServer);
        errdefer allocator.destroy(self);

        const cwd_path = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd_path);

        const owned_assets: AssetSource = switch (options.assets) {
            .disk => |d| .{ .disk = try std.fs.path.resolve(allocator, &.{ cwd_path, d }) },
            .package => |p| .{ .package = p },
        };
        errdefer switch (owned_assets) {
            .disk => |d| allocator.free(d),
            .package => {},
        };

        const owned_origin = try allocator.dupe(u8, options.origin);
        errdefer allocator.free(owned_origin);

        const shim: ?Shim = if (options.bridge != null) try Shim.build(allocator, options.origin) else null;
        errdefer if (shim) |s| s.deinit(allocator);
        const html_injection: ?[]u8 = if (options.bridge) |b| try std.fmt.allocPrint(
            allocator,
            "<meta name=\"aerogel-bridge-token\" content=\"{s}\"><script src=\"/_aerogel/aerogel.js\"></script>",
            .{b.secret},
        ) else null;
        errdefer if (html_injection) |h| allocator.free(h);

        var allowed_roots = std.array_list.Managed([]const u8).init(allocator);
        errdefer {
            for (allowed_roots.items) |r| allocator.free(r);
            allowed_roots.deinit();
        }

        if (options.working_dir) |wd| {
            const abs_wd = try std.fs.path.resolve(allocator, &.{ cwd_path, wd });
            errdefer allocator.free(abs_wd);
            try allowed_roots.append(abs_wd);
        }

        switch (owned_assets) {
            .disk => |abs_d| {
                if (std.fs.path.dirname(abs_d)) |pdir| {
                    const abs_p = try allocator.dupe(u8, pdir);
                    errdefer allocator.free(abs_p);
                    try allowed_roots.append(abs_p);
                }
            },
            .package => {},
        }

        if (options.allowed_paths) |paths| {
            for (paths) |p| {
                const abs_p = if (options.working_dir != null and !std.fs.path.isAbsolute(p))
                    try std.fs.path.resolve(allocator, &.{ cwd_path, options.working_dir.?, p })
                else
                    try std.fs.path.resolve(allocator, &.{ cwd_path, p });
                errdefer allocator.free(abs_p);
                try allowed_roots.append(abs_p);
            }
        }

        const listener: ?Listener = if (options.listen)
            try Listener.bindAndListenWithFallback(io, options.port)
        else
            null;

        self.* = BridgeHttpServer{
            .allocator = allocator,
            .io = io,
            .port = if (listener) |l| l.port else options.port,
            .origin = owned_origin,
            .assets = owned_assets,
            .allowed_roots = allowed_roots,
            .listener = listener,
            .running = options.listen,
            .middlewares = std.array_list.Managed(Middleware).init(allocator),
            .bridge = options.bridge,
            .ws_handoff = options.ws_handoff,
            .shim = shim,
            .html_injection = html_injection,
            .gzip_cache = std.StringHashMap(GzipCacheEntry).init(allocator),
        };
        if (options.listen) {
            log_mod.logger.info("HTTP server listening on http://127.0.0.1:{d}", .{self.port});
        }
        return self;
    }

    /// Update the server origin. Must be called before `run()` starts worker threads.
    pub fn setOrigin(self: *BridgeHttpServer, new_origin: []const u8) !void {
        const duped = try self.allocator.dupe(u8, new_origin);
        errdefer self.allocator.free(duped);
        if (self.shim) |old| {
            self.shim = try Shim.build(self.allocator, new_origin);
            old.deinit(self.allocator);
        }
        self.allocator.free(self.origin);
        self.origin = duped;
    }

    pub fn isPathAllowed(self: *const BridgeHttpServer, abs_target: []const u8) bool {
        switch (self.assets) {
            .disk => |abs_d| if (isUnderRoot(abs_target, abs_d)) return true,
            .package => {},
        }
        for (self.allowed_roots.items) |root| {
            if (isUnderRoot(abs_target, root)) return true;
        }
        return false;
    }

    pub fn deinit(self: *BridgeHttpServer) void {
        self.stop();
        self.closeListener();
        if (self.shim) |s| s.deinit(self.allocator);
        if (self.html_injection) |h| self.allocator.free(h);
        if (self.cached_arena) |*a| {
            a.deinit();
            self.cached_arena = null;
        }
        self.clearGzipCache();
        self.gzip_cache.deinit();
        self.allocator.free(self.origin);
        switch (self.assets) {
            .disk => |d| self.allocator.free(d),
            .package => {},
        }
        for (self.allowed_roots.items) |r| {
            self.allocator.free(r);
        }
        self.allowed_roots.deinit();
        for (self.middlewares.items) |mw| {
            if (mw.owns_route) {
                if (mw.path) |p| self.allocator.free(p);
                if (mw.method) |m| self.allocator.free(m);
            }
        }
        self.middlewares.deinit();
        self.allocator.destroy(self);
    }

    fn closeListener(self: *BridgeHttpServer) void {
        if (self.listener) |*l| {
            l.close(self.io);
            self.listener = null;
        }
    }

    pub fn start(self: *BridgeHttpServer) !void {
        if (self.running) return;
        self.closeListener();
        const listener = try Listener.bindAndListenWithFallback(self.io, self.port);
        self.listener = listener;
        self.port = listener.port;
        self.running = true;
        log_mod.logger.info("HTTP server listening on http://127.0.0.1:{d}", .{self.port});
    }

    pub fn stop(self: *BridgeHttpServer) void {
        if (!self.running) return;
        self.running = false;
        // Wake up accept() if blocked. The shutdown is what works on Linux: the
        // calling thread may be sandboxed with TCP connect denied (App.wait
        // applies Landlock to the thread that later runs deinit), and close(2)
        // does not wake a blocked accept. The connect covers the other OSes.
        // The handle stays open until deinit/start, so the accept thread never
        // sees a closed descriptor.
        if (self.listener) |*l| {
            platform.handle.shutdownListener(l.server.socket.handle);
            if (Socket.connect(self.io, "127.0.0.1", self.port)) |sock| {
                sock.close(self.io);
            } else |_| {}
        }

        // Close the pages' WebSockets so that their worker loops terminate.
        if (self.bridge) |b| b.closeAllConnections();

        // Cancel and await all concurrent tasks in the group
        self.tasks.cancel(self.io);
    }

    // ---------------------------------------------------------------------
    // Middleware API (Express-style)
    // ---------------------------------------------------------------------

    /// Append a context-aware middleware. Call `next.run()` to continue.
    pub fn use(self: *BridgeHttpServer, ctx: ?*anyopaque, handler: MiddlewareHandlerFn) !void {
        try self.middlewares.append(.{
            .ctx = ctx,
            .handler = handler,
        });
    }

    /// Append a middleware that needs no captured context.
    pub fn useSimple(self: *BridgeHttpServer, handler: SimpleMiddlewareFn) !void {
        try self.middlewares.append(.{
            .name = "middleware",
            .fn_handler = handler,
        });
    }

    pub fn useNamed(self: *BridgeHttpServer, name: []const u8, ctx: ?*anyopaque, handler: MiddlewareHandlerFn) !void {
        try self.middlewares.append(.{
            .name = name,
            .ctx = ctx,
            .handler = handler,
        });
    }

    fn addRouteEntry(
        self: *BridgeHttpServer,
        method: []const u8,
        path: []const u8,
        ctx: ?*anyopaque,
        plain_handler: ?PlainHandlerFn,
        route_handler: ?RouteHandlerFn,
    ) !void {
        const method_copy = try self.allocator.dupe(u8, method);
        errdefer self.allocator.free(method_copy);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        try self.middlewares.append(.{
            .name = "route",
            .ctx = ctx,
            .method = method_copy,
            .path = path_copy,
            .owns_route = true,
            .plain_handler = plain_handler,
            .route_handler = route_handler,
        });
    }

    pub fn addRoute(self: *BridgeHttpServer, method: []const u8, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRouteEntry(method, path, null, handler, null);
    }

    pub fn addRouteWithCtx(self: *BridgeHttpServer, method: []const u8, path: []const u8, ctx: ?*anyopaque, handler: RouteHandlerFn) !void {
        try self.addRouteEntry(method, path, ctx, null, handler);
    }

    pub fn get(self: *BridgeHttpServer, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRoute("GET", path, handler);
    }

    pub fn post(self: *BridgeHttpServer, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRoute("POST", path, handler);
    }

    pub fn put(self: *BridgeHttpServer, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRoute("PUT", path, handler);
    }

    pub fn patch(self: *BridgeHttpServer, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRoute("PATCH", path, handler);
    }

    pub fn del(self: *BridgeHttpServer, path: []const u8, handler: PlainHandlerFn) !void {
        try self.addRoute("DELETE", path, handler);
    }

    /// Answer a request: the bridge's own paths first, then the middleware.
    pub fn dispatch(self: *BridgeHttpServer, req: *Request, res: *Response) anyerror!void {
        if (self.bridge) |b| {
            if (try self.serveBridge(b, req, res)) return;
        }
        try self.dispatchFrom(0, req, res);
    }

    fn dispatchFrom(self: *BridgeHttpServer, index: usize, req: *Request, res: *Response) anyerror!void {
        if (res.sent or index >= self.middlewares.items.len) return;
        const mw = self.middlewares.items[index];
        if (mw.path) |route_path| {
            if (!std.ascii.eqlIgnoreCase(req.method, mw.method orelse "GET") or !std.mem.eql(u8, req.path, route_path)) {
                var next = Next{ .server = self, .index = index + 1, .req = req, .res = res };
                try next.run();
                return;
            }
            if (mw.plain_handler) |handler| {
                try handler(req, res);
                return;
            }
            if (mw.route_handler) |handler| {
                try handler(mw.ctx, req, res);
                return;
            }
            return;
        }
        var next = Next{ .server = self, .index = index + 1, .req = req, .res = res };
        if (mw.handler) |handler| {
            try handler(mw.ctx, req, res, &next);
        } else if (mw.fn_handler) |handler| {
            try handler(req, res, &next);
        } else {
            try next.run();
        }
    }

    /// Append the built-in static file server (`file_server`) as the tail of
    /// the middleware list. Idempotent. Called once from `App.init`, during
    /// config setup.
    pub fn addDefaultMiddleware(self: *BridgeHttpServer) !void {
        if (self.defaults_added) return;
        try self.middlewares.append(.{
            .name = "file_server",
            .ctx = self,
            .handler = staticMiddleware,
        });
        self.defaults_added = true;
    }

    pub fn run(self: *BridgeHttpServer) !void {
        while (self.running) {
            const listener = if (self.listener) |*l| l else break;
            const sock = listener.accept(self.io) catch |err| {
                if (!self.running) break;
                log_mod.logger.warn("accept error: {any}", .{err});
                continue;
            };

            if (!self.running) {
                sock.close(self.io);
                break;
            }

            self.tasks.concurrent(self.io, handleConnectionWorker, .{ self, sock }) catch {
                self.handleConnection(sock) catch {};
                continue;
            };
        }
    }

    fn handleConnectionWorker(self: *BridgeHttpServer, sock: Socket) void {
        if (!self.running) {
            sock.close(self.io);
            return;
        }
        self.handleConnection(sock) catch {};
    }

    fn acquireRequestArena(self: *BridgeHttpServer) std.heap.ArenaAllocator {
        self.arena_lock.lockUncancelable(self.io);
        defer self.arena_lock.unlock(self.io);
        if (self.cached_arena) |arena| {
            self.cached_arena = null;
            return arena;
        }
        return std.heap.ArenaAllocator.init(self.allocator);
    }

    fn releaseRequestArena(self: *BridgeHttpServer, arena: *std.heap.ArenaAllocator) void {
        if (arena.queryCapacity() == 0) return;
        _ = arena.reset(.{ .retain_with_limit = arena_retain_limit });
        self.arena_lock.lockUncancelable(self.io);
        const stored = if (self.cached_arena == null) blk: {
            self.cached_arena = arena.*;
            break :blk true;
        } else false;
        self.arena_lock.unlock(self.io);
        if (!stored) arena.deinit();
    }

    fn clearGzipCache(self: *BridgeHttpServer) void {
        self.gzip_cache_lock.lockUncancelable(self.io);
        defer self.gzip_cache_lock.unlock(self.io);
        var it = self.gzip_cache.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.gz);
        }
        self.gzip_cache.clearRetainingCapacity();
        self.gzip_cache_bytes = 0;
    }

    fn lookupGzipCache(self: *BridgeHttpServer, abs_path: []const u8, mtime_ns: i96, orig_size: u64) ?[]u8 {
        self.gzip_cache_lock.lockUncancelable(self.io);
        defer self.gzip_cache_lock.unlock(self.io);
        const entry = self.gzip_cache.get(abs_path) orelse return null;
        if (entry.mtime_ns != mtime_ns or entry.orig_size != orig_size) return null;
        return self.allocator.dupe(u8, entry.gz) catch null;
    }

    fn storeGzipCache(self: *BridgeHttpServer, abs_path: []const u8, mtime_ns: i96, orig_size: u64, gz: []const u8) void {
        if (gz.len > gzip_cache_max_entry_bytes or gz.len > gzip_cache_max_bytes) return;
        self.gzip_cache_lock.lockUncancelable(self.io);
        defer self.gzip_cache_lock.unlock(self.io);
        if (self.gzip_cache.fetchRemove(abs_path)) |old| {
            self.gzip_cache_bytes -= old.value.gz.len;
            self.allocator.free(old.key);
            self.allocator.free(old.value.gz);
        }
        if (self.gzip_cache_bytes + gz.len > gzip_cache_max_bytes) {
            // Simple bounded eviction: clear the cache if adding this entry would exceed cap.
            var it = self.gzip_cache.iterator();
            while (it.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
                self.allocator.free(kv.value_ptr.gz);
            }
            self.gzip_cache.clearRetainingCapacity();
            self.gzip_cache_bytes = 0;
        }
        const key = self.allocator.dupe(u8, abs_path) catch return;
        const val = self.allocator.dupe(u8, gz) catch {
            self.allocator.free(key);
            return;
        };
        self.gzip_cache.put(key, .{
            .mtime_ns = mtime_ns,
            .orig_size = orig_size,
            .gz = val,
        }) catch {
            self.allocator.free(key);
            self.allocator.free(val);
            return;
        };
        self.gzip_cache_bytes += val.len;
    }

    pub fn handleConnection(self: *BridgeHttpServer, sock: Socket) !void {
        var close_socket = true;
        defer {
            if (close_socket) sock.close(self.io);
        }

        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [16 * 1024]u8 = undefined;
        var sock_reader = sock.stream.reader(self.io, &read_buf);
        var sock_writer = sock.stream.writer(self.io, &write_buf);
        var http_server = std.http.Server.init(&sock_reader.interface, &sock_writer.interface);

        var http_req = http_server.receiveHead() catch |err| {
            const reply = switch (err) {
                error.HttpHeadersOversize => "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                error.HttpConnectionClosing, error.HttpRequestTruncated => return,
                else => "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            };
            sock.writeAll(self.io, reply) catch {};
            return;
        };

        var req_arena_state = self.acquireRequestArena();
        defer self.releaseRequestArena(&req_arena_state);
        const req_arena = req_arena_state.allocator();

        const raw_url = http_req.head.target;
        const method = @tagName(http_req.head.method);
        log_mod.logger.debug("[HTTP] {s} {s}", .{ method, raw_url });

        const path_end = std.mem.indexOfScalar(u8, raw_url, '?') orelse raw_url.len;
        const raw_path = raw_url[0..path_end];
        const query = if (path_end < raw_url.len) raw_url[path_end + 1 ..] else "";
        const decoded_path = try decodeUrlPath(req_arena, raw_path);

        // Stream PUT /_aerogel/file/* directly in bounded chunks instead of buffering up to 8 MB.
        const defer_body = http_req.head.method == .PUT and std.mem.startsWith(u8, decoded_path, files_mod.FilePathPrefix);

        const max_body_len: usize = 8 * 1024 * 1024;
        if (!defer_body) {
            if (http_req.head.content_length) |len| {
                if (len > @as(u64, max_body_len)) {
                    http_req.respond("", .{
                        .status = .payload_too_large,
                        .keep_alive = false,
                    }) catch {};
                    return;
                }
            }
        }

        const has_body = http_req.head.transfer_encoding != .none or (http_req.head.content_length orelse 0) > 0;
        // Copy head_buffer when reading a body now or later (reading may overwrite read_buf).
        const headers = if ((has_body or defer_body) and http_req.head.method != .HEAD)
            try req_arena.dupe(u8, http_req.head_buffer)
        else
            http_req.head_buffer;

        var body: []const u8 = "";
        var owned_body: ?[]u8 = null;
        defer if (owned_body) |b| self.allocator.free(b);

        if (!defer_body and has_body and http_req.head.method != .HEAD) {
            var body_transfer_buf: [4096]u8 = undefined;
            const body_reader = http_req.readerExpectContinue(&body_transfer_buf) catch |err| switch (err) {
                error.HttpExpectationFailed => {
                    http_req.respond("", .{
                        .status = .expectation_failed,
                        .keep_alive = false,
                    }) catch {};
                    return;
                },
                error.WriteFailed => return error.WriteFailed,
            };
            const body_data = body_reader.allocRemaining(self.allocator, .limited(max_body_len)) catch |err| switch (err) {
                error.StreamTooLong => {
                    http_req.respond("", .{
                        .status = .payload_too_large,
                        .keep_alive = false,
                    }) catch {};
                    return;
                },
                error.ReadFailed => return error.ReadFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
            owned_body = body_data;
            body = body_data;
        }

        var req = Request{
            .server = self,
            .arena = req_arena,
            .method = method,
            .raw_url = raw_url,
            .path = decoded_path,
            .query = query,
            .headers = headers,
            .body = body,
            .body_deferred = defer_body,
            .http = &http_req,
        };
        var res = Response{
            .server = self,
            .arena = req_arena,
            .http = &http_req,
            .sock = sock,
        };

        self.handle(&req, &res);
        var gzip: ?*GzipJob = null;
        defer if (gzip) |job| job.destroy();
        if (res.deferred == .gzip) {
            const job = res.deferred.gzip;
            gzip = job;
            job.run(self.io);
            res = .{ .server = self, .arena = req_arena, .http = &http_req, .sock = sock, .gzipped = job };
            self.handle(&req, &res);
        }
        self.finishDeferred(&req, &res) catch |err| {
            log_mod.logger.debug("[HTTP] transfer failed: {any}", .{err});
        };
        if (res.socket_released) {
            close_socket = false;
        }
    }

    // ---------------------------------------------------------------------
    // Bridge routes
    // ---------------------------------------------------------------------

    /// False if the path is not one of the bridge's.
    fn serveBridge(self: *BridgeHttpServer, bridge: *BridgeServer, req: *Request, res: *Response) !bool {
        if (std.mem.startsWith(u8, req.path, files_mod.FilePathPrefix)) {
            if (bridge.files) |fg| {
                const token = req.path[files_mod.FilePathPrefix.len..];
                try fg.handleRequest(req, res, token, self.origin, bridge.permissions.strictOrigin);
            } else {
                try res.notFound("Not Found");
            }
            return true;
        }

        const is_ws = std.mem.eql(u8, req.path, bridge_mod.WsPath);
        const is_blob = std.mem.startsWith(u8, req.path, bridge_mod.BlobPathPrefix);
        const is_shim = std.mem.eql(u8, req.path, "/_aerogel/aerogel.js") or std.mem.eql(u8, req.path, "/_aerogel/shim.js");
        if (!is_ws and !is_blob and !is_shim) return false;

        if (!std.mem.eql(u8, req.method, "GET")) {
            log_mod.logger.debug("[HTTP] 405 Method Not Allowed: {s} {s}", .{ req.method, req.raw_url });
            try res.send(405, "text/plain; charset=utf-8", "Method Not Allowed");
        } else if (is_ws) {
            try self.serveWebSocket(bridge, req, res);
        } else if (is_blob) {
            try bridge.blobs.serve(res, req.path[bridge_mod.BlobPathPrefix.len..], req.acceptsGzip());
        } else {
            const shim = self.shim.?;
            const gz = if (req.acceptsGzip()) shim.gz else null;
            try self.sendWithSecurityHeaders(res, "application/javascript", gz orelse shim.js, if (gz != null) "gzip" else null);
        }
        return true;
    }

    fn serveWebSocket(self: *BridgeHttpServer, bridge: *BridgeServer, req: *Request, res: *Response) !void {
        const key = switch (res.http.upgradeRequested()) {
            .websocket => |key| key,
            else => null,
        } orelse {
            log_mod.logger.debug("[HTTP] 400 Bad Request: not a WebSocket upgrade: {s}", .{req.raw_url});
            return res.send(400, "text/plain; charset=utf-8", "Bad Request");
        };
        const origin = req.header("Origin");
        if (!self.pageOriginAllowed(origin, bridge.permissions.strictOrigin)) {
            log_mod.logger.warn("Rejected bridge connection from origin '{s}' (expected '{s}')", .{ origin orelse "(none)", self.origin });
            return res.send(403, "text/plain; charset=utf-8", "Forbidden");
        }

        log_mod.logger.debug("[HTTP] 101 Switching Protocols: WebSocket connected on {s}", .{req.raw_url});
        var std_ws = try res.http.respondWebSocket(.{ .key = key });
        try std_ws.flush();
        res.sent = true;
        res.socket_released = true;

        const leftover = std_ws.input.buffered();
        if (self.ws_handoff) |h| return h.callback(h.ctx, bridge, res.sock.stream.socket.handle, leftover);
        var ws = try WebSocket.fromUpgraded(self.allocator, self.io, res.sock, leftover);
        defer ws.deinit();
        try bridge.handleWebSocketConnection(&ws);
    }

    fn pageOriginAllowed(self: *const BridgeHttpServer, origin: ?[]const u8, strict: bool) bool {
        const orig = origin orelse return !strict;
        if (!strict and std.mem.eql(u8, orig, "null")) return true;
        return files_mod.originMatches(self.origin, orig);
    }

    // ---------------------------------------------------------------------
    // Default middleware: static file server
    // ---------------------------------------------------------------------

    /// File-server middleware: serves static assets from the configured source.
    fn staticMiddleware(ctx: ?*anyopaque, req: *Request, res: *Response, next: *const Next) anyerror!void {
        const self: *BridgeHttpServer = @ptrCast(@alignCast(ctx.?));
        return self.handleStatic(req, res, next);
    }

    /// Serve `path` gzipped: from the cache or a finished job, else by leaving a
    /// job for the server. `.plain` means send the file uncompressed.
    fn serveGzipped(self: *BridgeHttpServer, res: *Response, content_type: []const u8, path: []const u8, mtime_ns: i96, size: u64, injection: ?[]const u8) !enum { served, plain } {
        if (self.lookupGzipCache(path, mtime_ns, size)) |cached_gz| {
            defer self.allocator.free(cached_gz);
            try self.sendWithSecurityHeaders(res, content_type, cached_gz, "gzip");
            return .served;
        }
        if (res.gzipped) |job| {
            if (!job.isFor(path, mtime_ns, size)) return .plain;
            const gz = job.gz orelse return .plain;
            self.storeGzipCache(path, mtime_ns, size, gz);
            try self.sendWithSecurityHeaders(res, content_type, gz, "gzip");
            return .served;
        }
        const a = self.allocator;
        const job = try a.create(GzipJob);
        errdefer a.destroy(job);
        const owned_path = try a.dupe(u8, path);
        errdefer a.free(owned_path);
        job.* = .{
            .allocator = a,
            .path = owned_path,
            .mtime_ns = mtime_ns,
            .size = size,
            .injection = if (injection) |i| try a.dupe(u8, i) else null,
        };
        res.deferred = .{ .gzip = job };
        return .served;
    }

    fn tryServeDiskFile(self: *BridgeHttpServer, req: *Request, res: *Response, abs_path: []const u8, rel_path: []const u8, accept_gzip: bool, is_head: bool, label: []const u8) !bool {
        var file = std.Io.Dir.cwd().openFile(self.io, abs_path, .{}) catch return false;
        // A deferred response (daemon event loop) takes ownership of the handle.
        defer if (res.deferred != .file) file.close(self.io);
        const st = file.stat(self.io) catch return false;
        const content_type = mime.getMimeType(std.fs.path.extension(rel_path));
        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s}{s} ({s}, {d} bytes)", .{ req.raw_url, label, abs_path, content_type, st.size });
        if (accept_gzip and !is_head and compress_mod.isCompressibleMime(content_type) and st.size > 256 and st.size <= gzip_cache_max_entry_bytes) {
            switch (try self.serveGzipped(res, content_type, abs_path, st.mtime.nanoseconds, st.size, null)) {
                .served => return true,
                .plain => {},
            }
        }
        try self.sendFile(res, content_type, &file, st.size, is_head);
        return true;
    }

    fn handleStatic(self: *BridgeHttpServer, req: *Request, res: *Response, next: *const Next) anyerror!void {
        const is_get = std.mem.eql(u8, req.method, "GET");
        const is_head = std.mem.eql(u8, req.method, "HEAD");
        if (!is_get and !is_head) {
            return next.run();
        }

        const accept_gzip = req.acceptsGzip();

        var rel_path: []const u8 = req.path;
        if (std.mem.startsWith(u8, rel_path, "/")) {
            rel_path = rel_path[1..];
        }
        if (rel_path.len == 0 or std.mem.eql(u8, rel_path, "/")) {
            rel_path = "index.html";
        }

        const is_html = std.mem.endsWith(u8, rel_path, ".html") or std.mem.endsWith(u8, rel_path, ".htm");

        // Reject path traversal attempts
        if (std.mem.indexOf(u8, rel_path, "..") != null) {
            log_mod.logger.warn("[HTTP] 403 Forbidden: path traversal attempt: {s}", .{req.raw_url});
            try res.send(403, "text/plain; charset=utf-8", "Forbidden");
            return;
        }

        switch (self.assets) {
            .package => |pkg| {
                if (pkg.find(rel_path)) |entry| {
                    const data = entry.content;
                    const content_type = mime.getMimeType(std.fs.path.extension(rel_path));
                    if (is_html or std.mem.eql(u8, content_type, "text/html")) {
                        try self.sendHtml(res, req.raw_url, "embedded", data, accept_gzip, is_head);
                    } else {
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> embedded:{s} ({s}, {d} bytes)", .{ req.raw_url, rel_path, content_type, data.len });
                        try self.sendBuffer(res, content_type, data, accept_gzip, is_head);
                    }
                    return;
                }
            },
            .disk => |base_dir| {
                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const full_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ base_dir, rel_path }) catch return;
                const abs_full = std.fs.path.resolve(req.arena, &.{full_path}) catch return;

                if (!self.isPathAllowed(abs_full)) {
                    log_mod.logger.warn("[HTTP] 403 Forbidden: access control denied read outside allowed roots: {s}", .{abs_full});
                    try res.send(403, "text/plain; charset=utf-8", "Forbidden");
                    return;
                }

                // Rewrite manifest.json localhost origin (small JSON file)
                if (std.mem.endsWith(u8, rel_path, "manifest.json")) {
                    const data_opt = std.Io.Dir.cwd().readFileAlloc(self.io, abs_full, req.arena, .limited(64 * 1024)) catch null;
                    if (data_opt) |data| {
                        const needle = "http://localhost:8080";
                        const out = if (std.mem.indexOf(u8, data, needle) != null)
                            try std.mem.replaceOwned(u8, req.arena, data, needle, self.origin)
                        else
                            data;
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (application/manifest+json, {d} bytes)", .{ req.raw_url, abs_full, out.len });
                        try self.sendBuffer(res, "application/manifest+json", out, accept_gzip, is_head);
                        return;
                    }
                }

                // If HTML file, read and inject shim (using mtime-keyed gzip cache)
                if (is_html) {
                    if (try self.tryServeDiskHtml(req, res, abs_full, accept_gzip, is_head)) {
                        return;
                    }
                }

                // Stream file from disk
                if (try self.tryServeDiskFile(req, res, abs_full, rel_path, accept_gzip, is_head, "")) {
                    return;
                }

                // Check parent directory for shared assets (e.g. icon.svg, favicon.ico, icon.png at project root)
                if (std.fs.path.dirname(base_dir)) |pdir| {
                    if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ pdir, rel_path })) |sp| {
                        if (std.fs.path.resolve(req.arena, &.{sp})) |as_path| {
                            if (self.isPathAllowed(as_path)) {
                                if (try self.tryServeDiskFile(req, res, as_path, rel_path, accept_gzip, is_head, "shared:")) {
                                    return;
                                }
                            }
                        } else |_| {}
                    } else |_| {}
                }

                // If not found, try index.html inside directory
                const idx_path = std.fmt.bufPrint(&path_buf, "{s}/index.html", .{abs_full}) catch return;
                if (std.fs.path.resolve(req.arena, &.{idx_path})) |ai_path| {
                    if (self.isPathAllowed(ai_path)) {
                        if (try self.tryServeDiskHtml(req, res, ai_path, accept_gzip, is_head)) {
                            return;
                        }
                    }
                } else |_| {}

                // Try to render a directory listing
                {
                    var list_dir = std.Io.Dir.cwd().openDir(self.io, abs_full, .{ .iterate = true }) catch null;
                    if (list_dir) |*ld| {
                        defer ld.close(self.io);
                        var out_writer: std.Io.Writer.Allocating = .init(req.arena);
                        try out_writer.writer.writeAll("<!DOCTYPE html><html><head><title>Index</title></head><body><ul>");
                        var lit = ld.iterate();
                        while (try lit.next(self.io)) |entry| {
                            const slash: []const u8 = if (entry.kind == .directory) "/" else "";
                            try out_writer.writer.print("<li><a href='{s}/{s}{s}'>{s}{s}</a></li>", .{ req.raw_url, entry.name, slash, entry.name, slash });
                        }
                        try out_writer.writer.writeAll("</ul></body></html>");
                        const html_list = out_writer.written();
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> directory listing ({d} bytes)", .{ req.raw_url, html_list.len });
                        try self.sendBuffer(res, "text/html; charset=utf-8", html_list, accept_gzip, is_head);
                        return;
                    }
                }
            },
        }

        if (std.mem.eql(u8, req.path, "/favicon.ico")) {
            try res.sendEmpty(204);
            return;
        }

        log_mod.logger.debug("[HTTP] not found, passing to next middleware: {s}", .{req.raw_url});
        try next.run();
    }

    fn tryServeDiskHtml(self: *BridgeHttpServer, req: *Request, res: *Response, abs_path: []const u8, accept_gzip: bool, is_head: bool) !bool {
        var file = std.Io.Dir.cwd().openFile(self.io, abs_path, .{}) catch return false;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return false;
        if (st.size > 10 * 1024 * 1024) return false;
        var compress = accept_gzip and !is_head and st.size > 256 and st.size <= gzip_cache_max_entry_bytes;
        if (compress) {
            switch (try self.serveGzipped(res, "text/html", abs_path, st.mtime.nanoseconds, st.size, self.html_injection)) {
                .served => return true,
                .plain => compress = false,
            }
        }
        const html_data = self.allocator.alloc(u8, @intCast(st.size)) catch return false;
        defer self.allocator.free(html_data);
        const n = file.readPositionalAll(self.io, html_data, 0) catch return false;
        if (n != st.size) return false;

        if (compress) {
            if (self.html_injection) |tag| {
                const split = splitForShim(html_data);
                const slices = [_][]const u8{ split.prefix, tag, split.suffix };
                if (compress_mod.tryCompressGzipSlices(self.allocator, &slices)) |gz| {
                    defer self.allocator.free(gz);
                    self.storeGzipCache(abs_path, st.mtime.nanoseconds, st.size, gz);
                    try self.sendWithSecurityHeaders(res, "text/html", gz, "gzip");
                    return true;
                }
            } else if (compress_mod.tryCompressGzip(self.allocator, html_data)) |gz| {
                defer self.allocator.free(gz);
                self.storeGzipCache(abs_path, st.mtime.nanoseconds, st.size, gz);
                try self.sendWithSecurityHeaders(res, "text/html", gz, "gzip");
                return true;
            }
        }
        try self.sendHtml(res, req.raw_url, abs_path, html_data, false, is_head);
        return true;
    }

    fn sendHtml(self: *BridgeHttpServer, res: *Response, raw_url: []const u8, source_desc: []const u8, html: []const u8, accept_gzip: bool, is_head: bool) !void {
        const tag = self.html_injection orelse {
            log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (text/html, {d} bytes)", .{ raw_url, source_desc, html.len });
            try self.sendBuffer(res, "text/html", html, accept_gzip, is_head);
            return;
        };

        const split = splitForShim(html);
        const total_len = split.prefix.len + tag.len + split.suffix.len;
        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (text/html, {d} bytes)", .{ raw_url, source_desc, total_len });

        if (accept_gzip and !is_head and total_len > 256) {
            const slices = [_][]const u8{ split.prefix, tag, split.suffix };
            if (compress_mod.tryCompressGzipSlices(self.allocator, &slices)) |gz| {
                defer self.allocator.free(gz);
                try self.sendWithSecurityHeaders(res, "text/html", gz, "gzip");
                return;
            }
        }

        if (res.sent) return error.ResponseAlreadySent;
        res.sent = true;

        var headers_buf: [5]std.http.Header = undefined;
        const hdrs = self.buildContentHeaders(&headers_buf, "text/html", null);
        var body_buf: [16 * 1024]u8 = undefined;
        var empty_buf: [0]u8 = .{};
        var body = try res.http.respondStreaming(if (is_head) &empty_buf else &body_buf, .{
            .content_length = total_len,
            .respond_options = .{
                .keep_alive = res.keep_alive,
                .extra_headers = hdrs,
            },
        });
        if (is_head) {
            var pattern = [_][]const u8{&.{0}};
            try body.writer.writeSplatAll(&pattern, total_len);
        } else {
            try body.writer.writeAll(split.prefix);
            try body.writer.writeAll(tag);
            try body.writer.writeAll(split.suffix);
        }
        try body.end();
    }

    pub fn injectShim(self: *BridgeHttpServer, html: []const u8) ![]u8 {
        const tag = self.html_injection orelse return self.allocator.dupe(u8, html);
        const split = splitForShim(html);
        return std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ split.prefix, tag, split.suffix });
    }

    fn buildContentHeaders(self: *BridgeHttpServer, headers: *[5]std.http.Header, content_type: []const u8, encoding: ?[]const u8) []std.http.Header {
        var n: usize = 0;
        headers[n] = .{ .name = "Content-Type", .value = content_type };
        n += 1;
        headers[n] = .{ .name = "X-Content-Type-Options", .value = "nosniff" };
        n += 1;
        headers[n] = .{ .name = "X-Frame-Options", .value = "SAMEORIGIN" };
        n += 1;
        if (self.bridge) |b| if (b.permissions.csp) |csp| {
            headers[n] = .{ .name = "Content-Security-Policy", .value = csp };
            n += 1;
        };
        if (encoding) |enc| {
            headers[n] = .{ .name = "Content-Encoding", .value = enc };
            n += 1;
        }
        return headers[0..n];
    }

    pub fn sendWithSecurityHeaders(self: *BridgeHttpServer, res: *Response, content_type: []const u8, data: []const u8, encoding: ?[]const u8) !void {
        var headers_buf: [5]std.http.Header = undefined;
        const hdrs = self.buildContentHeaders(&headers_buf, content_type, encoding);
        try res.sendWithHeaderSlice(200, data, hdrs);
    }

    fn sendBuffer(self: *BridgeHttpServer, res: *Response, content_type: []const u8, data: []const u8, accept_gzip: bool, is_head: bool) !void {
        if (res.sent) return error.ResponseAlreadySent;
        const is_compressible = compress_mod.isCompressibleMime(content_type) and data.len > 256;

        if (is_compressible and accept_gzip and !is_head) {
            if (compress_mod.tryCompressGzip(self.allocator, data)) |gz| {
                defer self.allocator.free(gz);
                try self.sendWithSecurityHeaders(res, content_type, gz, "gzip");
                return;
            }
        }

        try self.sendWithSecurityHeaders(res, content_type, data, null);
    }

    /// Write the head for an open file; the server sends its bytes. Takes the
    /// handle over unless `is_head`.
    fn sendFile(self: *BridgeHttpServer, res: *Response, content_type: []const u8, file: *std.Io.File, file_size: u64, is_head: bool) !void {
        if (res.sent) return error.ResponseAlreadySent;
        res.sent = true;

        var headers_buf: [5]std.http.Header = undefined;
        var empty_buf: [0]u8 = .{};
        var body = try res.http.respondStreaming(&empty_buf, .{
            .content_length = file_size,
            .respond_options = .{
                .keep_alive = res.keep_alive,
                .extra_headers = self.buildContentHeaders(&headers_buf, content_type, null),
            },
        });
        if (is_head) {
            var pattern = [_][]const u8{&.{0}};
            try body.writer.writeSplatAll(&pattern, @intCast(file_size));
            return body.end();
        }
        res.deferred = .{ .file = .{ .handle = file.handle, .offset = 0, .length = file_size } };
    }

    /// `dispatch`, answering 500 or 404 if it sent nothing.
    pub fn handle(self: *BridgeHttpServer, req: *Request, res: *Response) void {
        self.dispatch(req, res) catch |err| {
            log_mod.logger.err("[HTTP] middleware error: {any}", .{err});
            if (!res.sent and res.deferred == .none) {
                res.send(500, "text/plain; charset=utf-8", "Internal Server Error") catch {};
            }
        };
        if (!res.sent and res.deferred == .none) {
            res.send(404, "text/plain; charset=utf-8", "Not Found") catch {};
        }
    }

    /// Standalone mode: finish `res.deferred` on this thread.
    fn finishDeferred(self: *BridgeHttpServer, req: *Request, res: *Response) !void {
        const out = req.http.server.out;
        switch (res.deferred) {
            .none => {},
            .gzip => unreachable, // run and replayed by the caller
            .file => |f| {
                const file: std.Io.File = .{ .handle = f.handle, .flags = .{ .nonblocking = false } };
                defer file.close(self.io);
                var buf: [16 * 1024]u8 = undefined;
                var reader = file.reader(self.io, &buf);
                try reader.seekTo(f.offset);
                const sent = try out.sendFileAll(&reader, .limited64(f.length));
                if (sent != f.length) return error.UnexpectedEof;
                try out.flush();
            },
            .upload => |up| {
                defer up.destroy();
                const scratch = try self.allocator.alloc(u8, upload_chunk_bytes);
                defer self.allocator.free(scratch);
                if (up.needsWorker()) up.runBlocking(scratch);
                if (up.stage == .receive) {
                    if (!req.body_deferred) {
                        up.writeBody(req.body);
                    } else if (req.http.head.transfer_encoding != .none or (req.http.head.content_length orelse 0) > 0) {
                        var transfer_buf: [16 * 1024]u8 = undefined;
                        const body = try req.http.readerExpectContinue(&transfer_buf);
                        while (up.stage == .receive) {
                            const n = try body.readSliceShort(scratch);
                            if (n == 0) break;
                            up.writeBody(scratch[0..n]);
                        }
                    }
                    up.finishBody();
                    up.runBlocking(scratch);
                }
                try up.writeResponse(out, false);
                try out.flush();
            },
        }
    }
};

test {
    _ = @import("bridge_http_server_test.zig");
}

test "decodeUrlPath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const decoded = try decodeUrlPath(alloc, "/hello%20world/test%2Ejs");
    try std.testing.expectEqualStrings("/hello world/test.js", decoded);

    // Fast path returns the exact input slice without copying.
    const plain = "/plain/path.js";
    const borrowed = try decodeUrlPath(alloc, plain);
    try std.testing.expectEqual(plain.ptr, borrowed.ptr);
}

test "bridge_http_server: isPathAllowed access control" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const allowed = [_][]const u8{"/tmp/custom_allowed"};
    var fs = try BridgeHttpServer.init(alloc, io, .{
        .origin = "http://localhost:0",
        .assets = .{ .disk = "demos/install_demo/hello" },
        .working_dir = "demos/install_demo",
        .allowed_paths = &allowed,
    });
    defer fs.deinit();

    const cwd = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd);

    const valid_child = try std.fs.path.resolve(alloc, &[_][]const u8{ cwd, "demos/install_demo", "hello", "index.html" });
    defer alloc.free(valid_child);
    try std.testing.expect(fs.isPathAllowed(valid_child));

    const valid_shared = try std.fs.path.resolve(alloc, &[_][]const u8{ cwd, "demos/install_demo", "icon.svg" });
    defer alloc.free(valid_shared);
    try std.testing.expect(fs.isPathAllowed(valid_shared));

    const valid_custom = try std.fs.path.resolve(alloc, &[_][]const u8{"/tmp/custom_allowed/extra.js"});
    defer alloc.free(valid_custom);
    try std.testing.expect(fs.isPathAllowed(valid_custom));

    // Forbidden paths outside working_dir and allowed paths
    try std.testing.expect(!fs.isPathAllowed("/etc/passwd"));
    try std.testing.expect(!fs.isPathAllowed("/tmp/secret.txt"));
}

test "bridge_http_server: injectShim inserts the configured markup after <head>" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fs = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:8080", .assets = .{ .disk = "." } });
    defer fs.deinit();

    const sample_html = "<!DOCTYPE html><html><head><title>Test</title></head><body><h1>Hello</h1></body></html>";

    // No injection configured: HTML is returned unchanged.
    const plain = try fs.injectShim(sample_html);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(sample_html, plain);

    fs.html_injection = try alloc.dupe(u8, "<script src=\"/x.js\"></script>");
    const injected = try fs.injectShim(sample_html);
    defer alloc.free(injected);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<head><script src=\"/x.js\"></script><title>") != null);
}

test "bridge_http_server: stop wakes accept from a thread sandboxed against TCP connect" {
    // Regression: standalone App.deinit runs on the Landlocked main thread, so
    // the loopback wake-up connect was denied and the process never exited.
    if (platform.sandbox.abiVersion() < 4) return error.SkipZigTest;
    const io = std.testing.io;
    const server = try BridgeHttpServer.init(std.testing.allocator, io, .{ .origin = "http://localhost", .assets = .{ .disk = "." } });
    defer server.deinit();

    const Ctx = struct {
        server: *BridgeHttpServer,
        returned: std.atomic.Value(bool) = .init(false),
        fn serve(ctx: *@This()) void {
            ctx.server.run() catch {};
            ctx.returned.store(true, .release);
        }
        fn stopSandboxed(ctx: *@This()) void {
            _ = platform.sandbox.apply(.{ .read_paths = &.{"/"} }) catch return;
            ctx.server.stop();
        }
    };
    var ctx: Ctx = .{ .server = server };
    const serving = try std.Thread.spawn(.{}, Ctx.serve, .{&ctx});
    const time = @import("../util/time.zig");
    time.setIo(io);
    time.sleepMs(50); // let it block in accept
    const stopper = try std.Thread.spawn(.{}, Ctx.stopSandboxed, .{&ctx});
    stopper.join();
    var waited_ms: u32 = 0;
    while (!ctx.returned.load(.acquire) and waited_ms < 2000) : (waited_ms += 10) time.sleepMs(10);
    const woke = ctx.returned.load(.acquire);
    // Unstick a failed run from this (unsandboxed) thread so the test can end.
    if (!woke) {
        if (Socket.connect(io, "127.0.0.1", server.port)) |sock| sock.close(io) else |_| {}
    }
    serving.join();
    try std.testing.expect(woke);
}

test "bridge_http_server: default middleware is the file server only" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fs = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = "." } });
    defer fs.deinit();

    try std.testing.expectEqual(@as(usize, 0), fs.middlewares.items.len);
    try fs.addDefaultMiddleware();
    try fs.addDefaultMiddleware(); // idempotent
    try std.testing.expectEqual(@as(usize, 1), fs.middlewares.items.len);
    try std.testing.expectEqualStrings("file_server", fs.middlewares.items[0].name);
}

test "bridge_http_server: cached request arena reuses and caps retained memory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fs = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = "." } });
    defer fs.deinit();

    // Unused arenas are not cached.
    var empty = fs.acquireRequestArena();
    fs.releaseRequestArena(&empty);
    try std.testing.expect(fs.cached_arena == null);

    // Oversized allocation is shrunk on release and the warm arena is reused.
    var a1 = fs.acquireRequestArena();
    _ = try a1.allocator().alloc(u8, arena_retain_limit * 2);
    fs.releaseRequestArena(&a1);
    try std.testing.expect(fs.cached_arena != null);

    // Concurrent request gets its own temporary arena and frees it on release.
    var a2 = fs.acquireRequestArena();
    try std.testing.expect(fs.cached_arena == null);
    try std.testing.expect(a2.queryCapacity() > 0);
    try std.testing.expect(a2.queryCapacity() <= arena_retain_limit);

    var a3 = fs.acquireRequestArena();
    _ = try a3.allocator().alloc(u8, 128);
    fs.releaseRequestArena(&a2);
    fs.releaseRequestArena(&a3);
    try std.testing.expect(fs.cached_arena != null);
}
