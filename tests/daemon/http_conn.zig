const subject = @import("../../src-zig/daemon/http_conn.zig");
const std = @import("std");
const server_mod = @import("../../src-zig/server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const files_mod = @import("../../src-zig/files/grants.zig");
const compress_mod = @import("../../src-zig/util/compress.zig");
const test_worker = @import("../support/worker.zig");
const write_chunk_bytes = subject.write_chunk_bytes;
const max_head_bytes = subject.max_head_bytes;
const headLength = subject.headLength;
const parseHead = subject.parseHead;
const ChunkedBody = subject.ChunkedBody;
const Engine = subject.Engine;
const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;

const testing = std.testing;
const test_http = @import("../support/http.zig");

fn nowMsTest(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

const StaticFixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    srv: *BridgeHttpServer,
    loop: *EventLoop,
    port: u16,

    fn init(alloc: std.mem.Allocator, io: std.Io) !StaticFixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        errdefer alloc.free(root);
        const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = root } });
        errdefer srv.deinit();
        try srv.addDefaultMiddleware();
        const loop = try EventLoop.init(alloc, io, srv, null);
        loop.engine.worker.stack_size = test_worker.stack_size;
        return .{ .tmp = tmp, .root = root, .srv = srv, .loop = loop, .port = srv.port };
    }

    fn deinit(self: *StaticFixture, alloc: std.mem.Allocator) void {
        self.loop.stopAndDestroy();
        self.srv.deinit();
        alloc.free(self.root);
        self.tmp.cleanup();
    }
};

test "http_conn: sliced file send is byte-identical, for native and small slices" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);

    // 3 MiB + 17 bytes of non-repeating content; .bin is not compressed.
    const size: usize = 3 * 1024 * 1024 + 17;
    const data = try alloc.alloc(u8, size);
    defer alloc.free(data);
    var prng = std.Random.DefaultPrng.init(0xA3_06E1);
    prng.random().bytes(data);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = data });

    // Odd slice size so slice boundaries never line up with anything.
    fx.loop.engine.slice_bytes = 100_003;
    try fx.loop.startThread();

    const resp = try test_http.exchange(alloc, io, fx.port, "GET /big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n");
    defer alloc.free(resp);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
    try testing.expect(std.mem.indexOf(u8, resp, "content-length: 3145745\r\n") != null);
    try testing.expectEqual(size, test_http.body(resp).len);
    try testing.expect(std.mem.eql(u8, data, test_http.body(resp)));

    // HEAD: same head, no body, no deferred file.
    const head = try test_http.exchange(alloc, io, fx.port, "HEAD /big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer alloc.free(head);
    try testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 "));
    try testing.expectEqual(@as(usize, 0), test_http.body(head).len);
}

test "http_conn: a stalled reader does not block a second request" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);

    {
        // 256 MiB sparse file: far more than socket buffers hold.
        var f = try fx.tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "small.txt", .data = "hello from window 2" });
    try fx.loop.startThread();

    // Client 1 asks for the huge file and never reads.
    var stalled = try test_http.connect(io, fx.port);
    defer stalled.close(io);
    try test_http.send(io, &stalled, "GET /huge.bin HTTP/1.1\r\nHost: x\r\n\r\n");
    std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};

    // Client 2 is served promptly.
    const t0 = nowMsTest(io);
    const resp = try test_http.exchange(alloc, io, fx.port, "GET /small.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer alloc.free(resp);
    const elapsed = nowMsTest(io) - t0;
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
    try testing.expectEqualStrings("hello from window 2", test_http.body(resp));
    try testing.expect(elapsed < 1000);
}

