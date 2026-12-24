//! Layer proxy control channel. Registration gets a reply before Chromium
//! opens the window. Later window updates are one-way datagrams.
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
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketCreateFailed;
    return @intCast(rc);
}

fn send(fd: linux.fd_t, message: []const u8, addr: ?*const Address) !void {
    const rc = linux.sendto(fd, message.ptr, message.len, linux.MSG.NOSIGNAL, @ptrCast(addr), if (addr != null) @sizeOf(Address) else 0);
    switch (linux.errno(rc)) {
        .SUCCESS => if (rc != message.len) return error.SendFailed,
        .AGAIN => return error.WouldBlock,
        .ACCES => return error.AccessDenied,
        .NOENT, .CONNREFUSED => return error.WindowProxyUnavailable,
        else => return error.SendFailed,
    }
}

pub fn sendWindow(path: []const u8, message: []const u8) !void {
    const addr = try address(path);
    const fd = try socket();
    defer _ = linux.close(fd);
    try send(fd, message, &addr);
}

pub fn registerWindow(io: std.Io, path: []const u8, message: []const u8) !void {
    try register(io, path, message, 3000);
}

fn register(io: std.Io, path: []const u8, message: []const u8, timeout_ms: i32) !void {
    const addr = try address(path);
    const fd = try socket();
    defer _ = linux.close(fd);

    // A family-only bind gives us a unique Linux abstract address, released
    // on close. Connecting limits incoming replies to the proxy socket.
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @offsetOf(Address, "path"))) != .SUCCESS)
        return error.BindFailed;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    while (true) {
        switch (linux.errno(linux.connect(fd, &addr, @sizeOf(Address)))) {
            .SUCCESS => break,
            .NOENT, .CONNREFUSED, .INTR => {},
            .ACCES => return error.AccessDenied,
            else => return error.ConnectFailed,
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.WindowProxyUnavailable;
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }

    // Do not repeat the request after sending it. A missing reply doesn't
    // tell us whether the proxy already accepted the registration.
    try send(fd, message, null);
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (remaining <= 0) return error.WindowProxyTimeout;
        const rc = linux.poll(&fds, 1, @intCast(remaining));
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.WindowProxyTimeout,
            .INTR => continue,
            else => return error.PollFailed,
        }
        // Leave a byte for detecting longer messages beginning with "ok".
        var reply: [3]u8 = undefined;
        const n = linux.read(fd, &reply, reply.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (!std.mem.eql(u8, reply[0..n], "ok")) return error.WindowRegistrationRejected;
                return;
            },
            .AGAIN, .INTR => continue,
            else => return error.ReceiveFailed,
        }
    }
}

test "layer proxy accepts only an exact acknowledgement and receives one-way updates" {
    const Proxy = struct {
        fn run(fd: linux.fd_t, addr: Address) void {
            std.Io.sleep(std.testing.io, .fromMilliseconds(40), .awake) catch return;
            if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(Address))) != .SUCCESS) return;
            for ([_][]const u8{ "ok", "error", "okay" }) |response| {
                var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&fds, 1, 3000) != 1) return;
                var from: Address = undefined;
                var len: linux.socklen_t = @sizeOf(Address);
                var buf: [64]u8 = undefined;
                const n = linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &len);
                if (n != 8 or !std.mem.eql(u8, buf[0..n], "register")) return;
                if (linux.sendto(fd, response.ptr, response.len, 0, @ptrCast(&from), len) != response.len) return;
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/proxy", .{tmp.sub_path});
    const addr = try address(path);
    const fd = try socket();
    defer _ = linux.close(fd);
    try std.testing.expectError(error.WindowProxyUnavailable, register(std.testing.io, path, "register", 20));

    const thread = try std.Thread.spawn(.{}, Proxy.run, .{ fd, addr });
    defer thread.join();
    try registerWindow(std.testing.io, path, "register");
    for (0..2) |_| try std.testing.expectError(error.WindowRegistrationRejected, registerWindow(std.testing.io, path, "register"));

    try sendWindow(path, "@id 34 0");
    var data: [32]u8 = undefined;
    const n = linux.read(fd, &data, data.len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
    try std.testing.expectEqualStrings("@id 34 0", data[0..n]);
    try std.testing.expectError(error.WindowProxyTimeout, register(std.testing.io, path, "register", 20));
}
