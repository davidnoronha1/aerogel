const std = @import("std");
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const package_mod = @import("../package.zig");
const PackageReader = package_mod.PackageReader;
const mime = @import("../util/mime.zig");
const socket_mod = @import("../net/socket.zig");
const Socket = socket_mod.Socket;
const Listener = socket_mod.Listener;
const ws_mod = @import("../net/websocket.zig");
const WebSocket = ws_mod.WebSocket;
const log_mod = @import("../util/log.zig");
const compress_mod = @import("../util/compress.zig");

const time_mod = @import("../util/time.zig");

pub const AssetSource = union(enum) {
    disk: []const u8,
    package: *PackageReader,
};

fn urlDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const h1 = std.fmt.charToDigit(input[i + 1], 16) catch null;
            const h2 = std.fmt.charToDigit(input[i + 2], 16) catch null;
            if (h1 != null and h2 != null) {
                try out.append((h1.? << 4) | h2.?);
                i += 3;
                continue;
            }
        }
        if (input[i] == '?') break;
        try out.append(input[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}

pub const FileServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    origin: []const u8,
    assets: AssetSource,
    bridge: ?*BridgeServer,
    allowed_roots: std.array_list.Managed([]const u8),
    listener: ?Listener = null,
    running: bool = false,
    tasks: std.Io.Group = .init,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        port: u16,
        origin: []const u8,
        assets: AssetSource,
        bridge: ?*BridgeServer,
        working_dir: ?[]const u8,
        allowed_paths: ?[]const []const u8,
    ) !*FileServer {
        const self = try allocator.create(FileServer);
        errdefer allocator.destroy(self);

        const cwd_path = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd_path);

        const owned_assets: AssetSource = switch (assets) {
            .disk => |d| blk: {
                const abs_d = if (std.fs.path.isAbsolute(d))
                    try std.fs.path.resolve(allocator, &[_][]const u8{d})
                else
                    try std.fs.path.resolve(allocator, &[_][]const u8{ cwd_path, d });
                break :blk .{ .disk = abs_d };
            },
            .package => |p| .{ .package = p },
        };
        errdefer switch (owned_assets) {
            .disk => |d| allocator.free(d),
            .package => {},
        };

        const owned_origin = try allocator.dupe(u8, origin);
        errdefer allocator.free(owned_origin);

        var allowed_roots = std.array_list.Managed([]const u8).init(allocator);
        errdefer {
            for (allowed_roots.items) |r| allocator.free(r);
            allowed_roots.deinit();
        }

        if (working_dir) |wd| {
            const abs_wd = if (std.fs.path.isAbsolute(wd))
                try std.fs.path.resolve(allocator, &[_][]const u8{wd})
            else
                try std.fs.path.resolve(allocator, &[_][]const u8{ cwd_path, wd });
            try allowed_roots.append(abs_wd);
        }

        switch (owned_assets) {
            .disk => |abs_d| {
                const dup_d = try allocator.dupe(u8, abs_d);
                try allowed_roots.append(dup_d);
                if (std.fs.path.dirname(abs_d)) |pdir| {
                    const abs_p = try allocator.dupe(u8, pdir);
                    try allowed_roots.append(abs_p);
                }
            },
            .package => {},
        }

        if (allowed_paths) |paths| {
            for (paths) |p| {
                const abs_p = if (std.fs.path.isAbsolute(p))
                    try std.fs.path.resolve(allocator, &[_][]const u8{p})
                else
                    try std.fs.path.resolve(allocator, &[_][]const u8{ cwd_path, p });
                try allowed_roots.append(abs_p);
            }
        }

        const listener = try Listener.bindAndListenWithFallback(io, port);

        self.* = FileServer{
            .allocator = allocator,
            .io = io,
            .port = listener.port,
            .origin = owned_origin,
            .assets = owned_assets,
            .bridge = bridge,
            .allowed_roots = allowed_roots,
            .listener = listener,
            .running = true,
            .tasks = .init,
        };
        log_mod.logger.info("Static file server listening on http://127.0.0.1:{d}", .{self.port});
        return self;
    }

    pub fn isPathAllowed(self: *const FileServer, abs_target: []const u8) bool {
        for (self.allowed_roots.items) |root| {
            if (std.mem.eql(u8, abs_target, root)) return true;
            if (std.mem.startsWith(u8, abs_target, root)) {
                if (root.len == 0 or root[root.len - 1] == '/' or root[root.len - 1] == '\\') {
                    return true;
                }
                if (abs_target.len > root.len and (abs_target[root.len] == '/' or abs_target[root.len] == '\\')) {
                    return true;
                }
            }
        }
        return false;
    }

    pub fn deinit(self: *FileServer) void {
        self.stop();
        self.allocator.free(self.origin);
        switch (self.assets) {
            .disk => |d| self.allocator.free(d),
            .package => {},
        }
        for (self.allowed_roots.items) |r| {
            self.allocator.free(r);
        }
        self.allowed_roots.deinit();
        self.allocator.destroy(self);
    }

    pub fn start(self: *FileServer) !void {
        if (self.running) return;
        const listener = try Listener.bindAndListenWithFallback(self.io, self.port);
        self.listener = listener;
        self.port = listener.port;
        self.running = true;
        log_mod.logger.info("Static file server listening on http://127.0.0.1:{d}", .{self.port});
    }

    pub fn stop(self: *FileServer) void {
        if (!self.running) return;
        self.running = false;
        const port = self.port;
        if (self.listener) |*l| {
            l.close(self.io);
            self.listener = null;
        }
        // Wake up accept() if blocked
        if (Socket.connect(self.io, "127.0.0.1", port)) |sock| {
            sock.close(self.io);
        } else |_| {}

        // Close any active bridge WebSocket connections so their worker loops terminate
        if (self.bridge) |br| {
            br.closeAllConnections();
        }

        // Cancel and await all concurrent tasks in the group
        self.tasks.cancel(self.io);
    }

    pub fn run(self: *FileServer) !void {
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

    fn handleConnectionWorker(self: *FileServer, sock: Socket) void {
        if (!self.running) {
            sock.close(self.io);
            return;
        }
        self.handleConnection(sock) catch {};
    }

    fn handleConnection(self: *FileServer, sock: Socket) !void {
        var buf: [4096]u8 = undefined;
        var req_list = std.array_list.Managed(u8).init(self.allocator);
        defer req_list.deinit();

        var header_end: ?usize = null;
        while (header_end == null) {
            if (!self.running) {
                sock.close(self.io);
                return;
            }
            const n = try sock.read(self.io, &buf);
            if (n == 0) {
                sock.close(self.io);
                return;
            }
            try req_list.appendSlice(buf[0..n]);
            if (std.mem.indexOf(u8, req_list.items, "\r\n\r\n")) |idx| {
                header_end = idx;
            }
        }

        const hend = header_end.?;
        const header_text = req_list.items[0 .. hend + 4];

        const line_end = std.mem.indexOf(u8, header_text, "\r\n") orelse header_text.len;
        const request_line = header_text[0..line_end];

        var parts = std.mem.splitScalar(u8, request_line, ' ');
        const method = parts.next() orelse "";
        var raw_url = parts.next() orelse "/";

        log_mod.logger.debug("[HTTP] {s} {s}", .{ method, raw_url });

        if (!std.mem.eql(u8, method, "GET")) {
            log_mod.logger.debug("[HTTP] 405 Method Not Allowed: {s} {s}", .{ method, raw_url });
            try sock.writeAll(self.io, "HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\n\r\n");
            sock.close(self.io);
            return;
        }

        // Bridge request routing
        if (self.bridge) |br| {
            if (std.mem.eql(u8, raw_url, bridge_mod.WsPath)) {
                // WebSocket upgrade
                var sec_key: ?[]const u8 = null;
                var origin_val: ?[]const u8 = null;
                var h_it = std.http.HeaderIterator.init(header_text);
                while (h_it.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "Sec-WebSocket-Key")) {
                        sec_key = h.value;
                    } else if (std.ascii.eqlIgnoreCase(h.name, "Origin")) {
                        origin_val = h.value;
                    }
                }

                if (sec_key == null) {
                    log_mod.logger.debug("[HTTP] 400 Bad Request: Missing Sec-WebSocket-Key on {s}", .{raw_url});
                    try sock.writeAll(self.io, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n");
                    sock.close(self.io);
                    return;
                }

                if (br.permissions.strictOrigin) {
                    if (origin_val == null) {
                        log_mod.logger.warn("Rejected bridge connection: missing Origin header", .{});
                        try sock.writeAll(self.io, "HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
                        sock.close(self.io);
                        return;
                    }
                    const orig = origin_val.?;
                    var match = false;
                    if (std.ascii.eqlIgnoreCase(orig, br.origin)) {
                        match = true;
                    } else if (std.mem.startsWith(u8, br.origin, "http://localhost:") and std.mem.startsWith(u8, orig, "http://127.0.0.1:")) {
                        if (std.mem.eql(u8, br.origin["http://localhost:".len..], orig["http://127.0.0.1:".len..])) {
                            match = true;
                        }
                    } else if (std.mem.startsWith(u8, br.origin, "http://127.0.0.1:") and std.mem.startsWith(u8, orig, "http://localhost:")) {
                        if (std.mem.eql(u8, br.origin["http://127.0.0.1:".len..], orig["http://localhost:".len..])) {
                            match = true;
                        }
                    }
                    if (!match) {
                        log_mod.logger.warn("Rejected bridge connection from disallowed origin '{s}' (expected '{s}')", .{ orig, br.origin });
                        try sock.writeAll(self.io, "HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
                        sock.close(self.io);
                        return;
                    }
                } else if (origin_val) |orig| {
                    if (!std.mem.eql(u8, orig, "null") and !std.ascii.eqlIgnoreCase(orig, br.origin)) {
                        log_mod.logger.warn("Rejected bridge connection from origin {s}", .{orig});
                        try sock.writeAll(self.io, "HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
                        sock.close(self.io);
                        return;
                    }
                }

                var ws = try WebSocket.acceptUpgrade(self.io, sock, sec_key.?);
                defer ws.close();
                log_mod.logger.debug("[HTTP] 101 Switching Protocols: WebSocket connected on {s}", .{raw_url});
                try br.handleWebSocketConnection(&ws);
                return;
            }
        }

        defer sock.close(self.io);

        var accept_gzip = false;
        {
            var h_it = std.http.HeaderIterator.init(header_text);
            while (h_it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "Accept-Encoding")) {
                    if (std.mem.indexOf(u8, h.value, "gzip") != null) accept_gzip = true;
                }
            }
        }

        if (self.bridge) |br| {
            if (std.mem.startsWith(u8, raw_url, bridge_mod.BlobPathPrefix)) {
                const id_str = raw_url[bridge_mod.BlobPathPrefix.len..];
                log_mod.logger.debug("[HTTP] 200 OK: Blob {s}", .{raw_url});
                try br.serveBlob(self.io, sock, id_str, header_text);
                return;
            }
        }

        // Aerogel bridge JS shim route
        if (std.mem.eql(u8, raw_url, "/_aerogel/aerogel.js") or std.mem.eql(u8, raw_url, "/_aerogel/shim.js")) {
            if (self.bridge) |br| {
                var bridge_url_buf: [128]u8 = undefined;
                const bridge_url = std.fmt.bufPrint(&bridge_url_buf, "ws://localhost:{d}{s}", .{ self.port, bridge_mod.WsPath }) catch "";
                const js_api = @import("../browser/js_api.zig");
                const shim = js_api.buildJSApiSource(self.allocator, bridge_url, self.origin, null) catch null;
                if (shim) |s| {
                    defer self.allocator.free(s);
                    log_mod.logger.debug("[HTTP] 200 OK: {s} -> generated bridge shim ({d} bytes)", .{ raw_url, s.len });
                    try self.sendBuffer(sock, "application/javascript", s, accept_gzip);
                    return;
                }
                _ = br;
            }
        }

        // Static asset handling
        const decoded_url = urlDecode(self.allocator, raw_url) catch return;
        defer self.allocator.free(decoded_url);

        var rel_path: []const u8 = decoded_url;
        if (std.mem.startsWith(u8, rel_path, "/")) {
            rel_path = rel_path[1..];
        }
        if (rel_path.len == 0 or std.mem.eql(u8, rel_path, "/")) {
            rel_path = "index.html";
        }

        const is_html = std.mem.endsWith(u8, rel_path, ".html") or std.mem.endsWith(u8, rel_path, ".htm");

        // Reject path traversal attempts
        if (std.mem.indexOf(u8, rel_path, "..") != null) {
            log_mod.logger.warn("[HTTP] 403 Forbidden: path traversal attempt: {s}", .{raw_url});
            try sock.writeAll(self.io, "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nForbidden");
            return;
        }

        switch (self.assets) {
            .package => |pkg| {
                const data_opt = pkg.tryGetAsset(rel_path) catch null;
                if (data_opt) |data| {
                    defer self.allocator.free(data);
                    const content_type = mime.getMimeType(std.fs.path.extension(rel_path));
                    if (is_html or std.mem.eql(u8, content_type, "text/html")) {
                        try self.sendHtml(sock, raw_url, "embedded", data, accept_gzip);
                    } else {
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> embedded:{s} ({s}, {d} bytes)", .{ raw_url, rel_path, content_type, data.len });
                        try self.sendBuffer(sock, content_type, data, accept_gzip);
                    }
                    return;
                }
            },
            .disk => |base_dir| {
                var full_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const full_path = std.fmt.bufPrint(&full_path_buf, "{s}/{s}", .{ base_dir, rel_path }) catch return;

                const abs_full = std.fs.path.resolve(self.allocator, &[_][]const u8{full_path}) catch return;
                defer self.allocator.free(abs_full);

                if (!self.isPathAllowed(abs_full)) {
                    log_mod.logger.warn("[HTTP] 403 Forbidden: access control denied read outside allowed roots: {s}", .{abs_full});
                    try sock.writeAll(self.io, "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nForbidden");
                    return;
                }

                // Rewrite manifest.json localhost origin (small JSON file)
                if (std.mem.endsWith(u8, rel_path, "manifest.json")) {
                    const data_opt = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, .limited(64 * 1024)) catch null;
                    if (data_opt) |data| {
                        defer self.allocator.free(data);
                        var rewritten = std.array_list.Managed(u8).init(self.allocator);
                        defer rewritten.deinit();
                        var i: usize = 0;
                        while (i < data.len) {
                            if (std.mem.startsWith(u8, data[i..], "http://localhost:8080")) {
                                try rewritten.appendSlice(self.origin);
                                i += "http://localhost:8080".len;
                            } else {
                                try rewritten.append(data[i]);
                                i += 1;
                            }
                        }
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (application/manifest+json, {d} bytes)", .{ raw_url, full_path, rewritten.items.len });
                        try self.sendBuffer(sock, "application/manifest+json", rewritten.items, accept_gzip);
                        return;
                    }
                }

                // If HTML file, read and inject shim
                if (is_html) {
                    const html_data_opt = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, .limited(10 * 1024 * 1024)) catch null;
                    if (html_data_opt) |html_data| {
                        defer self.allocator.free(html_data);
                        try self.sendHtml(sock, raw_url, full_path, html_data, accept_gzip);
                        return;
                    }
                }

                // Stream file from disk
                var file_opt = std.Io.Dir.cwd().openFile(self.io, full_path, .{}) catch null;
                if (file_opt) |*file| {
                    defer file.close(self.io);
                    const stat = file.stat(self.io) catch null;
                    if (stat) |st| {
                        const ext = std.fs.path.extension(rel_path);
                        const content_type = mime.getMimeType(ext);
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} ({s}, {d} bytes)", .{ raw_url, full_path, content_type, st.size });
                        try self.streamFile(sock, content_type, file, st.size, accept_gzip);
                        return;
                    }
                }

                // Check parent directory for shared assets (e.g. icon.svg, favicon.ico, icon.png at project root)
                if (std.fs.path.dirname(base_dir)) |pdir| {
                    var shared_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const shared_path = std.fmt.bufPrint(&shared_path_buf, "{s}/{s}", .{ pdir, rel_path }) catch null;
                    if (shared_path) |sp| {
                        const abs_shared = std.fs.path.resolve(self.allocator, &[_][]const u8{sp}) catch null;
                        if (abs_shared) |as_path| {
                            defer self.allocator.free(as_path);
                            if (self.isPathAllowed(as_path)) {
                                var shared_file_opt = std.Io.Dir.cwd().openFile(self.io, as_path, .{}) catch null;
                                if (shared_file_opt) |*sfile| {
                                    defer sfile.close(self.io);
                                    const stat = sfile.stat(self.io) catch null;
                                    if (stat) |st| {
                                        const ext = std.fs.path.extension(rel_path);
                                        const content_type = mime.getMimeType(ext);
                                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> shared:{s} ({s}, {d} bytes)", .{ raw_url, as_path, content_type, st.size });
                                        try self.streamFile(sock, content_type, sfile, st.size, accept_gzip);
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }

                // If not found, try index.html inside directory
                var idx_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const idx_path = std.fmt.bufPrint(&idx_path_buf, "{s}/index.html", .{full_path}) catch return;
                const abs_idx = std.fs.path.resolve(self.allocator, &[_][]const u8{idx_path}) catch null;
                if (abs_idx) |ai_path| {
                    defer self.allocator.free(ai_path);
                    if (self.isPathAllowed(ai_path)) {
                        const idx_html_opt = std.Io.Dir.cwd().readFileAlloc(self.io, idx_path, self.allocator, .limited(10 * 1024 * 1024)) catch null;
                        if (idx_html_opt) |idx_html| {
                            defer self.allocator.free(idx_html);
                            try self.sendHtml(sock, raw_url, idx_path, idx_html, accept_gzip);
                            return;
                        }
                    }
                }

                // Try to render a directory listing
                {
                    var list_dir = std.Io.Dir.cwd().openDir(self.io, full_path, .{ .iterate = true }) catch null;
                    if (list_dir) |*ld| {
                        defer ld.close(self.io);
                        var html_list = std.array_list.Managed(u8).init(self.allocator);
                        defer html_list.deinit();
                        try html_list.appendSlice("<!DOCTYPE html><html><head><title>Index</title></head><body><ul>");
                        var lit = ld.iterate();
                        while (try lit.next(self.io)) |entry| {
                            const slash = if (entry.kind == .directory) "/" else "";
                            const item = try std.fmt.allocPrint(self.allocator, "<li><a href='{s}/{s}{s}'>{s}{s}</a></li>", .{ raw_url, entry.name, slash, entry.name, slash });
                            defer self.allocator.free(item);
                            try html_list.appendSlice(item);
                        }
                        try html_list.appendSlice("</ul></body></html>");
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> directory listing ({d} bytes)", .{ raw_url, html_list.items.len });
                        try self.sendBuffer(sock, "text/html; charset=utf-8", html_list.items, accept_gzip);
                        return;
                    }
                }
            },
        }

        if (std.mem.eql(u8, raw_url, "/favicon.ico")) {
            try sock.writeAll(self.io, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n");
            return;
        }

        log_mod.logger.debug("[HTTP] 404 Not Found: {s}", .{raw_url});
        try sock.writeAll(self.io, "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
    }

    fn sendHtml(self: *FileServer, sock: Socket, raw_url: []const u8, source_desc: []const u8, html: []const u8, accept_gzip: bool) !void {
        const injected = if (self.bridge != null) try self.injectShim(html) else try self.allocator.dupe(u8, html);
        defer self.allocator.free(injected);
        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (text/html, {d} bytes)", .{ raw_url, source_desc, injected.len });
        try self.sendBuffer(sock, "text/html", injected, accept_gzip);
    }

    fn injectShim(self: *FileServer, html: []const u8) ![]u8 {
        var tag_buf: [256]u8 = undefined;
        const tag = if (self.bridge) |br|
            try std.fmt.bufPrint(&tag_buf, "<meta name=\"aerogel-bridge-token\" content=\"{s}\"><script src=\"/_aerogel/aerogel.js\"></script>", .{br.secret})
        else
            "<script src=\"/_aerogel/aerogel.js\"></script>";

        if (std.mem.indexOf(u8, html, "<head>")) |idx| {
            const insert_pos = idx + "<head>".len;
            return try std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ html[0..insert_pos], tag, html[insert_pos..] });
        }
        if (std.mem.indexOf(u8, html, "<head ")) |idx| {
            if (std.mem.indexOfPos(u8, html, idx, ">")) |end_idx| {
                const insert_pos = end_idx + 1;
                return try std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ html[0..insert_pos], tag, html[insert_pos..] });
            }
        }
        if (std.mem.indexOf(u8, html, "<html>")) |idx| {
            const insert_pos = idx + "<html>".len;
            return try std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ html[0..insert_pos], tag, html[insert_pos..] });
        }
        return try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ tag, html });
    }

    fn sendBuffer(self: *FileServer, sock: Socket, content_type: []const u8, data: []const u8, accept_gzip: bool) !void {
        const is_compressible = compress_mod.isCompressibleMime(content_type) and data.len > 256;

        if (is_compressible and accept_gzip) {
            if (compress_mod.tryCompressGzip(self.allocator, data)) |gz| {
                defer self.allocator.free(gz);
                var res_hdr: [1024]u8 = undefined;
                var hdr: []const u8 = undefined;
                if (self.bridge != null and self.bridge.?.permissions.csp != null) {
                    hdr = try std.fmt.bufPrint(&res_hdr,
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: {s}\r\n" ++
                            "Content-Security-Policy: {s}\r\n" ++
                            "X-Content-Type-Options: nosniff\r\n" ++
                            "X-Frame-Options: SAMEORIGIN\r\n" ++
                            "Content-Encoding: gzip\r\n" ++
                            "Content-Length: {d}\r\n" ++
                            "Connection: close\r\n\r\n",
                        .{ content_type, self.bridge.?.permissions.csp.?, gz.len },
                    );
                } else {
                    hdr = try std.fmt.bufPrint(&res_hdr,
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: {s}\r\n" ++
                            "X-Content-Type-Options: nosniff\r\n" ++
                            "X-Frame-Options: SAMEORIGIN\r\n" ++
                            "Content-Encoding: gzip\r\n" ++
                            "Content-Length: {d}\r\n" ++
                            "Connection: close\r\n\r\n",
                        .{ content_type, gz.len },
                    );
                }
                try sock.writeAll(self.io, hdr);
                try sock.writeAll(self.io, gz);
                return;
            }
        }

        var res_hdr: [1024]u8 = undefined;
        var hdr: []const u8 = undefined;
        if (self.bridge != null and self.bridge.?.permissions.csp != null) {
            hdr = try std.fmt.bufPrint(&res_hdr,
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: {s}\r\n" ++
                    "Content-Security-Policy: {s}\r\n" ++
                    "X-Content-Type-Options: nosniff\r\n" ++
                    "X-Frame-Options: SAMEORIGIN\r\n" ++
                    "Content-Length: {d}\r\n" ++
                    "Connection: close\r\n\r\n",
                .{ content_type, self.bridge.?.permissions.csp.?, data.len },
            );
        } else {
            hdr = try std.fmt.bufPrint(&res_hdr,
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: {s}\r\n" ++
                    "X-Content-Type-Options: nosniff\r\n" ++
                    "X-Frame-Options: SAMEORIGIN\r\n" ++
                    "Content-Length: {d}\r\n" ++
                    "Connection: close\r\n\r\n",
                .{ content_type, data.len },
            );
        }
        try sock.writeAll(self.io, hdr);
        try sock.writeAll(self.io, data);
    }

    fn streamFile(self: *FileServer, sock: Socket, content_type: []const u8, file: *std.Io.File, file_size: u64, accept_gzip: bool) !void {
        const is_compressible = compress_mod.isCompressibleMime(content_type) and file_size > 256;
        if (is_compressible and accept_gzip and file_size <= 32 * 1024 * 1024) {
            const buf = self.allocator.alloc(u8, @intCast(file_size)) catch null;
            if (buf) |data| {
                defer self.allocator.free(data);
                const n = file.readPositionalAll(self.io, data, 0) catch 0;
                if (n == file_size) {
                    try self.sendBuffer(sock, content_type, data, accept_gzip);
                    return;
                }
            }
        }

        var res_hdr: [512]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&res_hdr,
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ content_type, file_size },
        );
        try sock.writeAll(self.io, hdr);

        var chunk: [16 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (offset < file_size) {
            const to_read = @min(chunk.len, file_size - offset);
            const n = try file.readPositionalAll(self.io, chunk[0..to_read], offset);
            if (n == 0) break;
            try sock.writeAll(self.io, chunk[0..n]);
            offset += n;
        }
    }
};

test "urlDecode" {
    const alloc = std.testing.allocator;
    const res = try urlDecode(alloc, "/hello%20world/test%2Ejs?param=1");
    defer alloc.free(res);
    try std.testing.expectEqualStrings("/hello world/test.js", res);
}

test "file_server: isPathAllowed access control" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const allowed = [_][]const u8{"/tmp/custom_allowed"};
    var fs = try FileServer.init(alloc, io, 0, "http://localhost:0", .{ .disk = "demos/install_demo/hello" }, null, "demos/install_demo", &allowed);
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

test "file_server: injectShim with meta token" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var bridge = try BridgeServer.init(alloc, io, null, "http://localhost:8080", null);
    defer bridge.deinit();

    var fs = try FileServer.init(alloc, io, 0, "http://localhost:8080", .{ .disk = "." }, bridge, null, null);
    defer fs.deinit();

    const sample_html = "<!DOCTYPE html><html><head><title>Test</title></head><body><h1>Hello</h1></body></html>";
    const injected = try fs.injectShim(sample_html);
    defer alloc.free(injected);

    try std.testing.expect(std.mem.indexOf(u8, injected, "<meta name=\"aerogel-bridge-token\" content=\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<script src=\"/_aerogel/aerogel.js\"></script>") != null);
}
