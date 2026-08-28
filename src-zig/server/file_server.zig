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

pub const AssetSource = union(enum) {
    disk: []const u8,
    package: *PackageReader,
};

pub const FileServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    origin: []const u8,
    assets: AssetSource,
    bridge: ?*BridgeServer,
    listener: ?Listener = null,
    running: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        port: u16,
        origin: []const u8,
        assets: AssetSource,
        bridge: ?*BridgeServer,
    ) !*FileServer {
        const self = try allocator.create(FileServer);
        errdefer allocator.destroy(self);

        const owned_assets: AssetSource = switch (assets) {
            .disk => |d| .{ .disk = try allocator.dupe(u8, d) },
            .package => |p| .{ .package = p },
        };
        errdefer switch (owned_assets) {
            .disk => |d| allocator.free(d),
            .package => {},
        };

        const owned_origin = try allocator.dupe(u8, origin);
        errdefer allocator.free(owned_origin);

        const listener = try Listener.bindAndListen(io, port);

        self.* = FileServer{
            .allocator = allocator,
            .io = io,
            .port = listener.port,
            .origin = owned_origin,
            .assets = owned_assets,
            .bridge = bridge,
            .listener = listener,
            .running = true,
        };
        log_mod.logger.info("Static file server listening on http://127.0.0.1:{d}", .{self.port});
        return self;
    }

    pub fn deinit(self: *FileServer) void {
        self.stop();
        self.allocator.free(self.origin);
        switch (self.assets) {
            .disk => |d| self.allocator.free(d),
            .package => {},
        }
        self.allocator.destroy(self);
    }

    pub fn start(self: *FileServer) !void {
        if (self.running) return;
        const listener = try Listener.bindAndListen(self.io, self.port);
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
    }

    pub fn run(self: *FileServer) !void {
        while (self.running) {
            const listener = if (self.listener) |*l| l else break;
            const sock = listener.accept(self.io) catch |err| {
                if (!self.running) break;
                log_mod.logger.warn("accept error: {any}", .{err});
                continue;
            };

            var thread = std.Thread.spawn(.{}, handleConnectionWorker, .{ self, sock }) catch {
                self.handleConnection(sock) catch {};
                continue;
            };
            thread.detach();
        }
    }

    fn handleConnectionWorker(self: *FileServer, sock: Socket) void {
        self.handleConnection(sock) catch {};
    }

    fn handleConnection(self: *FileServer, sock: Socket) !void {
        var buf: [4096]u8 = undefined;
        var req_list = std.array_list.Managed(u8).init(self.allocator);
        defer req_list.deinit();

        var header_end: ?usize = null;
        while (header_end == null) {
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

                if (origin_val) |orig| {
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

            if (std.mem.startsWith(u8, raw_url, bridge_mod.BlobPathPrefix)) {
                const id_str = raw_url[bridge_mod.BlobPathPrefix.len..];
                log_mod.logger.debug("[HTTP] 200 OK: Blob {s}", .{raw_url});
                try br.serveBlob(self.io, sock, id_str, header_text);
                sock.close(self.io);
                return;
            }
        }

        // Aerogel bridge JS shim route
        if (std.mem.eql(u8, raw_url, "/_aerogel/aerogel.js") or std.mem.eql(u8, raw_url, "/_aerogel/shim.js")) {
            if (self.bridge) |br| {
                var bridge_url_buf: [128]u8 = undefined;
                const bridge_url = std.fmt.bufPrint(&bridge_url_buf, "ws://localhost:{d}{s}", .{ self.port, bridge_mod.WsPath }) catch "";
                const js_api = @import("../browser/js_api.zig");
                const shim = js_api.buildJSApiSource(self.allocator, bridge_url, self.origin, &br.secret) catch null;
                if (shim) |s| {
                    defer self.allocator.free(s);
                    log_mod.logger.debug("[HTTP] 200 OK: {s} -> generated bridge shim ({d} bytes)", .{ raw_url, s.len });
                    try self.sendBuffer(sock, "application/javascript", s);
                    return;
                }
            }
        }

        defer sock.close(self.io);

        // Static asset handling
        var rel_path = raw_url;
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
                    const content_type = pkg.getContentType(rel_path) orelse "application/octet-stream";
                    if (is_html or std.mem.eql(u8, content_type, "text/html")) {
                        try self.sendHtml(sock, raw_url, "embedded", data);
                    } else {
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> embedded:{s} ({s}, {d} bytes)", .{ raw_url, rel_path, content_type, data.len });
                        try self.sendBuffer(sock, content_type, data);
                    }
                    return;
                }
            },
            .disk => |base_dir| {
                var full_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const full_path = std.fmt.bufPrint(&full_path_buf, "{s}/{s}", .{ base_dir, rel_path }) catch return;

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
                        try self.sendBuffer(sock, "application/manifest+json", rewritten.items);
                        return;
                    }
                }

                // If HTML file, read and inject shim
                if (is_html) {
                    const html_data_opt = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, .limited(10 * 1024 * 1024)) catch null;
                    if (html_data_opt) |html_data| {
                        defer self.allocator.free(html_data);
                        try self.sendHtml(sock, raw_url, full_path, html_data);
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
                        try self.streamFile(sock, content_type, file, st.size);
                        return;
                    }
                }

                // If not found, try index.html inside directory
                var idx_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const idx_path = std.fmt.bufPrint(&idx_path_buf, "{s}/index.html", .{full_path}) catch return;
                const idx_html_opt = std.Io.Dir.cwd().readFileAlloc(self.io, idx_path, self.allocator, .limited(10 * 1024 * 1024)) catch null;
                if (idx_html_opt) |idx_html| {
                    defer self.allocator.free(idx_html);
                    try self.sendHtml(sock, raw_url, idx_path, idx_html);
                    return;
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
                        log_mod.logger.debug("[HTTP] 200 OK: {s} -> directory listing", .{raw_url});
                        try self.sendBuffer(sock, "text/html", html_list.items);
                        return;
                    }
                }
            },
        }

        log_mod.logger.debug("[HTTP] 404 Not Found: {s}", .{raw_url});
        try sock.writeAll(self.io, "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
    }

    fn sendHtml(self: *FileServer, sock: Socket, raw_url: []const u8, source_desc: []const u8, html: []const u8) !void {
        const injected = if (self.bridge != null) try self.injectShim(html) else try self.allocator.dupe(u8, html);
        defer self.allocator.free(injected);
        log_mod.logger.debug("[HTTP] 200 OK: {s} -> {s} (text/html, {d} bytes)", .{ raw_url, source_desc, injected.len });
        try self.sendBuffer(sock, "text/html", injected);
    }

    fn injectShim(self: *FileServer, html: []const u8) ![]u8 {
        const tag = "<script src=\"/_aerogel/aerogel.js\"></script>";
        if (std.mem.indexOf(u8, html, "/_aerogel/aerogel.js") != null) {
            return try self.allocator.dupe(u8, html);
        }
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

    fn sendBuffer(self: *FileServer, sock: Socket, content_type: []const u8, data: []const u8) !void {
        var res_hdr: [512]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&res_hdr,
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ content_type, data.len },
        );
        try sock.writeAll(self.io, hdr);
        try sock.writeAll(self.io, data);
    }

    fn streamFile(self: *FileServer, sock: Socket, content_type: []const u8, file: *std.Io.File, file_size: u64) !void {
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