test "http_conn: deadlines close slow heads and stalled transfers" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    {
        var f = try fx.tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    fx.loop.engine.header_timeout_ms = 150;
    fx.loop.engine.transfer_timeout_ms = 300;
    try fx.loop.startThread();

    // A head that never completes is closed after the header deadline.
    {
        var s = try test_http.connect(io, fx.port);
        defer s.close(io);
        try test_http.send(io, &s, "GET /never-finished HTTP/1.1\r\nHost: x\r\n");
        const t0 = nowMsTest(io);
        const got = try test_http.readAll(alloc, io, &s);
        defer alloc.free(got);
        const elapsed = nowMsTest(io) - t0;
        try testing.expectEqual(@as(usize, 0), got.len);
        try testing.expect(elapsed >= 100 and elapsed < 3000);
    }

    // A reader that stops reading mid-transfer is closed after the transfer
    // deadline: it receives what was buffered, then EOF, never the whole file.
    {
        var s = try test_http.connect(io, fx.port);
        defer s.close(io);
        try test_http.send(io, &s, "GET /huge.bin HTTP/1.1\r\nHost: x\r\n\r\n");
        std.Io.sleep(io, .fromMilliseconds(1000), .awake) catch {};
        const got = try test_http.readAll(alloc, io, &s);
        defer alloc.free(got);
        try testing.expect(got.len < 256 * 1024 * 1024);
    }

    // Both records are gone.
    var waited: u32 = 0;
    while (fx.loop.engine.connectionCount() != 0 and waited < 100) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(@as(usize, 0), fx.loop.engine.connectionCount());
}

test "http_conn: bad, oversized and body-carrying requests" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.loop.startThread();

    {
        const r = try test_http.exchange(alloc, io, fx.port, "BAD REQUEST\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 400 "));
    }
    {
        var big: [max_head_bytes + 100]u8 = undefined;
        @memset(&big, 'a');
        @memcpy(big[0..20], "GET / HTTP/1.1\r\nX-A:");
        const r = try test_http.exchange(alloc, io, fx.port, &big);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 431 "));
    }
    {
        const r = try test_http.exchange(alloc, io, fx.port, "POST /x HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 413 "));
    }
    {
        // Chunked body to an unknown route: body is read, then 404.
        const r = try test_http.exchange(alloc, io, fx.port, "POST /nothing HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        // Head split across writes.
        var s = try test_http.connect(io, fx.port);
        defer s.close(io);
        try test_http.send(io, &s, "GET /miss");
        std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
        try test_http.send(io, &s, "ing HTTP/1.1\r\nHo");
        std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
        try test_http.send(io, &s, "st: x\r\n\r\n");
        const r = try test_http.readAll(alloc, io, &s);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
}

const GrantRoute = struct {
    fg: *files_mod.FileGrants,

    fn handle(ctx: ?*anyopaque, req: *server_mod.Request, res: *server_mod.Response, next: *const server_mod.Next) anyerror!void {
        const self: *GrantRoute = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.startsWith(u8, req.path, files_mod.FilePathPrefix)) return next.run();
        return self.fg.handleRequest(req, res, req.path[files_mod.FilePathPrefix.len..], "http://localhost:1", false);
    }
};

