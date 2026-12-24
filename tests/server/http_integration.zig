//! End-to-end tests of the bridge routes: file grants, HTML injection and the
//! served JS shim.

const std = @import("std");
const platform = @import("../../src-zig/platform/platform.zig");
const bridge_mod = @import("../../src-zig/bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("../../src-zig/server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const js_api = @import("../../src-zig/browser/js_api.zig");
const files_mod = @import("../../src-zig/files/grants.zig");
const test_http = @import("../support/http.zig");

test "bridge_http_server: injects the bridge token into HTML" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br = try BridgeServer.init(alloc, io, null, null);
    defer br.deinit();

    var srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:8080", .assets = .{ .disk = "." }, .bridge = br });
    defer srv.deinit();

    const injected = srv.html_injection.?;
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

    const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
    const loop = try EventLoop.init(alloc, io, srv, br);
    defer loop.stopAndDestroy();
    try loop.startThread();

    const other = try test_http.fetch(alloc, io, srv.port, .{ .path = "/x" });
    defer other.deinit(alloc);
    try std.testing.expectEqualStrings("middleware", other.body);

    const first = try test_http.fetch(alloc, io, srv.port, .{ .path = "/first" });
    defer first.deinit(alloc);
    try std.testing.expectEqualStrings("first", first.body);

    // The shim follows `setOrigin`, and carries the bridge's CSP.
    const shim = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/shim.js" });
    defer shim.deinit(alloc);
    const ws_url = try std.fmt.allocPrint(alloc, "ws://localhost:{d}{s}", .{ srv.port, bridge_mod.WsPath });
    defer alloc.free(ws_url);
    try std.testing.expect(std.mem.indexOf(u8, shim.body, ws_url) != null);
    try std.testing.expectEqualStrings("default-src 'self'", shim.header("Content-Security-Policy").?);

    const post = try test_http.fetch(alloc, io, srv.port, .{ .method = .POST, .path = "/_aerogel/ws" });
    defer post.deinit(alloc);
    try std.testing.expectEqual(.method_not_allowed, post.status);

    const not_upgrade = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/ws" });
    defer not_upgrade.deinit(alloc);
    try std.testing.expectEqual(.bad_request, not_upgrade.status);

    const upgrade = [_]std.http.Header{
        .{ .name = "Connection", .value = "Upgrade" },
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Version", .value = "13" },
        .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" },
    };
    for ([_][]const std.http.Header{
        &upgrade,
        &(upgrade ++ [_]std.http.Header{.{ .name = "Origin", .value = "null" }}),
        &(upgrade ++ [_]std.http.Header{.{ .name = "Origin", .value = "http://evil.example" }}),
    }) |headers| {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/ws", .headers = headers });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.forbidden, r.status);
    }
}

