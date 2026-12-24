const std = @import("std");
const singleton = @import("../../src-zig/browser/singleton.zig");
const platform = @import("../../src-zig/platform/platform.zig");
const testing = std.testing;

test "singleton: a listening browser gets the command line, through the profile's link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var profile = testing.tmpDir(.{});
    defer profile.cleanup();
    const dir = try profile.dir.realPathFileAlloc(io, ".", arena);
    const argv = [_][]const u8{ "chromium", "--app=http://localhost:1/x" };

    // No browser, then the link left behind by one that is gone.
    try testing.expectError(error.FileNotFound, singleton.openInRunning(arena, io, dir, &argv));
    const socket = try std.fmt.allocPrint(arena, "/tmp/aerogel-singleton-{d}", .{std.c.getpid()});
    try profile.dir.symLink(io, socket, "SingletonSocket", .{});
    if (singleton.openInRunning(arena, io, dir, &argv)) |_| return error.TestUnexpectedResult else |_| {}

    const listener = try platform.ipc.listen(testing.allocator, socket);
    defer platform.handle.close(listener);
    defer platform.ipc.removeEndpoint(testing.allocator, socket);
    try singleton.openInRunning(arena, io, dir, &argv);

    const conn = platform.ipc.accept(listener) orelse return error.NothingConnected;
    defer platform.handle.close(conn);
    var buf: [256]u8 = undefined;
    const n = try platform.handle.read(conn, &buf);
    try testing.expectEqualStrings("START\x00/\x00chromium\x00--app=http://localhost:1/x", buf[0..n]);
    // Closed, which is what the browser waits for.
    try testing.expectEqual(0, try platform.handle.read(conn, &buf));
}