test "http_conn: streamed chunked PUT with 100-continue saves during a stalled transfer; worker exits when idle" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = "old" });
    {
        var f = try tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    const doc_path = try std.fs.path.join(alloc, &.{ root, "doc.bin" });
    defer alloc.free(doc_path);
    const huge_path = try std.fs.path.join(alloc, &.{ root, "huge.bin" });
    defer alloc.free(huge_path);

    const fg = try files_mod.FileGrants.init(alloc, io);
    defer fg.deinit();
    const doc_tok = try fg.grant(doc_path, .{ .read = true, .write = true });
    const huge_tok = try fg.grant(huge_path, .{ .read = true, .write = false });

    const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = root } });
    defer srv.deinit();
    var route: GrantRoute = .{ .fg = fg };
    try srv.use(&route, GrantRoute.handle);
    const loop = try EventLoop.init(alloc, io, srv, null);
    loop.engine.worker.stack_size = test_worker.stack_size;
    defer loop.stopAndDestroy();
    loop.engine.worker.idle_exit_ms = 150;
    try loop.startThread();
    const port = srv.port;

    // A reader that never reads holds a 256 MiB grant transfer open.
    var stalled = try test_http.connect(io, port);
    defer stalled.close(io);
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{huge_tok});
        defer alloc.free(req);
        try test_http.send(io, &stalled, req);
    }

    // Current ETag.
    const etag = blk: {
        const req = try std.fmt.allocPrint(alloc, "HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{doc_tok});
        defer alloc.free(req);
        const r = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        break :blk try alloc.dupe(u8, test_http.header(r, "ETag").?);
    };
    defer alloc.free(etag);

    // 6 MiB in 64 KiB chunks: never buffered whole by the daemon.
    const chunk_len: usize = 64 * 1024;
    const chunks: usize = 96;
    var expected = try alloc.alloc(u8, chunk_len * chunks);
    defer alloc.free(expected);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(expected);

    var s = try test_http.connect(io, port);
    defer s.close(io);
    {
        const head = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nIf-Match: {s}\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n", .{ doc_tok, etag });
        defer alloc.free(head);
        try test_http.send(io, &s, head);
        var i: usize = 0;
        while (i < chunks) : (i += 1) {
            var size_line: [16]u8 = undefined;
            try test_http.send(io, &s, try std.fmt.bufPrint(&size_line, "{x}\r\n", .{chunk_len}));
            try test_http.send(io, &s, expected[i * chunk_len .. (i + 1) * chunk_len]);
            try test_http.send(io, &s, "\r\n");
        }
        try test_http.send(io, &s, "0\r\n\r\n");
    }
    const resp = try test_http.readAll(alloc, io, &s);
    defer alloc.free(resp);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 "));
    const disk = try tmp.dir.readFileAlloc(io, "doc.bin", alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(disk);
    try testing.expect(std.mem.eql(u8, expected, disk));

    // A counted PUT leaves the connection usable for the next request.
    {
        var k = try test_http.connect(io, port);
        defer k.close(io);
        var kbuf: [4096]u8 = undefined;
        var kreader = k.reader(io, &kbuf);
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nX-Aerogel-Force: 1\r\nContent-Length: {d}\r\n\r\n{s}HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{ doc_tok, chunk_len, expected[0..chunk_len], doc_tok });
        defer alloc.free(req);
        try test_http.send(io, &k, req);
        const put = try testReadResponse(alloc, &kreader.interface, false);
        defer alloc.free(put);
        try testing.expect(std.mem.startsWith(u8, put, "HTTP/1.1 200 "));
        const next = try testReadResponse(alloc, &kreader.interface, true);
        defer alloc.free(next);
        try testing.expect(std.mem.startsWith(u8, next, "HTTP/1.1 200 "));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = expected });

    // The save used the worker, which exits once idle; only ever one thread.
    try testing.expectEqual(@as(u32, 1), loop.engine.worker.starts);
    var waited: u32 = 0;
    while (loop.engine.worker.isRunning() and waited < 200) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!loop.engine.worker.isRunning());

    // A stale If-Match is refused with 412 before the body is read.
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nIf-Match: {s}\r\nContent-Length: 5\r\n\r\nhello", .{ doc_tok, etag });
        defer alloc.free(req);
        const r = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 412 "));
    }
    // No temp files left behind.
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
}

/// Read exactly one response (head plus content-length bytes) from a
/// connection that stays open. `carry` holds bytes read past it.
fn testReadResponse(alloc: std.mem.Allocator, r: *std.Io.Reader, head_request: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        try out.appendSlice(alloc, line);
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \r\n"), 10);
        }
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    if (!head_request) try r.appendExact(alloc, &out, length);
    return out.toOwnedSlice(alloc);
}

fn expectEof(r: *std.Io.Reader) !void {
    try testing.expectError(error.EndOfStream, r.takeByte());
}

fn waitForConnections(io: std.Io, engine: *const Engine, want: usize) !void {
    var waited: u32 = 0;
    while (engine.connectionCount() != want and waited < 300) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(want, engine.connectionCount());
}

