//! Non-blocking RFC 6455 server-side WebSocket connection for the daemon's
//! single-threaded `poll()` event loop. Zero threads per connection.

const std = @import("std");
const builtin = @import("builtin");
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const log_mod = @import("../util/log.zig");

const WsStd = std.http.Server.WebSocket;
pub const Opcode = WsStd.Opcode;

const max_frame_payload: usize = 64 * 1024 * 1024;

pub fn setNonBlocking(fd: std.posix.fd_t) void {
    if (builtin.os.tag == .windows) return;
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    const O_NONBLOCK: c_int = 0o4000;
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | O_NONBLOCK);
}

/// Encode an unmasked server->client WebSocket frame header + payload into `out`.
pub fn appendEncodedFrame(allocator: std.mem.Allocator, out: *std.ArrayList(u8), opcode: Opcode, payload: []const u8) !void {
    var hdr: [10]u8 = undefined;
    var hdr_len: usize = 0;
    hdr[0] = @bitCast(WsStd.Header0{
        .opcode = opcode,
        .fin = true,
    });
    if (payload.len < 126) {
        hdr[1] = @bitCast(WsStd.Header1{
            .payload_len = @fromBackingInt(@intCast(payload.len)),
            .mask = false,
        });
        hdr_len = 2;
    } else if (payload.len <= 0xFFFF) {
        hdr[1] = @bitCast(WsStd.Header1{
            .payload_len = .len16,
            .mask = false,
        });
        std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
        hdr_len = 4;
    } else {
        hdr[1] = @bitCast(WsStd.Header1{
            .payload_len = .len64,
            .mask = false,
        });
        std.mem.writeInt(u64, hdr[2..10], @intCast(payload.len), .big);
        hdr_len = 10;
    }
    try out.appendSlice(allocator, hdr[0..hdr_len]);
    if (payload.len > 0) {
        try out.appendSlice(allocator, payload);
    }
}

