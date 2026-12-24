//! The one JSON message format: between pages and the host, launchers and the daemon, the daemon
//! and md-layer-proxy, and (Chromium's own choice) over the DevTools protocol.
//!
//!     {"id":1,"method":"window","params":{...}}     a request
//!     {"id":1,"result":{...}}                       its reply, or
//!     {"id":1,"error":{"code":"...","message":"..."}}
//!     {"method":"closed","params":{...}}            an event: no id, so no reply
//!
//! On a stream each message is a line.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = struct { code: []const u8, message: []const u8 };

pub fn Request(comptime Params: type) type {
    return struct { id: ?u32 = null, method: []const u8, params: Params };
}

/// A reply, or an event if it has a `method`.
pub fn Reply(comptime Result: type) type {
    return struct {
        id: ?u32 = null,
        method: ?[]const u8 = null,
        result: ?Result = null,
        @"error": ?Error = null,
    };
}

/// JSON text to put into a message as it is.
pub const Raw = struct {
    text: []const u8,

    pub fn jsonStringify(self: Raw, json: anytype) !void {
        try json.print("{s}", .{self.text});
    }
};

pub const Empty = struct {};

/// Caller frees. Without an `id` it is an event.
pub fn request(allocator: Allocator, id: ?u32, method: []const u8, params: anytype) ![]u8 {
    return write(allocator, Request(@TypeOf(params)){ .id = id, .method = method, .params = params });
}

pub fn result(allocator: Allocator, id: ?u32, value: anytype) ![]u8 {
    return write(allocator, .{ .id = id, .result = value });
}

pub fn failure(allocator: Allocator, id: ?u32, code: []const u8, text: []const u8) ![]u8 {
    return write(allocator, .{ .id = id, .@"error" = Error{ .code = code, .message = text } });
}

fn write(allocator: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
}
