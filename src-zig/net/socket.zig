const std = @import("std");
const platform = @import("../platform/platform.zig");
const Io = std.Io;
const net = std.Io.net;

pub const SocketError = error{
    SocketCreationFailed,
    BindFailed,
    ListenFailed,
    ConnectFailed,
    AcceptFailed,
    ReadFailed,
    WriteFailed,
    ConnectionClosed,
    Timeout,
    InvalidAddress,
};

pub const Socket = struct {
    stream: net.Stream,

    pub fn connect(io: Io, host: []const u8, port: u16) !Socket {
        const ip4 = if (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost"))
            net.Ip4Address.loopback(port)
        else
            try net.Ip4Address.parse(host, port);

        const addr = net.IpAddress{ .ip4 = ip4 };
        const stream = try addr.connect(io, .{
            .mode = .stream,
            .protocol = .tcp,
        });

        return Socket{
            .stream = stream,
        };
    }

    pub fn read(self: Socket, io: Io, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        var slice = [1][]u8{buf};
        return self.stream.read(io, &slice) catch |err| switch (err) {
            error.ConnectionResetByPeer => return 0,
            else => return error.ReadFailed,
        };
    }

    pub fn readTimeout(self: Socket, io: Io, buf: []u8, timeout_ms: i32) !usize {
        if (buf.len == 0) return 0;
        var slice = [1][]u8{buf};
        const timeout: Io.Timeout = if (timeout_ms > 0)
            .{ .duration = .{
                .raw = .{ .nanoseconds = @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms },
                .clock = .awake,
            } }
        else
            .none;
        const res = io.operateTimeout(.{ .net_read = .{
            .socket_handle = self.stream.socket.handle,
            .data = &slice,
        } }, timeout) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
            else => return error.ReadFailed,
        };
        const read_result = res.net_read catch |err| switch (err) {
            error.ConnectionResetByPeer => return 0,
            else => return error.ReadFailed,
        };
        return read_result.data_len;
    }

    pub fn readAll(self: Socket, io: Io, buf: []u8) !void {
        var total: usize = 0;
        while (total < buf.len) {
            const n = try self.read(io, buf[total..]);
            if (n == 0) return error.ConnectionClosed;
            total += n;
        }
    }

    pub fn write(self: Socket, io: Io, buf: []const u8) !usize {
        if (buf.len == 0) return 0;
        var slice = [1][]const u8{buf};
        const res = io.operate(.{ .net_write = .{
            .socket_handle = self.stream.socket.handle,
            .header = &.{},
            .data = &slice,
            .splat = 1,
        } }) catch return error.WriteFailed;
        return res.net_write catch return error.WriteFailed;
    }

    pub fn writeAll(self: Socket, io: Io, buf: []const u8) !void {
        var total: usize = 0;
        while (total < buf.len) {
            const n = try self.write(io, buf[total..]);
            if (n == 0) return error.WriteFailed;
            total += n;
        }
    }

    pub fn close(self: Socket, io: Io) void {
        self.stream.close(io);
    }
};

pub const Listener = struct {
    server: net.Server,
    port: u16,
    guard: ?platform.Handle = null,

    pub fn bindAndListen(io: Io, port: u16) !Listener {
        const bound = platform.ipc.listenLoopback(port) catch |err| switch (err) {
            error.Unsupported => return bindStd(io, port),
            else => return err,
        };
        return .{
            .server = .{
                .socket = .{ .handle = bound.handle, .address = .{ .ip4 = net.Ip4Address.loopback(bound.port) } },
                .options = undefined, // only read on Windows, which uses `bindStd`
            },
            .port = bound.port,
            .guard = bound.guard,
        };
    }

    fn bindStd(io: Io, port: u16) !Listener {
        const addr = net.IpAddress{ .ip4 = net.Ip4Address.loopback(port) };
        const server = try addr.listen(io, .{});
        return .{ .server = server, .port = server.socket.address.getPort() };
    }

    /// Tries to bind to preferred_port. If preferred_port > 0 and already in use,
    /// tries subsequent ports (preferred_port + 1 ... preferred_port + 50) and then ephemeral port 0.
    pub fn bindAndListenWithFallback(io: Io, preferred_port: u16) !Listener {
        if (preferred_port == 0) {
            return bindAndListen(io, 0);
        }

        if (bindAndListen(io, preferred_port)) |l| {
            return l;
        } else |err| switch (err) {
            error.AddressInUse,
            error.AccessDenied,
            => {
                var p: u32 = @as(u32, preferred_port) + 1;
                const max_port: u32 = @min(65535, @as(u32, preferred_port) + 50);
                while (p <= max_port) : (p += 1) {
                    if (bindAndListen(io, @intCast(p))) |l| {
                        return l;
                    } else |_| {}
                }
                return bindAndListen(io, 0);
            },
            else => return err,
        }
    }

    pub fn accept(self: *Listener, io: Io) !Socket {
        const stream = try self.server.accept(io);
        return Socket{
            .stream = stream,
        };
    }

    pub fn close(self: *Listener, io: Io) void {
        if (self.guard) |g| platform.handle.close(g);
        self.server.deinit(io);
    }
};

pub fn findFreePort(io: Io) u16 {
    var listener = Listener.bindAndListen(io, 0) catch return 9222;
    defer listener.close(io);
    return listener.port;
}

/// The port an app (or the daemon) asks for when none is configured: the same
/// every time for one `key` and user, so the page origin, and with it
/// localStorage, survives restarts. Below the ephemeral ranges.
pub fn stablePort(key: []const u8) u16 {
    var h = std.hash.Wyhash.init(platform.process.effectiveUserId());
    h.update(key);
    return @intCast(20_000 + h.final() % 10_000);
}

test "stablePort is deterministic and below the ephemeral range" {
    try std.testing.expectEqual(stablePort("md-pdf"), stablePort("md-pdf"));
    try std.testing.expect(stablePort("md-pdf") != stablePort("md-dialog"));
    for ([_][]const u8{ "", "a", "md-pdf" }) |k| {
        try std.testing.expect(stablePort(k) >= 20_000 and stablePort(k) < 30_000);
    }
}
