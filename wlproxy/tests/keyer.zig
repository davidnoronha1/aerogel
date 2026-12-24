const std = @import("std");
const keyer_mod = @import("../src/keyer.zig");
const Keyer = keyer_mod.Keyer;
const replace = keyer_mod.replace;
const linux = std.os.linux;
const config_mod = @import("../src/config.zig");
const argb8888 = 0;

test "replace swaps only exact key pixels" {
    const keys = [_]config_mod.Key{ .{ .from = 0xff010302, .to = 0 }, .{ .from = 0xff1d1e2f, .to = 0xcc181825 } };
    var pixels: [21]u32 = @splat(0xff000000);
    pixels[0] = 0xff010302;
    pixels[9] = 0xff1d1e2f;
    pixels[20] = 0xff010302;
    try std.testing.expect(replace(&pixels, &keys));
    try std.testing.expectEqual(0, pixels[0]);
    try std.testing.expectEqual(0xcc181825, pixels[9]);
    try std.testing.expectEqual(0, pixels[20]);
    try std.testing.expectEqual(0xff000000, pixels[1]);
}

test "a pool's buffers are keyed through its descriptor, even after the pool is destroyed" {
    var keyer = Keyer.init(std.testing.allocator);
    defer keyer.deinit();
    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer for (pipe) |fd| {
        _ = linux.close(fd);
    };
    const made = linux.memfd_create("pool", linux.MFD.CLOEXEC);
    try std.testing.expectEqual(.SUCCESS, linux.errno(made));
    const fd: linux.fd_t = @intCast(made);
    defer _ = linux.close(fd);
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.ftruncate(fd, 64)));
    const map = try std.posix.mmap(null, 64, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer std.posix.munmap(map);
    const pixels = std.mem.bytesAsSlice(u32, map);
    @memset(pixels, 0xff010302);

    keyer.offerFd(pipe[1]); // a clipboard pipe is not a pool
    keyer.offerFd(fd);
    try keyer.createPool(10, 64);
    try keyer.createBuffer(11, 10, 16, 4, 2, 16, argb8888);
    keyer.destroyPool(10);
    try std.testing.expect(keyer.apply(11, &.{.{ .from = 0xff010302, .to = 7 }}));
    try std.testing.expectEqual(0xff010302, pixels[3]);
    try std.testing.expectEqual(7, pixels[4]);
    try std.testing.expectEqual(7, pixels[11]);
    try std.testing.expectEqual(0xff010302, pixels[12]);
    keyer.clear(11);
    try std.testing.expectEqual(0, pixels[4]);
    try std.testing.expectEqual(0xff010302, pixels[12]);
}
