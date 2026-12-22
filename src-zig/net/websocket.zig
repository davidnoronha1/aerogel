const std = @import("std");
const socket_mod = @import("socket.zig");
const Socket = socket_mod.Socket;
const raw_http = @import("raw_http.zig");
const sync = @import("../util/sync.zig");
const platform = @import("../platform/platform.zig");

const WsStd = std.http.Server.WebSocket;
pub const Opcode = WsStd.Opcode;

pub const Message = struct {
    opcode: Opcode,
    data: []u8,
};

pub const WsError = error{
    HandshakeFailed,
    InvalidFrame,
    ConnectionClosed,
    ReadFailed,
    WriteFailed,
    Timeout,
    InvalidUrl,
};

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub fn computeAcceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(WS_GUID);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha.final(&digest);

    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

pub const WebSocket = struct {
    io: std.Io,
    sock: Socket,
    is_client: bool,
    send_lock: sync.Mutex = .{},
    closed: bool = false,
    /// Bytes already read past the HTTP handshake by std.http.Server.
    prebuffer: []const u8 = &.{},
    prebuffer_pos: usize = 0,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8, timeout_ms: i32) !WebSocket {
        const parsed = try raw_http.parseHttpUrl(url);

        const sock = try Socket.connect(io, parsed.host, parsed.port);
        errdefer sock.close(io);

        var raw_key: [16]u8 = undefined;
        try platform.random.fill(&raw_key);
        var b64_key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&b64_key, &raw_key);

        var req_buf: [1024]u8 = undefined;
        const req = try std.fmt.bufPrint(
            &req_buf,
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}:{d}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n\r\n",
            .{ parsed.path, parsed.host, parsed.port, b64_key },
        );

        try sock.writeAll(io, req);

        // Read handshake response
        var res_list = std.array_list.Managed(u8).init(allocator);
        defer res_list.deinit();
        var chunk: [2048]u8 = undefined;
        var header_end: ?usize = null;
        const time_mod = @import("../util/time.zig");
        const start_time = time_mod.milliTimestamp();

        while (header_end == null) {
            const elapsed = time_mod.milliTimestamp() - start_time;
            if (timeout_ms > 0 and elapsed >= timeout_ms) return error.Timeout;
            const remain_to: i32 = if (timeout_ms > 0) @intCast(@max(1, timeout_ms - elapsed)) else 5000;

            const n = sock.readTimeout(io, &chunk, remain_to) catch |err| {
                if (err == error.Timeout) return error.Timeout;
                return error.HandshakeFailed;
            };
            if (n == 0) return error.HandshakeFailed;
            try res_list.appendSlice(chunk[0..n]);

            if (std.mem.indexOf(u8, res_list.items, "\r\n\r\n")) |idx| {
                header_end = idx;
            }
        }

        const hend = header_end orelse return error.HandshakeFailed;
        const header_text = res_list.items[0 .. hend + 4];

        const expected_accept = computeAcceptKey(&b64_key);
        var found_accept = false;
        var h_it = std.http.HeaderIterator.init(header_text);
        while (h_it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Sec-WebSocket-Accept")) {
                if (std.mem.eql(u8, h.value, &expected_accept)) {
                    found_accept = true;
                    break;
                }
            }
        }
        if (!found_accept) return error.HandshakeFailed;

        return WebSocket{
            .io = io,
            .sock = sock,
            .is_client = true,
        };
    }

    /// Wrap a socket after the HTTP 101 handshake has already been sent by
    /// `std.http.Server.Request.respondWebSocket`. `prebuffer` borrows any
    /// bytes the HTTP reader consumed past the request head and must outlive
    /// this `WebSocket` (or until drained).
    pub fn fromUpgraded(io: std.Io, sock: Socket, prebuffer: []const u8) WebSocket {
        return .{
            .io = io,
            .sock = sock,
            .is_client = false,
            .prebuffer = prebuffer,
        };
    }

    fn drainPrebuffer(self: *WebSocket, buf: []u8) usize {
        if (self.prebuffer_pos >= self.prebuffer.len) return 0;
        const avail = self.prebuffer[self.prebuffer_pos..];
        const n = @min(avail.len, buf.len);
        @memcpy(buf[0..n], avail[0..n]);
        self.prebuffer_pos += n;
        if (self.prebuffer_pos == self.prebuffer.len) {
            self.prebuffer = &.{};
            self.prebuffer_pos = 0;
        }
        return n;
    }

    fn readAllExact(self: *WebSocket, buf: []u8) !void {
        const offset = self.drainPrebuffer(buf);
        if (offset < buf.len) {
            try self.sock.readAll(self.io, buf[offset..]);
        }
    }

    fn readSome(self: *WebSocket, buf: []u8) !usize {
        const n = self.drainPrebuffer(buf);
        if (n > 0) return n;
        return self.sock.read(self.io, buf);
    }

    pub fn send(self: *WebSocket, opcode: Opcode, payload: []const u8) !void {
        try self.sendFrame(opcode, payload, true);
    }

    pub fn sendText(self: *WebSocket, text: []const u8) !void {
        try self.send(.text, text);
    }

    pub fn sendBinary(self: *WebSocket, data: []const u8) !void {
        try self.send(.binary, data);
    }

    pub fn sendClose(self: *WebSocket) !void {
        self.send(.connection_close, &.{}) catch {};
    }

    pub fn sendPong(self: *WebSocket, payload: []const u8) !void {
        try self.send(.pong, payload);
    }

    pub fn sendFrame(self: *WebSocket, opcode: Opcode, payload: []const u8, fin: bool) !void {
        self.send_lock.lock();
        defer self.send_lock.unlock();

        if (self.closed) return error.ConnectionClosed;

        var header_buf: [14]u8 = undefined;
        var header_len: usize = 0;

        header_buf[0] = @bitCast(WsStd.Header0{
            .opcode = opcode,
            .fin = fin,
        });
        if (payload.len < 126) {
            header_buf[1] = @bitCast(WsStd.Header1{
                .payload_len = @fromBackingInt(@intCast(payload.len)),
                .mask = self.is_client,
            });
            header_len = 2;
        } else if (payload.len <= 0xFFFF) {
            header_buf[1] = @bitCast(WsStd.Header1{
                .payload_len = .len16,
                .mask = self.is_client,
            });
            std.mem.writeInt(u16, header_buf[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header_buf[1] = @bitCast(WsStd.Header1{
                .payload_len = .len64,
                .mask = self.is_client,
            });
            std.mem.writeInt(u64, header_buf[2..10], @intCast(payload.len), .big);
            header_len = 10;
        }

        try self.sock.writeAll(self.io, header_buf[0..header_len]);

        if (self.is_client) {
            var mask_key: [4]u8 = undefined;
            try platform.random.fill(&mask_key);
            try self.sock.writeAll(self.io, &mask_key);

            var masked_buf: [4096]u8 = undefined;
            var offset: usize = 0;
            while (offset < payload.len) {
                const chunk_len = @min(masked_buf.len, payload.len - offset);
                for (0..chunk_len) |i| {
                    masked_buf[i] = payload[offset + i] ^ mask_key[(offset + i) % 4];
                }
                try self.sock.writeAll(self.io, masked_buf[0..chunk_len]);
                offset += chunk_len;
            }
        } else {
            try self.sock.writeAll(self.io, payload);
        }
    }

    pub fn receiveMessageTimeout(self: *WebSocket, allocator: std.mem.Allocator, timeout_ms: i32) !?Message {
        // Like receiveMessage but returns null on timeout (no data) so caller
        // can flush queued broadcast messages. Used by handleWebSocketConnection
        // to avoid blocking forever on ws.receiveMessage while native pthreads
        // enqueue pipeline_log messages.
        var msg_list = std.array_list.Managed(u8).init(allocator);
        defer msg_list.deinit();
        var initial_opcode: ?Opcode = null;

        while (true) {
            var b01: [2]u8 = undefined;
            if (initial_opcode == null and timeout_ms > 0) {
                const saved_prebuf = self.prebuffer;
                const saved_pos = self.prebuffer_pos;
                var filled = self.drainPrebuffer(&b01);
                if (filled < 2) {
                    const n = self.sock.readTimeout(self.io, b01[filled..], timeout_ms) catch |err| {
                        if (err == error.Timeout) {
                            // Preserve any partial prebuffered byte for the next call.
                            self.prebuffer = saved_prebuf;
                            self.prebuffer_pos = saved_pos;
                            return null;
                        }
                        return err;
                    };
                    if (n == 0) return error.ConnectionClosed;
                    filled += n;
                    if (filled < 2) {
                        try self.sock.readAll(self.io, b01[filled..]);
                    }
                }
            } else {
                try self.readAllExact(&b01);
            }

            const h0: WsStd.Header0 = @bitCast(b01[0]);
            const h1: WsStd.Header1 = @bitCast(b01[1]);
            const fin = h0.fin;
            const op = h0.opcode;
            const is_masked = h1.mask;
            const payload_len: u64 = switch (h1.payload_len) {
                .len16 => blk: {
                    var l2: [2]u8 = undefined;
                    try self.readAllExact(&l2);
                    break :blk std.mem.readInt(u16, &l2, .big);
                },
                .len64 => blk: {
                    var l8: [8]u8 = undefined;
                    try self.readAllExact(&l8);
                    break :blk std.mem.readInt(u64, &l8, .big);
                },
                else => @backingInt(h1.payload_len),
            };
            var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
            if (is_masked) {
                try self.readAllExact(&mask_key);
            }
            const frame_start = msg_list.items.len;
            if (payload_len > 0) {
                var read_remaining = payload_len;
                var chunk_buf: [8192]u8 = undefined;
                var total_read_this_frame: usize = 0;
                while (read_remaining > 0) {
                    const to_read = @min(chunk_buf.len, read_remaining);
                    const n = try self.readSome(chunk_buf[0..to_read]);
                    if (n == 0) return error.ConnectionClosed;
                    if (is_masked) {
                        for (0..n) |i| {
                            chunk_buf[i] ^= mask_key[(total_read_this_frame + i) % 4];
                        }
                    }
                    try msg_list.appendSlice(chunk_buf[0..n]);
                    read_remaining -= n;
                    total_read_this_frame += n;
                }
            }
            switch (op) {
                .ping => {
                    try self.sendPong(msg_list.items[frame_start..]);
                    msg_list.shrinkRetainingCapacity(frame_start);
                    continue;
                },
                .pong => {
                    msg_list.shrinkRetainingCapacity(frame_start);
                    continue;
                },
                .connection_close => {
                    self.sendClose() catch {};
                    return error.ConnectionClosed;
                },
                .text, .binary => {
                    if (initial_opcode == null) initial_opcode = op;
                },
                .continuation => {},
                _ => return error.InvalidFrame,
            }
            if (fin) {
                return Message{
                    .opcode = initial_opcode orelse op,
                    .data = try msg_list.toOwnedSlice(),
                };
            }
            if (initial_opcode == null) initial_opcode = op;
        }
    }

    pub fn receiveMessage(self: *WebSocket, allocator: std.mem.Allocator) !?Message {
        return self.receiveMessageTimeout(allocator, 0);
    }

    pub fn close(self: *WebSocket) void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        if (self.closed) return;
        self.closed = true;
        self.sock.close(self.io);
    }
};
