//! Linux IPC: the generic POSIX backend, with SO_PEERCRED for the peer check
//! and `$XDG_RUNTIME_DIR` / `/tmp/aerogel-<uid>` for the runtime dir.

const std = @import("std");
const c = std.c;
const posix = @import("../posix/ipc.zig");
const process = @import("../process.zig");

pub const listen = posix.listen;
pub const listenLoopback = posix.listenLoopback;
pub const connect = posix.connect;
pub const accept = posix.accept;
pub const removeEndpoint = posix.removeEndpoint;
pub const lockAcquire = posix.lockAcquire;
pub const lockRelease = posix.lockRelease;

pub fn defaultRuntimeDir(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    if (environ.get("XDG_RUNTIME_DIR")) |xdg| {
        if (xdg.len > 0) return std.fs.path.join(allocator, &.{ xdg, "aerogel" });
    }
    return std.fmt.allocPrint(allocator, "/tmp/aerogel-{d}", .{process.effectiveUserId()});
}

pub fn peerIsSameUser(fd: c.fd_t) bool {
    const ucred = extern struct {
        pid: c.pid_t,
        uid: c.uid_t,
        gid: c.gid_t,
    };
    var cred: ucred = undefined;
    var len: c.socklen_t = @sizeOf(ucred);
    const SO_PEERCRED: u32 = 17;
    if (c.getsockopt(fd, c.SOL.SOCKET, SO_PEERCRED, @ptrCast(&cred), &len) != 0) {
        return false;
    }
    return cred.uid == c.geteuid();
}
