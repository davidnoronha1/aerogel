//! End-to-end tests of the bridge routes: file grants, HTML injection and the
//! served JS shim.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const js_api = @import("../browser/js_api.zig");
const files_mod = @import("../files/grants.zig");
const test_http = @import("../util/test_http.zig");

test "bridge_http_server: injects the bridge token into HTML" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br = try BridgeServer.init(alloc, io, null, null);
    defer br.deinit();

    var srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:8080", .assets = .{ .disk = "." }, .bridge = br });
    defer srv.deinit();

    const injected = try srv.injectShim("<!DOCTYPE html><html><head><title>T</title></head><body></body></html>");
    defer alloc.free(injected);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<meta name=\"aerogel-bridge-token\" content=\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, injected, "<script src=\"/_aerogel/aerogel.js\"></script>") != null);
}

test "bridge_http_server: bridge routes win over middleware and check the page's origin" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br = try BridgeServer.init(alloc, io, null, .{ .csp = "default-src 'self'" });
    defer br.deinit();
    const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = "." }, .bridge = br });
    defer srv.deinit();
    const origin = try std.fmt.allocPrint(alloc, "http://localhost:{d}", .{srv.port});
    defer alloc.free(origin);
    try srv.setOrigin(origin);
    const CatchAll = struct {
        fn run(_: ?*anyopaque, _: *server_mod.Request, res: *server_mod.Response, _: *const server_mod.Next) anyerror!void {
            try res.text("middleware");
        }
        fn first(_: ?*anyopaque, req: *server_mod.Request, res: *server_mod.Response, next: *const server_mod.Next) anyerror!void {
            if (!std.mem.eql(u8, req.path, "/first")) return next.run();
            try res.text("first");
        }
    };
    try srv.use(null, CatchAll.run);
    try srv.useFirst(null, CatchAll.first);

    var future = try io.concurrent(ServerRunner.run, .{srv});
    defer {
        srv.stop();
        _ = future.await(io);
    }

    const other = try test_http.exchangeClose(alloc, io, srv.port, "GET /x HTTP/1.1\r\nHost: a\r\n\r\n");
    defer alloc.free(other);
    try std.testing.expectEqualStrings("middleware", test_http.body(other));

    const first = try test_http.exchangeClose(alloc, io, srv.port, "GET /first HTTP/1.1\r\nHost: a\r\n\r\n");
    defer alloc.free(first);
    try std.testing.expectEqualStrings("first", test_http.body(first));

    // The shim follows `setOrigin`, and carries the bridge's CSP.
    const shim = try test_http.exchangeClose(alloc, io, srv.port, "GET /_aerogel/shim.js HTTP/1.1\r\nHost: a\r\n\r\n");
    defer alloc.free(shim);
    const ws_url = try std.fmt.allocPrint(alloc, "ws://localhost:{d}{s}", .{ srv.port, bridge_mod.WsPath });
    defer alloc.free(ws_url);
    try std.testing.expect(std.mem.indexOf(u8, test_http.body(shim), ws_url) != null);
    try std.testing.expectEqualStrings("default-src 'self'", test_http.header(shim, "Content-Security-Policy").?);

    const post = try test_http.exchangeClose(alloc, io, srv.port, "POST /_aerogel/ws HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n");
    defer alloc.free(post);
    try std.testing.expect(std.mem.startsWith(u8, post, "HTTP/1.1 405 "));

    const not_upgrade = try test_http.exchangeClose(alloc, io, srv.port, "GET /_aerogel/ws HTTP/1.1\r\nHost: a\r\n\r\n");
    defer alloc.free(not_upgrade);
    try std.testing.expect(std.mem.startsWith(u8, not_upgrade, "HTTP/1.1 400 "));

    for ([_][]const u8{ "", "Origin: null\r\n", "Origin: http://evil.example\r\n" }) |header| {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/ws HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n{s}\r\n", .{header});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 "));
    }
}

