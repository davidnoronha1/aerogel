const std = @import("std");
const socket_mod = @import("socket.zig");
const Socket = socket_mod.Socket;
const frame = @import("ws_frame.zig");
const platform = @import("../platform/platform.zig");

pub const Opcode = frame.Opcode;
pub const Message = frame.Message;

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

fn computeAcceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(WS_GUID);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha.final(&digest);

    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// A blocking WebSocket: the CDP/BiDi client, and the server side of a
/// standalone bridge connection.
pub const WebSocket = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sock: Socket,
    is_client: bool,
    decoder: frame.Decoder = .{},
    send_lock: std.Io.Mutex = .init,
    closed: bool = false,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8, timeout_ms: i32) !WebSocket {
        // `ws://` only: there is no TLS here.
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        const host = (uri.host orelse return error.InvalidUrl).percent_encoded;
        const port = uri.port orelse 80;
        const path = if (uri.path.percent_encoded.len > 0) uri.path.percent_encoded else "/";

        const sock = try Socket.connect(io, host, port);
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
            .{ path, host, port, b64_key },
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

            var parser: std.http.HeadParser = .{};
            const len = parser.feed(res_list.items);
            if (parser.state == .finished) header_end = len;
        }

        const hend = header_end orelse return error.HandshakeFailed;
        const header_text = res_list.items[0..hend];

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

        var self: WebSocket = .{ .allocator = allocator, .io = io, .sock = sock, .is_client = true };
        errdefer self.decoder.deinit(allocator);
        // The server may have sent frames right behind its response.
        try self.decoder.feed(allocator, res_list.items[hend..]);
        return self;
    }

    /// Wrap a socket after `std.http.Server` has sent the 101 response.
    /// `leftover` is whatever the HTTP reader consumed past the request head.
    pub fn fromUpgraded(allocator: std.mem.Allocator, io: std.Io, sock: Socket, leftover: []const u8) !WebSocket {
        var self: WebSocket = .{ .allocator = allocator, .io = io, .sock = sock, .is_client = false };
        try self.decoder.feed(allocator, leftover);
        return self;
    }

    pub fn send(self: *WebSocket, opcode: Opcode, payload: []const u8) !void {
        self.send_lock.lockUncancelable(self.io);
        defer self.send_lock.unlock(self.io);
        if (self.closed) return error.ConnectionClosed;

        var mask: ?[4]u8 = null;
        if (self.is_client) {
            var key: [4]u8 = undefined;
            try platform.random.fill(&key);
            mask = key;
        }
        var header_buf: [frame.max_header_bytes]u8 = undefined;
        try self.sock.writeAll(self.io, frame.encodeHeader(&header_buf, opcode, payload.len, mask));

        const key = mask orelse return self.sock.writeAll(self.io, payload);
        var chunk: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const len = @min(chunk.len, payload.len - offset);
            @memcpy(chunk[0..len], payload[offset..][0..len]);
            frame.applyMask(chunk[0..len], key, offset);
            try self.sock.writeAll(self.io, chunk[0..len]);
            offset += len;
        }
    }

    /// The next text or binary message, answering pings on the way. Returns
    /// null if `timeout_ms` (0 = none) passes without data; a partly received
    /// message is kept for the next call. The caller frees `data` with the
    /// allocator the socket was created with.
    pub fn receiveMessageTimeout(self: *WebSocket, timeout_ms: i32) !?Message {
        const allocator = self.allocator;
        while (true) {
            if (try self.decoder.next(allocator)) |msg| {
                switch (msg.opcode) {
                    .text, .binary => return msg,
                    .ping => {
                        defer allocator.free(msg.data);
                        try self.send(.pong, msg.data);
                    },
                    .connection_close => {
                        allocator.free(msg.data);
                        self.sendClose();
                        return error.ConnectionClosed;
                    },
                    else => allocator.free(msg.data),
                }
                continue;
            }
            var chunk: [8192]u8 = undefined;
            const n = self.sock.readTimeout(self.io, &chunk, timeout_ms) catch |err| {
                if (err == error.Timeout) return null;
                return err;
            };
            if (n == 0) return error.ConnectionClosed;
            try self.decoder.feed(self.allocator, chunk[0..n]);
        }
    }

    pub fn receiveMessage(self: *WebSocket) !?Message {
        return self.receiveMessageTimeout(0);
    }

    pub fn sendClose(self: *WebSocket) void {
        self.send(.connection_close, &.{}) catch {};
    }

    /// Close the socket, which also fails a blocked read. Safe from any thread;
    /// the owner calls `deinit` afterwards.
    pub fn close(self: *WebSocket) void {
        self.send_lock.lockUncancelable(self.io);
        defer self.send_lock.unlock(self.io);
        if (self.closed) return;
        self.closed = true;
        self.sock.close(self.io);
    }

    pub fn deinit(self: *WebSocket) void {
        self.close();
        self.decoder.deinit(self.allocator);
    }
};
