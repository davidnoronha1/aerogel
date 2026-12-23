//! RFC 6455 framing without I/O, shared by the blocking WebSocket
//! (`websocket.zig`) and the non-blocking bridge connection (`bridge/ws_conn.zig`).
//! `std.http.Server.WebSocket` supplies the header types; its reader is not
//! enough here (server side only, no fragments, messages limited to its buffer).

const std = @import("std");

const WsStd = std.http.Server.WebSocket;
pub const Opcode = WsStd.Opcode;

/// Largest message accepted, across all of its fragments.
pub const max_message_bytes: usize = 64 * 1024 * 1024;
pub const max_header_bytes: usize = 14;

/// Encode the header of a final frame into `buf`. A client passes a mask key
/// and must XOR the payload with it (`applyMask`).
pub fn encodeHeader(buf: *[max_header_bytes]u8, opcode: Opcode, payload_len: usize, mask: ?[4]u8) []const u8 {
    buf[0] = @bitCast(WsStd.Header0{ .opcode = opcode, .fin = true });
    var len: usize = 2;
    const masked = mask != null;
    if (payload_len < 126) {
        buf[1] = @bitCast(WsStd.Header1{ .payload_len = @fromBackingInt(@intCast(payload_len)), .mask = masked });
    } else if (payload_len <= 0xFFFF) {
        buf[1] = @bitCast(WsStd.Header1{ .payload_len = .len16, .mask = masked });
        std.mem.writeInt(u16, buf[2..4], @intCast(payload_len), .big);
        len = 4;
    } else {
        buf[1] = @bitCast(WsStd.Header1{ .payload_len = .len64, .mask = masked });
        std.mem.writeInt(u64, buf[2..10], @intCast(payload_len), .big);
        len = 10;
    }
    if (mask) |key| {
        @memcpy(buf[len..][0..4], &key);
        len += 4;
    }
    return buf[0..len];
}

/// XOR `data` with the mask key; `offset` is where `data` starts in the payload.
pub fn applyMask(data: []u8, key: [4]u8, offset: usize) void {
    for (data, offset..) |*byte, i| byte.* ^= key[i & 3];
}

/// Append an unmasked (server to client) frame to `out`.
pub fn appendFrame(allocator: std.mem.Allocator, out: *std.ArrayList(u8), opcode: Opcode, payload: []const u8) !void {
    var buf: [max_header_bytes]u8 = undefined;
    const header = encodeHeader(&buf, opcode, payload.len, null);
    try out.ensureUnusedCapacity(allocator, header.len + payload.len);
    out.appendSliceAssumeCapacity(header);
    out.appendSliceAssumeCapacity(payload);
}

pub const Message = struct {
    /// `.text`, `.binary`, `.ping`, `.pong` or `.connection_close`.
    opcode: Opcode,
    /// Owned by the caller of `Decoder.next`.
    data: []u8,
};

