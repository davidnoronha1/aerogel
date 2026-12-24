const subject = @import("../../src-zig/server/bridge_http_server.zig");
const std = @import("std");
const platform = @import("../../src-zig/platform/platform.zig");
const arena_retain_limit = subject.arena_retain_limit;
const decodeUrlPath = subject.decodeUrlPath;
const splitForShim = subject.splitForShim;
const BridgeHttpServer = subject.BridgeHttpServer;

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

test "bridge_http_server: splitForShim splits just after <head>" {
    const split = splitForShim("<!DOCTYPE html><html><head><title>Test</title></head></html>");
    try std.testing.expectEqualStrings("<!DOCTYPE html><html><head>", split.prefix);
    try std.testing.expectEqualStrings("<title>Test</title></head></html>", split.suffix);
}

test "bridge_http_server: EventLoop stops cleanly from a thread sandboxed against TCP connect" {
    // Regression: App.deinit runs on the Landlocked main thread, so waking the
    // server loop must not rely on a loopback TCP connect.
    if (platform.sandbox.abiVersion() < 4) return error.SkipZigTest;
    const io = std.testing.io;
    const server = try BridgeHttpServer.init(std.testing.allocator, io, .{ .origin = "http://localhost", .assets = .{ .disk = "." } });
    defer server.deinit();

    const EventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;
    const loop = try EventLoop.init(std.testing.allocator, io, server, null);
    try loop.startThread();

    const Stopper = struct {
        fn run(l: *EventLoop) void {
            defer l.stopAndDestroy();
            _ = platform.sandbox.apply(.{ .read_paths = &.{"/"} }) catch return;
        }
    };
    const stopper = try std.Thread.spawn(.{}, Stopper.run, .{loop});
    stopper.join();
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
