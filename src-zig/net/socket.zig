const std = @import("std");
const platform = @import("../platform/platform.zig");
const Io = std.Io;
const net = std.Io.net;

pub const Socket = struct {
    stream: net.Stream,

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
