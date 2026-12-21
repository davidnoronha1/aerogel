const std = @import("std");

pub const HttpError = error{
    InvalidUrl,
    MalformedResponse,
    HttpStatusError,
    ReadFailed,
    WriteFailed,
    ConnectFailed,
    Timeout,
    ConnectionClosed,
};

pub const ParsedUrl = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub fn parseHttpUrl(url: []const u8) !ParsedUrl {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const host = if (uri.host) |h| h.percent_encoded else return error.InvalidUrl;
    const port = uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "wss")) @as(u16, 443) else 80;
    const path = if (uri.path.percent_encoded.len > 0) uri.path.percent_encoded else "/";
    return .{
        .host = host,
        .port = port,
        .path = path,
    };
}

pub fn httpGet(allocator: std.mem.Allocator, io: std.Io, url: []const u8, timeout_ms: i32) ![]u8 {
    _ = timeout_ms;
    var client = std.http.Client{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    var body_out: std.Io.Writer.Allocating = .init(allocator);
    defer body_out.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body_out.writer,
    });

    if (res.status != .ok) return error.HttpStatusError;
    return body_out.toOwnedSlice();
}