test "bridge_http_server: embedded files, and pages that need the token" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<html><head></head>page</html>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "script" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const right = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const wrong = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    for ([_]server_mod.AssetSource{
        .{ .disk = dir },
        .{ .embedded = &.{
            .{ .path = "index.html", .bytes = "<html><head></head>page</html>" },
            .{ .path = "app.js", .bytes = "script" },
        } },
    }) |assets| {
        const br = try BridgeServer.init(alloc, io, null, null);
        defer br.deinit();
        const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = assets, .bridge = br });
        defer srv.deinit();
        try srv.addDefaultMiddleware();
        srv.page_token = right.*;

        const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
        const loop = try EventLoop.init(alloc, io, srv, br);
        defer loop.stopAndDestroy();
        try loop.startThread();

        for ([_][]const u8{ "/", "/index.html", "/?k=", "/?k=" ++ wrong, "/?x=" ++ right, "/?k=" ++ right ++ "a" }) |path| {
            const refused = try test_http.fetch(alloc, io, srv.port, .{ .path = path });
            defer refused.deinit(alloc);
            try std.testing.expectEqual(.forbidden, refused.status);
            try std.testing.expect(std.mem.indexOf(u8, refused.body, &br.secret) == null);
        }
        const page = try test_http.fetch(alloc, io, srv.port, .{ .path = "/?x=1&k=" ++ right });
        defer page.deinit(alloc);
        try std.testing.expectEqual(.ok, page.status);
        try std.testing.expect(std.mem.indexOf(u8, page.body, &br.secret) != null);
        // Other files hold no secret.
        const script = try test_http.fetch(alloc, io, srv.port, .{ .path = "/app.js" });
        defer script.deinit(alloc);
        try std.testing.expectEqualStrings("script", script.body);
        if (assets == .embedded) {
            const missing = try test_http.fetch(alloc, io, srv.port, .{ .path = "/build.zig" });
            defer missing.deinit(alloc);
            try std.testing.expectEqual(.not_found, missing.status);
        }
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
    try tmp.dir.setFilePermissions(io, "sample.txt", .fromMode(0o640), .{});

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

    const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
    const loop = try EventLoop.init(alloc, io, srv, br);
    defer loop.stopAndDestroy();
    try loop.startThread();

    const rw_path = try std.fmt.allocPrint(alloc, "/_aerogel/file/{s}", .{rw_tok});
    defer alloc.free(rw_path);
    const ro_path = try std.fmt.allocPrint(alloc, "/_aerogel/file/{s}", .{ro_tok});
    defer alloc.free(ro_path);
    const sp_path = try std.fmt.allocPrint(alloc, "/_aerogel/file/{s}", .{sp_tok});
    defer alloc.free(sp_path);

    // 404 unknown token & traversal
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/file/00000000000000000000000000000000" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/file/../etc/passwd" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }

    // 403 disallowed Origin
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{.{ .name = "Origin", .value = "http://evil.example" }} });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.forbidden, r.status);
    }

    // OPTIONS preflight for allowed Origin
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .OPTIONS, .path = rw_path, .headers = &.{.{ .name = "Origin", .value = orig }} });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.no_content, r.status);
        try std.testing.expectEqualStrings(orig, r.header("Access-Control-Allow-Origin").?);
    }

    // 200 full GET (even with Accept-Encoding: gzip -> never compressed!)
    var etag1_owned: []u8 = undefined;
    defer alloc.free(etag1_owned);
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }} });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        try std.testing.expect(r.header("Content-Encoding") == null);
        try std.testing.expectEqualStrings("bytes", r.header("Accept-Ranges").?);
        try std.testing.expectEqualStrings("no-store", r.header("Cache-Control").?);
        try std.testing.expectEqualStrings(initial, r.body);
        etag1_owned = try alloc.dupe(u8, r.header("ETag").?);
    }

    // 304 If-None-Match
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{.{ .name = "If-None-Match", .value = etag1_owned }} });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_modified, r.status);
    }

    // 206 partial range + If-Range match
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{ .{ .name = "Range", .value = "bytes=10-19" }, .{ .name = "If-Range", .value = etag1_owned } } });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.partial_content, r.status);
        try std.testing.expectEqualStrings("bytes 10-19/62", r.header("Content-Range").?);
        try std.testing.expectEqualStrings("ABCDEFGHIJ", r.body);
    }

    // If-Range mismatch -> 200 full
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{ .{ .name = "Range", .value = "bytes=10-19" }, .{ .name = "If-Range", .value = "\"stale\"" } } });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        try std.testing.expectEqualStrings(initial, r.body);
    }

    // 416 unsatisfiable
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path, .headers = &.{.{ .name = "Range", .value = "bytes=999-1000" }} });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.range_not_satisfiable, r.status);
        try std.testing.expectEqualStrings("bytes */62", r.header("Content-Range").?);
    }

    // 403 PUT on read-only grant
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .PUT, .path = ro_path, .headers = &.{.{ .name = "If-Match", .value = etag1_owned }}, .body = "abc" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.forbidden, r.status);
    }

    // 412 PUT without If-Match
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .PUT, .path = rw_path, .body = "abc" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.precondition_failed, r.status);
    }

    // 200 PUT full atomic save (preserving 0o640 mode)
    const replaced = "BASE_PREFIX_0123456789";
    var etag2_owned: []u8 = undefined;
    defer alloc.free(etag2_owned);
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .PUT, .path = rw_path, .headers = &.{.{ .name = "If-Match", .value = etag1_owned }}, .body = replaced });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        etag2_owned = try alloc.dupe(u8, r.header("ETag").?);

        const st = try pfs.stat(file_z.ptr);
        try std.testing.expectEqual(@as(u32, 0o640), st.mode);
    }

    // 409 append PUT with wrong SHA-256
    {
        const bad_sha = "0000000000000000000000000000000000000000000000000000000000000000";
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .PUT, .path = rw_path, .headers = &.{ .{ .name = "If-Match", .value = etag2_owned }, .{ .name = "X-Aerogel-Base-Length", .value = "12" }, .{ .name = "X-Aerogel-Base-Sha256", .value = bad_sha } }, .body = "_END" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.conflict, r.status);
    }

    // 200 append PUT with matching SHA-256 (copy_file_range prefix + new tail)
    {
        var dig: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(replaced[0..12], &dig, .{});
        const good_sha = std.fmt.bytesToHex(dig, .lower);
        const r = try test_http.fetch(alloc, io, srv.port, .{ .method = .PUT, .path = rw_path, .headers = &.{ .{ .name = "If-Match", .value = etag2_owned }, .{ .name = "X-Aerogel-Base-Length", .value = "12" }, .{ .name = "X-Aerogel-Base-Sha256", .value = &good_sha } }, .body = "_APPEND" });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        const disk = try tmp.dir.readFileAlloc(io, "sample.txt", alloc, .limited(1024));
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("BASE_PREFIX__APPEND", disk);
    }

    // 412 GET after external modification
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "EXTERNALLY_MODIFIED" });
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.precondition_failed, r.status);
    }

    // 1 GiB sparse file HEAD + deep range read (bounded memory!)
    {
        const hreq = try std.fmt.allocPrint(alloc, "HEAD {s} HTTP/1.1\r\nConnection: close\r\n\r\n", .{sp_path});
        defer alloc.free(hreq);
        const hr = try test_http.exchange(alloc, io, srv.port, hreq);
        defer alloc.free(hr);
        try std.testing.expect(std.mem.startsWith(u8, hr, "HTTP/1.1 200 "));
        try std.testing.expectEqualStrings("1073741824", test_http.header(hr, "Content-Length").?);
        try std.testing.expectEqual(@as(usize, 0), test_http.body(hr).len);

        const range = try std.fmt.allocPrint(alloc, "bytes={d}-{d}", .{ marker_off, marker_off + marker.len - 1 });
        defer alloc.free(range);
        const rr = try test_http.fetch(alloc, io, srv.port, .{ .path = sp_path, .headers = &.{.{ .name = "Range", .value = range }} });
        defer rr.deinit(alloc);
        try std.testing.expectEqual(.partial_content, rr.status);
        try std.testing.expectEqualStrings(marker, rr.body);
    }

    // Revoke -> 404
    try std.testing.expect(fg.revoke(&rw_tok));
    {
        const r = try test_http.fetch(alloc, io, srv.port, .{ .path = rw_path });
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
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

test "served bridge shim carries no launch args, tokens or paths" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try LaunchFixture.init(alloc, io);
    defer fx.deinit();
    const srv = fx.srv;

    const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
    const loop = try EventLoop.init(alloc, io, srv, fx.br);
    defer loop.stopAndDestroy();
    try loop.startThread();

    // The launch really carries the grant, so the absence below is meaningful.
    try std.testing.expect(std.mem.indexOf(u8, fx.br.launch_args_json.?, fx.token) != null);
    try std.testing.expect(std.mem.indexOf(u8, fx.br.launch_args_json.?, fx.file_abs) != null);

    const r = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/aerogel.js" });
    defer r.deinit(alloc);
    try std.testing.expectEqual(.ok, r.status);
    const body = r.body;
    try std.testing.expect(std.mem.indexOf(u8, body, "launchArgs:null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.token) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, fx.file_abs) == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "secret-notes.txt") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"files\"") == null);

    // The same holds for the gzip-encoded copy.
    const gr = try test_http.fetch(alloc, io, srv.port, .{ .path = "/_aerogel/aerogel.js", .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }} });
    defer gr.deinit(alloc);
    try std.testing.expectEqualStrings("gzip", gr.header("Content-Encoding").?);
}

test "launchArgs from the CDP-injected shim survive the served shim loading (headless Chromium)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try LaunchFixture.init(alloc, io);
    defer fx.deinit();
    const srv = fx.srv;

    const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
    const loop = try EventLoop.init(alloc, io, srv, fx.br);
    defer loop.stopAndDestroy();
    try loop.startThread();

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
