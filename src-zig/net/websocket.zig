const std = @import("std");
const socket_mod = @import("socket.zig");
const Socket = socket_mod.Socket;
const raw_http = @import("raw_http.zig");
const sync = @import("../util/sync.zig");
const random_mod = @import("../util/random.zig");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
};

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

pub const FrameFlags = packed struct(u8) {
    opcode: Opcode,
    rsv3: bool = false,
    rsv2: bool = false,
    rsv1: bool = false,
    fin: bool,
};

pub const FramePayloadFlags = packed struct(u8) {
    len: u7,
    mask: bool,
};

pub const FrameHeaderSmall = packed struct {
    flags: FrameFlags,
    payload: FramePayloadFlags,
};

pub const FrameHeader16 = packed struct {
    flags: FrameFlags,
    payload: FramePayloadFlags,
    len_be: u16,
};

pub const FrameHeader64 = packed struct {
    flags: FrameFlags,
    payload: FramePayloadFlags,
    len_be: u64,
};

pub const WebSocket = struct {
    io: std.Io,
    sock: Socket,
    is_client: bool,
    send_lock: sync.Mutex = .{},
    closed: bool = false,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8, timeout_ms: i32) !WebSocket {
        const parsed = try raw_http.parseHttpUrl(url);

        const sock = try Socket.connect(io, parsed.host, parsed.port);
        errdefer sock.close(io);

        var raw_key: [16]u8 = undefined;
        random_mod.fillRandomBytes(&raw_key);
        var b64_key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&b64_key, &raw_key);

        var req_buf: [1024]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf,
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

    pub fn acceptUpgrade(io: std.Io, sock: Socket, sec_websocket_key: []const u8) !WebSocket {
        const accept_key = computeAcceptKey(sec_websocket_key);

        var res_buf: [512]u8 = undefined;
        const res = try std.fmt.bufPrint(&res_buf,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept_key},
        );

        try sock.writeAll(io, res);
        return WebSocket{
            .io = io,
            .sock = sock,
            .is_client = false,
        };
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
        self.send(.close, &[_]u8{}) catch {};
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

        const b0: u8 = (if (fin) @as(u8, 0x80) else @as(u8, 0x00)) | @intFromEnum(opcode);
        const mask_bit: u8 = if (self.is_client) 0x80 else 0x00;

        if (payload.len < 126) {
            header_buf[0] = b0;
            header_buf[1] = mask_bit | @as(u8, @intCast(payload.len));
            header_len = 2;
        } else if (payload.len <= 0xFFFF) {
            header_buf[0] = b0;
            header_buf[1] = mask_bit | 126;
            std.mem.writeInt(u16, header_buf[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header_buf[0] = b0;
            header_buf[1] = mask_bit | 127;
            std.mem.writeInt(u64, header_buf[2..10], @intCast(payload.len), .big);
            header_len = 10;
        }

        try self.sock.writeAll(self.io, header_buf[0..header_len]);

        if (self.is_client) {
            var mask_key: [4]u8 = undefined;
            random_mod.fillRandomBytes(&mask_key);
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

        // First header read with timeout
        var b01: [2]u8 = undefined;
        if (timeout_ms > 0) {
            const n = self.sock.readTimeout(self.io, &b01, timeout_ms) catch |err| {
                if (err == error.Timeout) return null;
                return err;
            };
            if (n == 0) return error.ConnectionClosed;
            if (n < 2) {
                // need remaining byte
                self.sock.readAll(self.io, b01[n..2]) catch |err| {
                    return err;
                };
            }
        } else {
            self.sock.readAll(self.io, &b01) catch |err| {
                return err;
            };
        }
        // Process first frame's header already read in b01
        {
            const fin = (b01[0] & 0x80) != 0;
            const op_raw: u4 = @truncate(b01[0] & 0x0F);
            const op: Opcode = @enumFromInt(op_raw);
            const is_masked = (b01[1] & 0x80) != 0;
            var payload_len: u64 = b01[1] & 0x7F;

            if (payload_len == 126) {
                var l2: [2]u8 = undefined;
                try self.sock.readAll(self.io, &l2);
                payload_len = std.mem.readInt(u16, &l2, .big);
            } else if (payload_len == 127) {
                var l8: [8]u8 = undefined;
                try self.sock.readAll(self.io, &l8);
                payload_len = std.mem.readInt(u64, &l8, .big);
            }

            var mask_key: [4]u8 = [4]u8{ 0, 0, 0, 0 };
            if (is_masked) {
                try self.sock.readAll(self.io, &mask_key);
            }

            const frame_start = msg_list.items.len;
            if (payload_len > 0) {
                var read_remaining = payload_len;
                var chunk_buf: [8192]u8 = undefined;
                var total_read_this_frame: usize = 0;
                while (read_remaining > 0) {
                    const to_read = @min(chunk_buf.len, read_remaining);
                    const n = try self.sock.read(self.io, chunk_buf[0..to_read]);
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
                    const ping_payload = msg_list.items[frame_start..];
                    try self.sendPong(ping_payload);
                    msg_list.shrinkRetainingCapacity(frame_start);
                    // fall through to continue reading next frame without returning
                },
                .pong => {
                    msg_list.shrinkRetainingCapacity(frame_start);
                },
                .close => {
                    self.sendClose() catch {};
                    return error.ConnectionClosed;
                },
                .text, .binary => {
                    if (initial_opcode == null) {
                        initial_opcode = op;
                    }
                },
                .continuation => {},
            }

            if (fin) {
                const final_op = initial_opcode orelse op;
                const owned = try msg_list.toOwnedSlice();
                return Message{
                    .opcode = final_op,
                    .data = owned,
                };
            }
            // not fin — continue reading continuation frames (blocking)
            initial_opcode = initial_opcode orelse op;
        }

        while (true) {
            var b01_cont: [2]u8 = undefined;
            try self.sock.readAll(self.io, &b01_cont);
            const fin = (b01_cont[0] & 0x80) != 0;
            const op_raw: u4 = @truncate(b01_cont[0] & 0x0F);
            const op: Opcode = @enumFromInt(op_raw);
            const is_masked = (b01_cont[1] & 0x80) != 0;
            var payload_len: u64 = b01_cont[1] & 0x7F;
            if (payload_len == 126) {
                var l2: [2]u8 = undefined;
                try self.sock.readAll(self.io, &l2);
                payload_len = std.mem.readInt(u16, &l2, .big);
            } else if (payload_len == 127) {
                var l8: [8]u8 = undefined;
                try self.sock.readAll(self.io, &l8);
                payload_len = std.mem.readInt(u64, &l8, .big);
            }
            var mask_key: [4]u8 = [4]u8{ 0, 0, 0, 0 };
            if (is_masked) {
                try self.sock.readAll(self.io, &mask_key);
            }
            const frame_start = msg_list.items.len;
            if (payload_len > 0) {
                var read_remaining = payload_len;
                var chunk_buf: [8192]u8 = undefined;
                var total_read_this_frame: usize = 0;
                while (read_remaining > 0) {
                    const to_read = @min(chunk_buf.len, read_remaining);
                    const n = try self.sock.read(self.io, chunk_buf[0..to_read]);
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
                    const ping_payload = msg_list.items[frame_start..];
                    try self.sendPong(ping_payload);
                    msg_list.shrinkRetainingCapacity(frame_start);
                    continue;
                },
                .pong => {
                    msg_list.shrinkRetainingCapacity(frame_start);
                    continue;
                },
                .close => {
                    self.sendClose() catch {};
                    return error.ConnectionClosed;
                },
                .text, .binary => {
                    if (initial_opcode == null) {
                        initial_opcode = op;
                    }
                },
                .continuation => {},
            }
            if (fin) {
                const final_op = initial_opcode orelse op;
                const owned = try msg_list.toOwnedSlice();
                return Message{
                    .opcode = final_op,
                    .data = owned,
                };
            }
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
