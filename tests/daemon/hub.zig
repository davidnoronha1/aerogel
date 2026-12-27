//! Tests of the daemon's channel hub (`--hub`).

const std = @import("std");
const testing = std.testing;
const platform = @import("../../src-zig/platform/platform.zig");
const hub_mod = @import("../../src-zig/daemon/hub.zig");
const client_mod = @import("../../src-zig/daemon/client.zig");
const test_http = @import("../support/http.zig");

test "hub: channel names" {
    try testing.expect(hub_mod.isValidChannel("tabs"));
    try testing.expect(hub_mod.isValidChannel("now-playing.v2_x"));
    try testing.expect(!hub_mod.isValidChannel(""));
    try testing.expect(!hub_mod.isValidChannel("."));
    try testing.expect(!hub_mod.isValidChannel(".."));
    try testing.expect(!hub_mod.isValidChannel("a/b"));
    try testing.expect(!hub_mod.isValidChannel("a b"));
    const too_long: [65]u8 = @splat('x');
    try testing.expect(!hub_mod.isValidChannel(&too_long));
    try testing.expectEqualStrings("tabs", hub_mod.extractChannel("/_hub/tabs").?);
    try testing.expect(hub_mod.extractChannel("/_hub/") == null);
    try testing.expect(hub_mod.extractChannel("/other/tabs") == null);
}

test "hub: only loopback Host headers for the hub's own port" {
    try testing.expect(hub_mod.isLoopbackHost("127.0.0.1:47311", 47311));
    try testing.expect(hub_mod.isLoopbackHost("LOCALHOST:47311", 47311));
    try testing.expect(!hub_mod.isLoopbackHost("127.0.0.1:47312", 47311));
    try testing.expect(!hub_mod.isLoopbackHost("evil.example:47311", 47311));
    try testing.expect(!hub_mod.isLoopbackHost(null, 47311));
}

test "hub: origin and token checks" {
    const open: hub_mod.Options = .{};
    try testing.expect(hub_mod.isAuthorized(open, "chrome-extension://abc", null));
    try testing.expect(!hub_mod.isAuthorized(open, "https://example.com", null));
    try testing.expect(!hub_mod.isAuthorized(open, "null", null));
    try testing.expect(hub_mod.isAuthorized(open, null, null));

    const listed: hub_mod.Options = .{ .origin = "chrome-extension://abc, chrome-extension://def" };
    try testing.expect(hub_mod.isAuthorized(listed, "chrome-extension://def", null));
    try testing.expect(!hub_mod.isAuthorized(listed, "chrome-extension://xyz", null));

    const tokened: hub_mod.Options = .{ .token = "s3cret" };
    try testing.expect(!hub_mod.isAuthorized(tokened, null, null));
    try testing.expect(!hub_mod.isAuthorized(tokened, null, "Bearer nope"));
    try testing.expect(hub_mod.isAuthorized(tokened, null, "Bearer s3cret"));
}

test "hub: AEROGEL_HUB asks autostarted daemons for the hub" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expect(!client_mod.hubRequested(&env));
    try env.put("AEROGEL_HUB", "0");
    try testing.expect(!client_mod.hubRequested(&env));
    try env.put("AEROGEL_HUB", "");
    try testing.expect(!client_mod.hubRequested(&env));
    try env.put("AEROGEL_HUB", "1");
    try testing.expect(client_mod.hubRequested(&env));
}

/// Polls a hub server on its own thread, the way the daemon's loop does.
const Runner = struct {
    server: *hub_mod.Server,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Runner) void {
        var fds: std.ArrayList(platform.event.PollFd) = .empty;
        defer fds.deinit(testing.allocator);
        while (!self.stop.load(.acquire)) {
            self.server.sweep();
            fds.clearRetainingCapacity();
            self.server.appendPollFds(&fds) catch return;
            _ = platform.event.poll(fds.items, 20) catch continue;
            self.server.processReady(fds.items);
        }
    }
};

test "hub: own listener stores and returns channel values" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Port 0: any free port, so the test never collides with a real hub.
    const server = try hub_mod.Server.init(alloc, io, 0, .{});
    var runner: Runner = .{ .server = server };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    defer {
        runner.stop.store(true, .release);
        thread.join();
        server.deinit();
    }
    const port = server.port;
    try testing.expect(port != 0);

    var host_buf: [32]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_buf, "127.0.0.1:{d}", .{port});

    // Empty channel reads as null.
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_hub/tabs HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{host});
        defer alloc.free(req);
        const resp = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
        try testing.expectEqualStrings("null", test_http.body(resp));
    }

    // PUT stores the value, GET returns it.
    {
        const body = "{\"tabs\":[1,2]}";
        const req = try std.fmt.allocPrint(alloc, "PUT /_hub/tabs HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ host, body.len, body });
        defer alloc.free(req);
        const resp = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
    }
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_hub/tabs HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{host});
        defer alloc.free(req);
        const resp = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(resp);
        try testing.expectEqualStrings("{\"tabs\":[1,2]}", test_http.body(resp));
    }

    // Web pages and other hosts are refused; only /_hub/ is served.
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_hub/tabs HTTP/1.1\r\nHost: {s}\r\nOrigin: https://evil.example\r\nConnection: close\r\n\r\n", .{host});
        defer alloc.free(req);
        const resp = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 403 "));
    }
    {
        const resp = try test_http.exchange(alloc, io, port, "GET /_hub/tabs HTTP/1.1\r\nHost: evil.example\r\nConnection: close\r\n\r\n");
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 403 "));
    }
    {
        const req = try std.fmt.allocPrint(alloc, "GET /index.html HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{host});
        defer alloc.free(req);
        const resp = try test_http.exchange(alloc, io, port, req);
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 404 "));
    }
}