pub const WsConn = struct {
    allocator: std.mem.Allocator,
    id: u64,
    fd: std.posix.fd_t,
    bridge: *BridgeServer,
    authenticated: bool = false,
    closed: bool = false,

    rx_buf: std.ArrayList(u8) = .empty,
    rx_pos: usize = 0,
    frag_opcode: ?Opcode = null,
    frag_buf: std.ArrayList(u8) = .empty,

    tx_buf: std.ArrayList(u8) = .empty,
    tx_pos: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        id: u64,
        fd: std.posix.fd_t,
        leftover: []const u8,
        bridge: *BridgeServer,
    ) !*WsConn {
        setNonBlocking(fd);
        const self = try allocator.create(WsConn);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .id = id,
            .fd = fd,
            .bridge = bridge,
        };
        if (leftover.len > 0) {
            try self.rx_buf.appendSlice(allocator, leftover);
        }
        return self;
    }

    pub fn hasPendingWrite(self: *const WsConn) bool {
        return self.tx_pos < self.tx_buf.items.len;
    }

    pub fn queueFrame(self: *WsConn, opcode: Opcode, payload: []const u8) !void {
        if (self.closed) return;
        try appendEncodedFrame(self.allocator, &self.tx_buf, opcode, payload);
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
            const n = std.c.write(self.fd, avail.ptr, avail.len);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                if (err == .AGAIN) return;
                self.closed = true;
                return;
            }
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
            const n = std.c.read(self.fd, &temp, temp.len);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                if (err == .AGAIN) break;
                self.closed = true;
                return;
            }
            if (n == 0) {
                self.closed = true;
                return;
            }
            self.rx_buf.appendSlice(self.allocator, temp[0..@intCast(n)]) catch {
                self.closed = true;
                return;
            };
        }

        self.processBufferedFrames();
    }

    pub fn processBufferedFrames(self: *WsConn) void {
        defer self.compactRxBuf();
        while (!self.closed) {
            const avail = self.rx_buf.items[self.rx_pos..];
            if (avail.len < 2) break;

            const h0: WsStd.Header0 = @bitCast(avail[0]);
            const h1: WsStd.Header1 = @bitCast(avail[1]);
            var off: usize = 2;

            const payload_len: u64 = switch (h1.payload_len) {
                .len16 => blk: {
                    if (avail.len < off + 2) return;
                    const v = std.mem.readInt(u16, avail[off..][0..2], .big);
                    off += 2;
                    break :blk v;
                },
                .len64 => blk: {
                    if (avail.len < off + 8) return;
                    const v = std.mem.readInt(u64, avail[off..][0..8], .big);
                    off += 8;
                    break :blk v;
                },
                else => @backingInt(h1.payload_len),
            };
            if (payload_len > max_frame_payload) {
                self.closed = true;
                return;
            }

            var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
            if (h1.mask) {
                if (avail.len < off + 4) return;
                @memcpy(&mask_key, avail[off..][0..4]);
                off += 4;
            }

            const plen: usize = @intCast(payload_len);
            if (avail.len < off + plen) return;

            const payload_copy = self.allocator.alloc(u8, plen) catch {
                self.closed = true;
                return;
            };
            if (plen > 0) {
                @memcpy(payload_copy, avail[off .. off + plen]);
                if (h1.mask) {
                    for (payload_copy, 0..) |*b, i| {
                        b.* ^= mask_key[i & 3];
                    }
                }
            }
            self.rx_pos += off + plen;

            self.handleFrame(h0.fin, h0.opcode, payload_copy);
        }
    }

    fn compactRxBuf(self: *WsConn) void {
        // Compact rx_buf once drained or past half.
        if (self.rx_pos == self.rx_buf.items.len) {
            self.rx_buf.clearRetainingCapacity();
            self.rx_pos = 0;
        } else if (self.rx_pos > 4096 and self.rx_pos * 2 >= self.rx_buf.items.len) {
            const rem = self.rx_buf.items.len - self.rx_pos;
            std.mem.copyForwards(u8, self.rx_buf.items[0..rem], self.rx_buf.items[self.rx_pos..]);
            self.rx_buf.items.len = rem;
            self.rx_pos = 0;
        }
    }

    fn handleFrame(self: *WsConn, fin: bool, opcode: Opcode, payload_owned: []u8) void {
        switch (opcode) {
            .ping => {
                defer self.allocator.free(payload_owned);
                self.queueFrame(.pong, payload_owned) catch {};
            },
            .pong => {
                self.allocator.free(payload_owned);
            },
            .connection_close => {
                self.allocator.free(payload_owned);
                self.queueFrame(.connection_close, &.{}) catch {};
                self.closed = true;
            },
            .text, .binary, .continuation => {
                if (opcode != .continuation) {
                    self.frag_opcode = opcode;
                    self.frag_buf.clearRetainingCapacity();
                }
                if (fin and self.frag_buf.items.len == 0) {
                    const op = self.frag_opcode orelse opcode;
                    self.frag_opcode = null;
                    self.handleCompleteMessage(op, payload_owned);
                    return;
                }
                self.frag_buf.appendSlice(self.allocator, payload_owned) catch {
                    self.allocator.free(payload_owned);
                    self.closed = true;
                    return;
                };
                self.allocator.free(payload_owned);
                if (fin) {
                    const op = self.frag_opcode orelse .binary;
                    self.frag_opcode = null;
                    const whole = self.frag_buf.toOwnedSlice(self.allocator) catch {
                        self.closed = true;
                        return;
                    };
                    self.handleCompleteMessage(op, whole);
                }
            },
            _ => {
                self.allocator.free(payload_owned);
                self.closed = true;
            },
        }
    }

    fn handleCompleteMessage(self: *WsConn, opcode: Opcode, data: []u8) void {
        if (!self.authenticated) {
            defer self.allocator.free(data);
            if (opcode != .text or !std.mem.eql(u8, std.mem.trim(u8, data, " \r\n\t"), &self.bridge.secret)) {
                log_mod.logger.warn("Bridge client presented invalid token", .{});
                self.queueFrame(.connection_close, &.{}) catch {};
                self.closed = true;
                return;
            }
            log_mod.logger.info("Bridge client authenticated successfully", .{});
            const manifest = self.bridge.buildManifest() catch {
                self.closed = true;
                return;
            };
            defer self.allocator.free(manifest);
            self.queueFrame(.text, manifest) catch {
                self.closed = true;
                return;
            };
            self.authenticated = true;
            self.bridge.sweepExpiredBlobs();
            return;
        }

        if (opcode != .binary) {
            self.allocator.free(data);
            return;
        }
        // Delegate binary bridge frame handling to BridgeServer (takes ownership of `data`).
        self.bridge.handleEventLoopFrame(self.id, data);
    }

    pub fn deinit(self: *WsConn) void {
        if (self.authenticated) {
            self.bridge.removeEventLoopConn(self.id);
        }
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        self.rx_buf.deinit(self.allocator);
        self.frag_buf.deinit(self.allocator);
        self.tx_buf.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};
