const subject = @import("../../src-zig/daemon/socket_util.zig");
const std = @import("std");
const resolveRuntimePaths = subject.resolveRuntimePaths;

test "socket_util: resolveRuntimePaths uses XDG_RUNTIME_DIR" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");

    var p = try resolveRuntimePaths(alloc, &env, null);
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("/run/user/1000/aerogel", p.dir);
    try std.testing.expectEqualStrings("/run/user/1000/aerogel/daemon.sock", p.socket);
    try std.testing.expectEqualStrings("/run/user/1000/aerogel/daemon.lock", p.lock);
}

test "socket_util: socket override sets the runtime dir" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    var p = try resolveRuntimePaths(alloc, &env, "/x/y/d.sock");
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("/x/y", p.dir);
    try std.testing.expectEqualStrings("/x/y/daemon.log", p.log);
}