test "http_conn: keep-alive serves several requests, pipelined ones too, until close" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "second" });
    try fx.loop.startThread();

    var s = try test_http.connect(io, fx.port);
    defer s.close(io);
    var rbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    const r = &reader.interface;

    // One after another, with a HEAD in between.
    for ([_][]const u8{ "GET /a.txt", "HEAD /a.txt", "GET /b.txt" }) |line| {
        var req: [128]u8 = undefined;
        try test_http.send(io, &s, try std.fmt.bufPrint(&req, "{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{line}));
        const resp = try testReadResponse(alloc, r, std.mem.startsWith(u8, line, "HEAD"));
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
        try testing.expect(std.mem.indexOf(u8, resp, "connection: close") == null);
    }

    // Three requests in one write, the first with a body; the last one closes.
    try test_http.send(io, &s, "GET /a.txt HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nbody" ++
        "GET /b.txt HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET /a.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    for ([_][]const u8{ "first", "second", "first" }) |want| {
        const resp = try testReadResponse(alloc, r, false);
        defer alloc.free(resp);
        try testing.expectEqualStrings(want, test_http.body(resp));
    }
    try expectEof(r);
    try waitForConnections(io, &fx.loop.engine, 0);
}

test "http_conn: HTTP/1.0, errors, chunked bodies and idleness end the connection" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    fx.loop.engine.idle_timeout_ms = 200;
    try fx.loop.startThread();

    // testReadAll returns only at EOF, so each of these proves a close.
    for ([_][]const u8{
        "GET /a.txt HTTP/1.0\r\nHost: x\r\n\r\n",
        "GET /missing HTTP/1.1\r\nHost: x\r\n\r\nGET /a.txt HTTP/1.1\r\n\r\n",
        "GET /a.txt HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    }) |req| {
        const t0 = nowMsTest(io);
        const got = try test_http.exchange(alloc, io, fx.port, req);
        defer alloc.free(got);
        try testing.expect(std.mem.indexOf(u8, got, "connection: close\r\n") != null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "HTTP/1."));
        try testing.expect(nowMsTest(io) - t0 < 150);
    }

    // Kept alive, then dropped once idle.
    const t0 = nowMsTest(io);
    const got = try test_http.exchange(alloc, io, fx.port, "GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n");
    defer alloc.free(got);
    try testing.expectEqualStrings("first", test_http.body(got));
    const elapsed = nowMsTest(io) - t0;
    try testing.expect(elapsed >= 150 and elapsed < 3000);
}

test "http_conn: at the cap the longest-idle connection makes room" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    fx.loop.engine.connection_limit = 2;
    try fx.loop.startThread();

    const request = "GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n";
    var old = try test_http.connect(io, fx.port);
    defer old.close(io);
    var old_buf: [1024]u8 = undefined;
    var old_reader = old.reader(io, &old_buf);
    try test_http.send(io, &old, request);
    alloc.free(try testReadResponse(alloc, &old_reader.interface, false));
    std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};

    var newer = try test_http.connect(io, fx.port);
    defer newer.close(io);
    var newer_buf: [1024]u8 = undefined;
    var newer_reader = newer.reader(io, &newer_buf);
    try test_http.send(io, &newer, request);
    alloc.free(try testReadResponse(alloc, &newer_reader.interface, false));
    try waitForConnections(io, &fx.loop.engine, 2);

    const third = try test_http.exchange(alloc, io, fx.port, "GET /a.txt HTTP/1.1\r\nConnection: close\r\n\r\n");
    defer alloc.free(third);
    try testing.expectEqualStrings("first", test_http.body(third));
    try expectEof(&old_reader.interface);
    // The newer one survived.
    try test_http.send(io, &newer, request);
    alloc.free(try testReadResponse(alloc, &newer_reader.interface, false));
}

test "http_conn: first-time gzip runs on the worker, and twice at once is safe" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    var text_buf: [80_000]u8 = undefined;
    for (&text_buf, 0..) |*b, i| b.* = "compress me please. "[i % 20];
    const text: []const u8 = &text_buf;
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.js", .data = text });
    const page = try std.mem.concat(alloc, u8, &.{ "<html><head></head><body>", text, "</body></html>" });
    defer alloc.free(page);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "page.html", .data = page });
    fx.srv.html_injection = try alloc.dupe(u8, "<script>injected()</script>");
    try fx.loop.startThread();

    const request = "GET /a.js HTTP/1.1\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n";
    var one = try test_http.connect(io, fx.port);
    defer one.close(io);
    var two = try test_http.connect(io, fx.port);
    defer two.close(io);
    try test_http.send(io, &one, request);
    try test_http.send(io, &two, request);
    for ([_]*std.Io.net.Stream{ &one, &two }) |s| {
        const resp = try test_http.readAll(alloc, io, s);
        defer alloc.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "content-encoding: gzip\r\n") != null or std.mem.indexOf(u8, resp, "Content-Encoding: gzip\r\n") != null);
        const plain = try compress_mod.decompressGzip(alloc, test_http.body(resp));
        defer alloc.free(plain);
        try testing.expectEqualStrings(text, plain);
    }
    try testing.expect(fx.loop.engine.worker.starts >= 1);

    const html = try test_http.exchange(alloc, io, fx.port, "GET /page.html HTTP/1.1\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n");
    defer alloc.free(html);
    const plain = try compress_mod.decompressGzip(alloc, test_http.body(html));
    defer alloc.free(plain);
    try testing.expect(std.mem.startsWith(u8, plain, "<html><head><script>injected()</script></head>"));
}

