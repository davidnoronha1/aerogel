//! The bridge's binary frame format, shared by every transport.

const std = @import("std");
const compress_mod = @import("../util/compress.zig");

pub const StatusOk: u16 = 0;
pub const StatusError: u16 = 1;
pub const StatusMessage: u16 = 5;

pub const FlagMessage: u16 = 0x1;
pub const FlagCompressed: u16 = 0x1;

pub const CompressionThreshold = 8 * 1024;

pub const BridgeFrameHeader = packed struct {
    token: u32,
    status_or_id: u16,
    flags: u16,
};

pub const BridgeTopicHeader = packed struct {
    token: u32 = 0,
    status: u16 = StatusMessage,
    flags: u16 = 0,
    topic_len: u16,
};

/// `header | payload`, gzipped when that is asked for, large and smaller.
/// Caller frees.
///
/// gzip only: unlike the blob GET path, a WebSocket frame has no
/// Accept-Encoding-style negotiation, and `DecompressionStream("zstd")` is
/// missing from current Chromium builds.
pub fn encodeReply(allocator: std.mem.Allocator, token: u32, status: u16, payload: []const u8, compress: bool) ![]u8 {
    var flags: u16 = 0;
    var body = payload;
    var compressed: ?[]u8 = null;
    defer if (compressed) |b| allocator.free(b);

    if (compress and payload.len > CompressionThreshold) {
        if (compress_mod.tryCompressGzip(allocator, payload)) |gz| {
            compressed = gz;
            if (gz.len < payload.len) {
                flags |= FlagCompressed;
                body = gz;
            }
        }
    }

    const frame = try allocator.alloc(u8, @sizeOf(BridgeFrameHeader) + body.len);
    const header = BridgeFrameHeader{ .token = token, .status_or_id = status, .flags = flags };
    @memcpy(frame[0..@sizeOf(BridgeFrameHeader)], std.mem.asBytes(&header));
    @memcpy(frame[@sizeOf(BridgeFrameHeader)..], body);
    return frame;
}

/// A host-to-page message outside the call/reply model. Caller frees.
pub fn encodeMessage(allocator: std.mem.Allocator, topic: []const u8, data: []const u8) ![]u8 {
    const frame = try allocator.alloc(u8, 10 + topic.len + data.len);
    std.mem.writeInt(u32, frame[0..4], 0, .little);
    std.mem.writeInt(u16, frame[4..6], StatusMessage, .little);
    std.mem.writeInt(u16, frame[6..8], 0, .little);
    std.mem.writeInt(u16, frame[8..10], @intCast(topic.len), .little);
    @memcpy(frame[10 .. 10 + topic.len], topic);
    @memcpy(frame[10 + topic.len ..], data);
    return frame;
}
