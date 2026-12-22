//! Linux: load native modules from an anonymous `memfd` via /proc/self/fd/N.

const std = @import("std");
const linux = std.os.linux;
const dynlib = @import("../dynlib.zig");

pub fn create(allocator: std.mem.Allocator, name: [:0]const u8, bytes: []const u8) !?dynlib.MemoryImage {
    const MFD_CLOEXEC: u32 = 0x0001;
    const rc = linux.memfd_create(name.ptr, MFD_CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    var pos: usize = 0;
    while (pos < bytes.len) {
        const written = linux.write(fd, bytes.ptr + pos, bytes.len - pos);
        if (linux.errno(written) != .SUCCESS or written == 0) break;
        pos += written;
    }
    const path = try std.fmt.allocPrint(allocator, "/proc/self/fd/{d}", .{fd});
    return .{ .path = path, .fd = fd };
}

pub fn destroy(img: *dynlib.MemoryImage, allocator: std.mem.Allocator) void {
    if (img.fd >= 0) _ = linux.close(img.fd);
    img.fd = -1;
    allocator.free(img.path);
}