test "http_conn: a client vanishing mid-upload leaves the file alone and no temp file" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = "original" });
    const doc_path = try std.fs.path.join(alloc, &.{ root, "doc.bin" });
    defer alloc.free(doc_path);
    const fg = try files_mod.FileGrants.init(alloc, io);
    defer fg.deinit();
    const token = try fg.grant(doc_path, .{ .read = true, .write = true });
    const srv = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://localhost:0", .assets = .{ .disk = root } });
    defer srv.deinit();
    var route: GrantRoute = .{ .fg = fg };
    try srv.use(&route, GrantRoute.handle);
    const loop = try EventLoop.init(alloc, io, srv, null);
    loop.engine.worker.stack_size = test_worker.stack_size;
    defer loop.stopAndDestroy();
    try loop.startThread();

    const chunk = try alloc.alloc(u8, 3 * write_chunk_bytes + 5);
    defer alloc.free(chunk);
    @memset(chunk, 'x');
    var round: usize = 0;
    while (round < 20) : (round += 1) {
        var s = try test_http.connect(io, srv.port);
        defer s.close(io);
        const head = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nX-Aerogel-Force: 1\r\nContent-Length: 10000000\r\n\r\n", .{token});
        defer alloc.free(head);
        try test_http.send(io, &s, head);
        // Sometimes leave at once, sometimes after several chunks.
        if (round % 2 == 0) try test_http.send(io, &s, chunk);
    }
    try waitForConnections(io, &loop.engine, 0);
    var it = tmp.dir.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |_| entries += 1;
    try testing.expectEqual(@as(usize, 1), entries);
    const disk = try tmp.dir.readFileAlloc(io, "doc.bin", alloc, .limited(64));
    defer alloc.free(disk);
    try testing.expectEqualStrings("original", disk);
}

test "http_conn: framing checks on top of std's head parser" {
    const chunked_and_length = "POST /x HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expectError(error.HttpHeadersInvalid, parseHead(chunked_and_length));
    try std.testing.expectError(error.HttpTransferEncodingUnsupported, parseHead("POST /x HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try std.testing.expectError(error.HttpHeadersInvalid, parseHead("POST /x HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"));
    try std.testing.expectEqual(@as(?usize, null), headLength("GET / HTTP/1.1\r\n"));
    try std.testing.expectEqual(@as(?usize, 18), headLength("GET / HTTP/1.1\r\n\r\nGET"));
}

test "http_conn: chunked body across arbitrary splits" {
    const wire = "3;ext=1\r\nabc\r\nA\r\n0123456789\r\n0\r\n\r\n";
    for (1..wire.len) |step| {
        var body: ChunkedBody = .{};
        var got: [13]u8 = undefined;
        var len: usize = 0;
        var start: usize = 0;
        while (start < wire.len and !body.done) : (start += step) {
            var rest: []const u8 = wire[start..@min(start + step, wire.len)];
            while (rest.len > 0 and !body.done) {
                const out = try body.next(rest);
                @memcpy(got[len..][0..out.data.len], out.data);
                len += out.data.len;
                rest = rest[out.consumed..];
            }
        }
        try std.testing.expect(body.done);
        try std.testing.expectEqualStrings("abc0123456789", got[0..len]);
    }
    for ([_][]const u8{ "zz\r\n", "\r\n", "1\r\nab", "ffffffffffffffffff\r\n" }) |bad| {
        var body: ChunkedBody = .{};
        var rest = bad;
        const result = while (rest.len > 0) {
            const out = body.next(rest) catch |err| break err;
            rest = rest[out.consumed..];
        } else {};
        try std.testing.expectError(error.BadChunk, result);
    }
}
