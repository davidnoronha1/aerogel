//! Linux: load native modules from an anonymous `memfd` via /proc/self/fd/N.

const std = @import("std");
const dynlib = @import("../dynlib.zig");

pub fn create(allocator: std.mem.Allocator, io: std.Io, name: [:0]const u8, bytes: []const u8) !?dynlib.MemoryImage {
    const fd = std.posix.memfd_create(name, std.posix.MFD.CLOEXEC) catch return null;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    // A failed write must not leave a truncated image behind: fall back.
    file.writeStreamingAll(io, bytes) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            file.close(io);
            return null;
        },
    };
    const path = try std.fmt.allocPrint(allocator, "/proc/self/fd/{d}", .{fd});
    return .{ .path = path, .io = io, .file = file };
}

pub fn destroy(img: *dynlib.MemoryImage, allocator: std.mem.Allocator) void {
    if (img.file) |file| file.close(img.io);
    img.file = null;
    allocator.free(img.path);
}
