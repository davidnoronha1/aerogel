//! A raw HTTP client for tests: send bytes to a local port, read the reply.

const std = @import("std");

pub fn connect(io: std.Io, port: u16) !std.Io.net.Stream {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
    return addr.connect(io, .{ .mode = .stream });
}

pub fn send(io: std.Io, stream: *std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Read until EOF (or reset); returns everything received.
pub fn readAll(allocator: std.mem.Allocator, io: std.Io, stream: *std.Io.net.Stream) ![]u8 {
    var buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        try out.appendSlice(allocator, chunk[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

/// One request on its own connection. The request must make the server close
/// it (`Connection: close`), or this waits for the idle timeout.
pub fn exchange(allocator: std.mem.Allocator, io: std.Io, port: u16, request: []const u8) ![]u8 {
    var stream = try connect(io, port);
    defer stream.close(io);
    try send(io, &stream, request);
    return readAll(allocator, io, &stream);
}

/// `exchange`, asking the server to close after its reply.
pub fn exchangeClose(allocator: std.mem.Allocator, io: std.Io, port: u16, request: []const u8) ![]u8 {
    const line_end = std.mem.indexOf(u8, request, "\r\n").? + 2;
    const closing = try std.mem.concat(allocator, u8, &.{ request[0..line_end], "Connection: close\r\n", request[line_end..] });
    defer allocator.free(closing);
    return exchange(allocator, io, port, closing);
}

pub fn body(response: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return "";
    return response[end + 4 ..];
}

/// First header of that name, if the response has one.
pub fn header(response: []const u8, name: []const u8) ?[]const u8 {
    const end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return null;
    var headers = std.http.HeaderIterator.init(response[0 .. end + 4]);
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}
