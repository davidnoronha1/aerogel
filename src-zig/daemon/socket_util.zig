//! Daemon runtime paths (control socket, lock file, log).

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