test "originMatches: loopback names are one origin, a daemon app's is its own" {
    const matches = files_mod.originMatches;
    try std.testing.expect(matches("http://localhost:80", "http://127.0.0.1:80"));
    try std.testing.expect(!matches("http://localhost:80", "http://127.0.0.1:81"));
    try std.testing.expect(matches("http://app-a.localhost:80", "http://app-a.localhost:80"));
    for ([_][]const u8{ "http://app-b.localhost:80", "http://127.0.0.1:80", "http://localhost:80", "null" }) |o| {
        try std.testing.expect(!matches("http://app-a.localhost:80", o));
    }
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

    const br = try BridgeServer.init(alloc, io, null, null);
    defer br.deinit();
    br.files = fg;

    var srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:8080", .assets = .{ .disk = dir_abs }, .bridge = br });
    defer srv.deinit();
    try srv.addDefaultMiddleware();
    // Rewrite origin to actual ephemeral port.
    var orig_buf: [64]u8 = undefined;
    const orig = try std.fmt.bufPrint(&orig_buf, "http://localhost:{d}", .{srv.port});
    try srv.setOrigin(orig);

    const http_conn = @import("../daemon/http_conn.zig");
    const ThreadCtx = struct {
        fn run(s: *BridgeHttpServer) void {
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
        const r = try test_http.exchangeClose(alloc, io, srv.port, "GET /_aerogel/file/00000000000000000000000000000000 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        const r = try test_http.exchangeClose(alloc, io, srv.port, "GET /_aerogel/file/../etc/passwd HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }

    // 403 disallowed Origin
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://evil.example\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 "));
    }

    // OPTIONS preflight for allowed Origin
    {
        const req = try std.fmt.allocPrint(alloc, "OPTIONS /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: {s}\r\n\r\n", .{ rw_tok, orig });
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 204 "));
        try std.testing.expectEqualStrings(orig, test_http.header(r, "Access-Control-Allow-Origin").?);
    }

    // 200 full GET (even with Accept-Encoding: gzip -> never compressed!)
    var etag1_owned: []u8 = undefined;
    defer alloc.free(etag1_owned);
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept-Encoding: gzip\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expect(test_http.header(r, "Content-Encoding") == null);
        try std.testing.expectEqualStrings("bytes", test_http.header(r, "Accept-Ranges").?);
        try std.testing.expectEqualStrings("no-store", test_http.header(r, "Cache-Control").?);
        try std.testing.expectEqualStrings(initial, test_http.body(r));
        etag1_owned = try alloc.dupe(u8, test_http.header(r, "ETag").?);
    }

    // 304 If-None-Match
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: {s}\r\n\r\n", .{ rw_tok, etag1_owned });
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 304 "));
    }

    // 206 partial range + If-Range match
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=10-19\r\nIf-Range: {s}\r\n\r\n", .{ rw_tok, etag1_owned });
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 206 "));
        try std.testing.expectEqualStrings("bytes 10-19/62", test_http.header(r, "Content-Range").?);
        try std.testing.expectEqualStrings("ABCDEFGHIJ", test_http.body(r));
    }

    // If-Range mismatch -> 200 full
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=10-19\r\nIf-Range: \"stale\"\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings(initial, test_http.body(r));
    }

    // 416 unsatisfiable
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=999-1000\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 416 "));
        try std.testing.expectEqualStrings("bytes */62", test_http.header(r, "Content-Range").?);
    }

    // 403 PUT on read-only grant
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\nIf-Match: {s}\r\n\r\nabc", .{ ro_tok, etag1_owned });
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 "));
    }

    // 412 PUT without If-Match
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\n\r\nabc", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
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
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        etag2_owned = try alloc.dupe(u8, test_http.header(r, "ETag").?);

        const st = try pfs.stat(file_z.ptr);
        try std.testing.expectEqual(@as(u32, 0o640), st.mode);
    }

    // 409 append PUT with wrong SHA-256
    {
        const bad_sha = "0000000000000000000000000000000000000000000000000000000000000000";
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-Match: {s}\r\nX-Aerogel-Base-Length: 12\r\nX-Aerogel-Base-Sha256: {s}\r\nContent-Length: 4\r\n\r\n_END", .{ rw_tok, etag2_owned, bad_sha });
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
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
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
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
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
        defer alloc.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 412 "));
    }

    // 1 GiB sparse file HEAD + deep range read (bounded memory!)
    {
        const hreq = try std.fmt.allocPrint(alloc, "HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{sp_tok});
        defer alloc.free(hreq);
        const hr = try test_http.exchangeClose(alloc, io, srv.port, hreq);
        defer alloc.free(hr);
        try std.testing.expect(std.mem.startsWith(u8, hr, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("1073741824", test_http.header(hr, "Content-Length").?);
        try std.testing.expectEqual(@as(usize, 0), test_http.body(hr).len);

        const rreq = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes={d}-{d}\r\n\r\n", .{ sp_tok, marker_off, marker_off + marker.len - 1 });
        defer alloc.free(rreq);
        const rr = try test_http.exchangeClose(alloc, io, srv.port, rreq);
        defer alloc.free(rr);
        try std.testing.expect(std.mem.startsWith(u8, rr, "HTTP/1.1 206 "));
        try std.testing.expectEqualStrings(marker, test_http.body(rr));
    }

    // Revoke -> 404
    try std.testing.expect(fg.revoke(&rw_tok));
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{rw_tok});
        defer alloc.free(req);
        const r = try test_http.exchangeClose(alloc, io, srv.port, req);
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
    srv: *BridgeHttpServer,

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

        const br = try BridgeServer.init(alloc, io, null, null);
        errdefer br.deinit();
        br.files = fg;
        br.launch_args_json = launch_json;

        const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:8080", .assets = .{ .disk = dir_abs }, .bridge = br });
        errdefer srv.deinit();
        try srv.addDefaultMiddleware();
        var orig_buf: [64]u8 = undefined;
        const orig = try std.fmt.bufPrint(&orig_buf, "http://127.0.0.1:{d}", .{srv.port});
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
    fn run(s: *BridgeHttpServer) void {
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
    const r = try test_http.exchangeClose(alloc, io, srv.port, req);
    defer alloc.free(r);
    try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
    const body = test_http.body(r);
    try std.testing.expect(std.mem.indexOf(u8, body, "launchArgs:null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.token) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.file_abs) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "secret-notes.txt") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"files\"") == null);

    // The same holds for the gzip-encoded copy.
    const greq = "GET /_aerogel/aerogel.js HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept-Encoding: gzip\r\n\r\n";
    const gr = try test_http.exchangeClose(alloc, io, srv.port, greq);
    defer alloc.free(gr);
    try std.testing.expectEqualStrings("gzip", test_http.header(gr, "Content-Encoding").?);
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
