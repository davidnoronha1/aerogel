//! HTTP helpers for tests against a local port.
//!
//! `fetch` sends a well-formed request with `std.http.Client`. The raw calls
//! (`connect`, `send`, `readAll`, `exchange`) are for what a client library
//! won't send or show: broken or split requests, pipelining, a stalled reader,
//! the server closing the socket.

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

// ---------------------------------------------------------------------------
// std.http.Client requests
// ---------------------------------------------------------------------------

pub const Request = struct {
    method: std.http.Method = .GET,
    path: []const u8,
    /// Sent as given; `Host` and `Connection` replace the client's own.
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
};

pub const Reply = struct {
    status: std.http.Status,
    head: []u8,
    /// As received: a compressed body stays compressed.
    body: []u8,

    pub fn header(self: Reply, name: []const u8) ?[]const u8 {
        var headers = std.http.HeaderIterator.init(self.head);
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn deinit(self: Reply, allocator: std.mem.Allocator) void {
        allocator.free(self.head);
        allocator.free(self.body);
    }
};

/// One request on its own connection. Redirects are returned, not followed.
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, port: u16, options: Request) !Reply {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var standard: std.http.Client.Request.Headers = .{ .accept_encoding = .omit };
    var extra: std.ArrayList(std.http.Header) = .empty;
    defer extra.deinit(allocator);
    for (options.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Host")) {
            standard.host = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "Connection")) {
            standard.connection = .{ .override = h.value };
        } else try extra.append(allocator, h);
    }

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ port, options.path });
    defer allocator.free(url);
    var request = try client.request(options.method, try std.Uri.parse(url), .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = standard,
        .extra_headers = extra.items,
    });
    defer request.deinit();

    if (options.method.requestHasBody()) {
        const payload = try allocator.dupe(u8, options.body);
        defer allocator.free(payload);
        try request.sendBodyComplete(payload);
    } else try request.sendBodiless();

    var response = try request.receiveHead(&.{});
    const status = response.head.status;
    // Reading the body invalidates the head's bytes.
    const head = try allocator.dupe(u8, response.head.bytes);
    errdefer allocator.free(head);
    const bodiless = options.method == .HEAD or status == .no_content or status == .not_modified;
    const received = if (bodiless)
        try allocator.alloc(u8, 0)
    else
        try response.reader(&.{}).allocRemaining(allocator, .unlimited);
    return .{ .status = status, .head = head, .body = received };
}
