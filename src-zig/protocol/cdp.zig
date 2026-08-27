const std = @import("std");

// Platform-independent CDP JSON-RPC over WebSocket (TLS-free, plain ws://127.0.0.1)
// Uses typed structs + std.json, not std.json.Value unless needed.

pub const CdpError = error{ CdpFailed, ConnectionClosed, HandshakeFailed };

pub const CdpSession = struct {
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    reader_buf: []u8,
    writer_buf: []u8,
    next_id: std.atomic.Value(u32),
    // simplified: synchronous request/response without pending map for now
    // full impl will have HashMap + mutex + read loop thread

    pub fn connect(allocator: std.mem.Allocator, url: []const u8) !CdpSession {
        const uri = try std.Uri.parse(url);
        const host = uri.host orelse return error.InvalidUrl;
        const port: u16 = uri.port orelse 80;
        const host_str = switch (host) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const addr = try std.Io.net.IpAddress.parse(host_str, port);
        // Use blocking connect via std.net (via Io)
        // For platform independence, use std.Io.net.Stream.connect
        // Placeholder: use std.net for now (old API) via posix
        _ = addr;
        _ = allocator;
        return error.NotImplemented;
    }

    pub fn send(self: *CdpSession, method: []const u8, params: ?std.json.Value) !std.json.Value {
        _ = self;
        _ = method;
        _ = params;
        return error.NotImplemented;
    }

    pub fn close(self: *CdpSession) void {
        _ = self;
    }
};

// Typed request envelope
pub const Request = struct {
    id: u32,
    method: []const u8,
    params: ?std.json.Value = null,
    sessionId: ?[]const u8 = null,
};

pub const Response = struct {
    id: u32,
    result: ?std.json.Value = null,
    @"error": ?struct {
        code: i32,
        message: []const u8,
    } = null,
};
