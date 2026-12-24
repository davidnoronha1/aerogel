const subject = @import("../../src-zig/browser/js_api.zig");
const std = @import("std");
const buildJSApiSourceWithLaunch = subject.buildJSApiSourceWithLaunch;

test "browser: buildJSApiSource generates valid JS" {
    const alloc = std.testing.allocator;
    const js = try buildJSApiSourceWithLaunch(alloc, "ws://localhost:8080/_aerogel/ws", "http://localhost:8080", "test_secret_123", null);
    defer alloc.free(js);

    try std.testing.expect(js.len > 100);
    try std.testing.expect(std.mem.indexOf(u8, js, "test_secret_123") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "ws://localhost:8080/_aerogel/ws") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "http://localhost:8080") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "Object.freeze(bridgeApi)") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "meta.parentNode.removeChild(meta)") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "location.origin === \"null\"") != null);

    const io = std.testing.io;
    const tmp_path = "/tmp/test_js_shim_syntax_check.js";
    var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
    defer file.close(io);
    try file.writePositionalAll(io, js, 0);

    const argv = [_][]const u8{ "bun", "build", tmp_path, "--no-bundle" };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
}
