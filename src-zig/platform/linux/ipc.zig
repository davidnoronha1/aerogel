//! Linux IPC: the generic POSIX backend, with SO_PEERCRED for the peer check
//! and `$XDG_RUNTIME_DIR` / `/tmp/aerogel-<uid>` for the runtime dir.

const std = @import("std");
const linux = std.os.linux;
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

pub fn peerIsSameUser(fd: linux.fd_t) bool {
    const ucred = extern struct {
        pid: linux.pid_t,
        uid: linux.uid_t,
        gid: linux.gid_t,
    };
    var cred: ucred = undefined;
    var len: linux.socklen_t = @sizeOf(ucred);
    if (linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len) != 0) {
        return false;
    }
    return cred.uid == linux.geteuid();
}

pub const registerWindow = @import("window.zig").registerWindow;
pub const sendWindow = @import("window.zig").sendWindow;