/// Turns received bytes into messages: `feed` what arrived, then call `next`
/// until it returns null. Fragments are joined; control frames that arrive
/// between them are returned first.
pub const Decoder = struct {
    input: std.ArrayList(u8) = .empty,
    start: usize = 0,
    fragments: std.ArrayList(u8) = .empty,
    fragment_opcode: ?Opcode = null,

    pub const Error = error{ InvalidFrame, MessageTooLarge, OutOfMemory };

    pub fn deinit(self: *Decoder, allocator: std.mem.Allocator) void {
        self.input.deinit(allocator);
        self.fragments.deinit(allocator);
    }

    pub fn feed(self: *Decoder, allocator: std.mem.Allocator, bytes: []const u8) !void {
        // Drop consumed bytes before growing.
        if (self.start > 0) {
            const left = self.input.items.len - self.start;
            std.mem.copyForwards(u8, self.input.items[0..left], self.input.items[self.start..]);
            self.input.items.len = left;
            self.start = 0;
        }
        try self.input.appendSlice(allocator, bytes);
    }

    pub fn next(self: *Decoder, allocator: std.mem.Allocator) Error!?Message {
        while (true) {
            const in = self.input.items[self.start..];
            if (in.len < 2) return null;
            const h0: WsStd.Header0 = @bitCast(in[0]);
            const h1: WsStd.Header1 = @bitCast(in[1]);
            if (h0.rsv1 != 0 or h0.rsv2 != 0 or h0.rsv3 != 0) return error.InvalidFrame;

            var off: usize = 2;
            const len: u64 = switch (h1.payload_len) {
                .len16 => blk: {
                    if (in.len < off + 2) return null;
                    off += 2;
                    break :blk std.mem.readInt(u16, in[2..4], .big);
                },
                .len64 => blk: {
                    if (in.len < off + 8) return null;
                    off += 8;
                    break :blk std.mem.readInt(u64, in[2..10], .big);
                },
                else => @backingInt(h1.payload_len),
            };
            if (len > max_message_bytes - self.fragments.items.len) return error.MessageTooLarge;

            var key: ?[4]u8 = null;
            if (h1.mask) {
                if (in.len < off + 4) return null;
                key = in[off..][0..4].*;
                off += 4;
            }
            const n: usize = @intCast(len);
            if (in.len - off < n) return null;
            const payload = in[off..][0..n];
            if (key) |k| applyMask(payload, k, 0);
            self.start += off + n;

            switch (h0.opcode) {
                .ping, .pong, .connection_close => {
                    if (!h0.fin or n > 125) return error.InvalidFrame;
                    return .{ .opcode = h0.opcode, .data = try allocator.dupe(u8, payload) };
                },
                .text, .binary => {
                    if (self.fragment_opcode != null) return error.InvalidFrame;
                    if (h0.fin) return .{ .opcode = h0.opcode, .data = try allocator.dupe(u8, payload) };
                    self.fragment_opcode = h0.opcode;
                    try self.fragments.appendSlice(allocator, payload);
                },
                .continuation => {
                    const opcode = self.fragment_opcode orelse return error.InvalidFrame;
                    try self.fragments.appendSlice(allocator, payload);
                    if (h0.fin) {
                        self.fragment_opcode = null;
                        return .{ .opcode = opcode, .data = try self.fragments.toOwnedSlice(allocator) };
                    }
                },
                _ => return error.InvalidFrame,
            }
        }
    }
};

test "ws_frame: fragmented masked message with a ping between, one byte at a time" {
    const a = std.testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    const key = [4]u8{ 1, 2, 3, 4 };
    const big: []const u8 = &@as([300]u8, @splat('x'));
    for ([_]struct { Opcode, bool, []const u8 }{
        .{ Opcode.text, false, "hello " },
        .{ Opcode.ping, true, "p" },
        .{ Opcode.continuation, true, big },
    }) |frame| {
        var buf: [max_header_bytes]u8 = undefined;
        const header = encodeHeader(&buf, frame[0], frame[2].len, key);
        const at = wire.items.len;
        try wire.appendSlice(a, header);
        if (!frame[1]) wire.items[at] &= 0x7f;
        const payload_at = wire.items.len;
        try wire.appendSlice(a, frame[2]);
        applyMask(wire.items[payload_at..], key, 0);
    }

    var decoder: Decoder = .{};
    defer decoder.deinit(a);
    var seen: usize = 0;
    for (wire.items) |byte| {
        try decoder.feed(a, &.{byte});
        while (try decoder.next(a)) |msg| {
            defer a.free(msg.data);
            if (seen == 0) {
                try std.testing.expectEqual(Opcode.ping, msg.opcode);
            } else {
                try std.testing.expectEqualStrings("hello " ++ big, msg.data);
            }
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "ws_frame: rejects oversized and out-of-order frames" {
    const a = std.testing.allocator;
    var buf: [max_header_bytes]u8 = undefined;
    var decoder: Decoder = .{};
    defer decoder.deinit(a);
    try decoder.feed(a, encodeHeader(&buf, .binary, max_message_bytes + 1, null));
    try std.testing.expectError(error.MessageTooLarge, decoder.next(a));

    var stray: Decoder = .{};
    defer stray.deinit(a);
    try stray.feed(a, encodeHeader(&buf, .continuation, 0, null));
    try std.testing.expectError(error.InvalidFrame, stray.next(a));
}
