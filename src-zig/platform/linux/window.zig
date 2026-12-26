//! Layer proxy control channel over a local Unix stream socket (`AF_UNIX`,
//! `SOCK_STREAM`), matching the daemon socket: newline-delimited `message.zig`
//! JSON messages. Registration waits for a reply line before Chromium opens the
//! window; later window updates send one line and close.
const std = @import("std");
const linux = std.os.linux;
const Address = linux.sockaddr.un;

fn address(path: []const u8) !Address {
    var addr: Address = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn socket() !linux.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketCreateFailed;
    return @intCast(rc);
}

fn connectWithDeadline(io: ?std.Io, fd: linux.fd_t, addr: *const Address, timeout_ms: i32) !void {
    const deadline: i64 = if (io) |i| std.Io.Clock.awake.now(i).toMilliseconds() + timeout_ms else 0;
    while (true) {
        switch (linux.errno(linux.connect(fd, addr, @sizeOf(Address)))) {
            .SUCCESS, .ISCONN => return,
            .AGAIN, .ALREADY => {
                var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                const wait: i32 = if (io) |i| @intCast(@max(@as(i64, 1), deadline - std.Io.Clock.awake.now(i).toMilliseconds())) else 200;
                const rc = linux.poll(&pfd, 1, wait);
                if (linux.errno(rc) != .SUCCESS or rc == 0) return error.WindowProxyUnavailable;
                var err_code: i32 = 0;
                var err_len: linux.socklen_t = @sizeOf(i32);
                _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err_code), &err_len);
                if (err_code == 0) return;
                return error.WindowProxyUnavailable;
            },
            .NOENT, .CONNREFUSED, .INTR => {
                if (io) |i| {
                    if (std.Io.Clock.awake.now(i).toMilliseconds() >= deadline) return error.WindowProxyUnavailable;
                    try std.Io.sleep(i, .fromMilliseconds(20), .awake);
                } else return error.WindowProxyUnavailable;
            },
            .ACCES => return error.AccessDenied,
            else => return error.ConnectFailed,
        }
    }
}

fn sendAll(fd: linux.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.sendto(fd, data[off..].ptr, data.len - off, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.SendFailed;
                off += rc;
            },
            .AGAIN => {
                var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                if (linux.poll(&pfd, 1, 1000) <= 0) return error.SendFailed;
            },
            .INTR => continue,
            .ACCES => return error.AccessDenied,
            .PIPE, .CONNRESET => return error.WindowProxyUnavailable,
            else => return error.SendFailed,
        }
    }
}

pub fn sendWindow(path: []const u8, message: []const u8) !void {
    const addr = try address(path);
    const fd = try socket();
    defer _ = linux.close(fd);
    try connectWithDeadline(null, fd, &addr, 0);
    try sendAll(fd, message);
    if (message.len == 0 or message[message.len - 1] != '\n') try sendAll(fd, "\n");
}

pub fn registerWindow(allocator: std.mem.Allocator, io: std.Io, path: []const u8, message: []const u8) ![]u8 {
    var buf: [1024]u8 = undefined;
    return allocator.dupe(u8, try request(io, path, message, 3000, &buf));
}

fn request(io: std.Io, path: []const u8, message: []const u8, timeout_ms: i32, reply: []u8) ![]const u8 {
    const addr = try address(path);
    const fd = try socket();
    defer _ = linux.close(fd);

    try connectWithDeadline(io, fd, &addr, timeout_ms);

    // Do not repeat the request after sending it. A missing reply doesn't
    // tell us whether the proxy already accepted the registration.
    try sendAll(fd, message);
    if (message.len == 0 or message[message.len - 1] != '\n') try sendAll(fd, "\n");

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    var got: usize = 0;
    while (true) {
        const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (remaining <= 0) return error.WindowProxyTimeout;
        const rc = linux.poll(&fds, 1, @intCast(remaining));
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.WindowProxyTimeout,
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (got >= reply.len) return error.ReceiveFailed;
        const n = linux.read(fd, reply[got..].ptr, reply.len - got);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return std.mem.trimEnd(u8, reply[0..got], "\r\n");
                got += n;
                if (std.mem.indexOfScalar(u8, reply[0..got], '\n')) |nl| {
                    return std.mem.trimEnd(u8, reply[0..nl], "\r");
                }
            },
            .AGAIN, .INTR => continue,
            else => return error.ReceiveFailed,
        }
    }
}

test "layer proxy a request gets the reply, an event needs none" {
    const Proxy = struct {
        fn run(listen_fd: linux.fd_t) void {
            for ([_][]const u8{ "first\n", "second\n" }) |response| {
                var fds = [_]linux.pollfd{.{ .fd = listen_fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&fds, 1, 3000) != 1) return;
                const rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
                if (linux.errno(rc) != .SUCCESS) return;
                const conn: linux.fd_t = @intCast(rc);
                defer _ = linux.close(conn);
                var buf: [64]u8 = undefined;
                const n = linux.read(conn, &buf, buf.len);
                if (n <= 0 or !std.mem.eql(u8, std.mem.trimEnd(u8, buf[0..n], "\r\n"), "register")) return;
                _ = linux.sendto(conn, response.ptr, response.len, linux.MSG.NOSIGNAL, null, 0);
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/proxy", .{tmp.sub_path});
    const addr = try address(path);
    const listen_fd = try socket();
    defer _ = linux.close(listen_fd);
    var reply: [16]u8 = undefined;
    try std.testing.expectError(error.WindowProxyUnavailable, request(std.testing.io, path, "register", 20, &reply));

    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(Address))));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(listen_fd, 4)));

    const thread = try std.Thread.spawn(.{}, Proxy.run, .{listen_fd});
    defer thread.join();
    for ([_][]const u8{ "first", "second" }) |expected| {
        const got = try registerWindow(std.testing.allocator, std.testing.io, path, "register");
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }

    try sendWindow(path, "event");
    var fds = [_]linux.pollfd{.{ .fd = listen_fd, .events = linux.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&fds, 1, 1000));
    const conn_rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(conn_rc));
    const conn: linux.fd_t = @intCast(conn_rc);
    defer _ = linux.close(conn);
    var data: [32]u8 = undefined;
    const n = linux.read(conn, &data, data.len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
    try std.testing.expectEqualStrings("event\n", data[0..n]);
}
