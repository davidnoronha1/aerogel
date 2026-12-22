//! Daemon runtime paths (control socket, lock file, log) plus thin aliases
//! over the platform IPC layer. All OS-specific code is in `platform/`.

const std = @import("std");
const platform = @import("../platform/platform.zig");

pub const RuntimePaths = struct {
    dir: []u8,
    socket: []u8,
    lock: []u8,
    log: []u8,

    pub fn deinit(self: *RuntimePaths, allocator: std.mem.Allocator) void {
        allocator.free(self.dir);
        allocator.free(self.socket);
        allocator.free(self.lock);
        allocator.free(self.log);
    }
};

/// Resolve `<runtime dir>/{daemon.sock,daemon.lock,daemon.log}`. The runtime
/// dir is `platform.ipc.defaultRuntimeDir` (on Linux `$XDG_RUNTIME_DIR/aerogel`,
/// falling back to `/tmp/aerogel-<uid>/`), or the directory of `socket_override`.
pub fn resolveRuntimePaths(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    socket_override: ?[]const u8,
) !RuntimePaths {
    const dir = blk: {
        if (socket_override) |sock| {
            if (std.fs.path.dirname(sock)) |d| {
                break :blk try allocator.dupe(u8, d);
            }
            break :blk try allocator.dupe(u8, ".");
        }
        break :blk try platform.ipc.defaultRuntimeDir(allocator, environ);
    };
    errdefer allocator.free(dir);

    const socket = if (socket_override) |s|
        try allocator.dupe(u8, s)
    else
        try std.fs.path.join(allocator, &.{ dir, "daemon.sock" });
    errdefer allocator.free(socket);

    const lock = try std.fs.path.join(allocator, &.{ dir, "daemon.lock" });
    errdefer allocator.free(lock);

    const log_path = try std.fs.path.join(allocator, &.{ dir, "daemon.log" });
    errdefer allocator.free(log_path);

    return .{
        .dir = dir,
        .socket = socket,
        .lock = lock,
        .log = log_path,
    };
}

/// Ensure the runtime directory exists, is ours, is not a symlink, and is `0700`.
pub const ensurePrivateDir = platform.fs.ensurePrivateDir;
/// Bind and listen on the control endpoint (fails if a daemon answers there).
pub const listenControl = platform.ipc.listen;
/// Connect to the control endpoint.
pub const connectControl = platform.ipc.connect;
/// True only if the peer runs as our effective user.
pub const verifyPeer = platform.ipc.peerIsSameUser;
/// Remove the control endpoint file, ignoring errors.
pub const unlinkQuiet = platform.ipc.removeEndpoint;

/// Generate a cryptographically random 128-bit lowercase hex string (32 chars).
pub fn secureRandomHex16() [32]u8 {
    return platform.random.hex16();
}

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

test "socket_util: secret is 32 hex chars" {
    const hex = secureRandomHex16();
    try std.testing.expectEqual(@as(usize, 32), hex.len);
    for (hex) |ch| try std.testing.expect(std.ascii.isHex(ch));
}
