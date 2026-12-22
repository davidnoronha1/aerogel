//! Non-blocking RFC 6455 server-side WebSocket connection for the daemon's
//! single-threaded `poll()` event loop. Zero threads per connection.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const frame = @import("../net/ws_frame.zig");

const Opcode = frame.Opcode;

pub const WsConn = struct {
    allocator: std.mem.Allocator,
    id: u64,
    fd: platform.Handle,
    bridge: *BridgeServer,
    authenticated: bool = false,
    closed: bool = false,

    decoder: frame.Decoder = .{},

    tx_buf: std.ArrayList(u8) = .empty,
    tx_pos: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        id: u64,
        fd: platform.Handle,
        leftover: []const u8,
        bridge: *BridgeServer,
    ) !*WsConn {
        platform.handle.setNonBlocking(fd);
        const self = try allocator.create(WsConn);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .id = id,
            .fd = fd,
            .bridge = bridge,
        };
        try self.decoder.feed(allocator, leftover);
        return self;
    }

    pub fn hasPendingWrite(self: *const WsConn) bool {
        return self.tx_pos < self.tx_buf.items.len;
    }

    pub fn queueFrame(self: *WsConn, opcode: Opcode, payload: []const u8) !void {
        if (self.closed) return;
        try frame.appendFrame(self.allocator, &self.tx_buf, opcode, payload);
        self.flushWritable();
    }

    pub fn queueRawEncoded(self: *WsConn, encoded: []const u8) !void {
        if (self.closed or encoded.len == 0) return;
        try self.tx_buf.appendSlice(self.allocator, encoded);
        self.flushWritable();
    }

    pub fn flushWritable(self: *WsConn) void {
        while (self.tx_pos < self.tx_buf.items.len) {
            const avail = self.tx_buf.items[self.tx_pos..];
            const n = platform.handle.write(self.fd, avail) catch |err| {
                if (err == error.WouldBlock) return;
                self.closed = true;
                return;
            };
            if (n == 0) {
                self.closed = true;
                return;
            }
            self.tx_pos += @intCast(n);
        }
        if (self.tx_pos > 0) {
            self.tx_buf.clearRetainingCapacity();
            self.tx_pos = 0;
        }
    }

    /// Read available bytes from `fd` and process every complete frame.
    pub fn onReadable(self: *WsConn) void {
        if (self.closed) return;
        var temp: [8192]u8 = undefined;
        while (true) {
            const n = platform.handle.read(self.fd, &temp) catch |err| {
                if (err == error.WouldBlock) break;
                self.closed = true;
                return;
            };
            if (n == 0) {
                self.closed = true;
                return;
            }
            self.decoder.feed(self.allocator, temp[0..@intCast(n)]) catch {
                self.closed = true;
                return;
            };
            self.processBufferedFrames();
            if (self.closed) return;
        }
    }

    /// Handle every complete message received so far.
    pub fn processBufferedFrames(self: *WsConn) void {
        while (!self.closed) {
            const msg = self.decoder.next(self.allocator) catch {
                self.closed = true;
                return;
            } orelse return;
            self.handleMessage(msg);
        }
    }

    /// Takes ownership of `msg.data`.
    fn handleMessage(self: *WsConn, msg: frame.Message) void {
        if (self.authenticated and msg.opcode == .binary) {
            return self.bridge.handleFrame(.{ .loop = self.id }, msg.data);
        }
        defer self.allocator.free(msg.data);
        switch (msg.opcode) {
            .ping => self.queueFrame(.pong, msg.data) catch {},
            .connection_close => self.reject(),
            .text, .binary => if (!self.authenticated) self.authenticate(msg),
            else => {},
        }
    }

    fn reject(self: *WsConn) void {
        self.queueFrame(.connection_close, &.{}) catch {};
        self.closed = true;
    }

    fn authenticate(self: *WsConn, msg: frame.Message) void {
        const manifest = self.bridge.greet(msg) catch return self.reject();
        defer self.allocator.free(manifest);
        self.queueFrame(.text, manifest) catch {
            self.closed = true;
            return;
        };
        self.authenticated = true;
    }

    pub fn deinit(self: *WsConn) void {
        if (self.authenticated) {
            self.bridge.removePeer(.{ .loop = self.id });
        }
        if (platform.handle.isValid(self.fd)) {
            platform.handle.close(self.fd);
            self.fd = platform.invalid_handle;
        }
        self.decoder.deinit(self.allocator);
        self.tx_buf.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};
