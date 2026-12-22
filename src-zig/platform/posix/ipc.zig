//! Generic POSIX IPC: AF_UNIX stream sockets, getpeereid, flock.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix_handle = @import("handle.zig");
const process = @import("../process.zig");

const sockaddr_un = c.sockaddr.un;

extern "c" fn getpeereid(s: c.fd_t, euid: *c.uid_t, egid: *c.gid_t) c_int;

/// `$XDG_RUNTIME_DIR/aerogel`, else `$TMPDIR/aerogel-<uid>` (per-user and
/// private on macOS), else `/tmp/aerogel-<uid>`. Callers then run
/// `fs.ensurePrivateDir` on it, which refuses symlinks and foreign owners.
pub fn defaultRuntimeDir(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    if (environ.get("XDG_RUNTIME_DIR")) |xdg| {
        if (xdg.len > 0) return std.fs.path.join(allocator, &.{ xdg, "aerogel" });
    }
    const uid = process.effectiveUserId();
    if (environ.get("TMPDIR")) |tmp| {
        if (tmp.len > 0) {
            const name = try std.fmt.allocPrint(allocator, "aerogel-{d}", .{uid});
            defer allocator.free(name);
            return std.fs.path.join(allocator, &.{ tmp, name });
        }
    }
    return std.fmt.allocPrint(allocator, "/tmp/aerogel-{d}", .{uid});
}

fn fillSockaddrUn(path: []const u8) !sockaddr_un {
    var addr = std.mem.zeroes(sockaddr_un);
    addr.family = c.AF.UNIX;
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    return addr;
}

fn streamSocket() !c.fd_t {
    if (@hasDecl(c.SOCK, "CLOEXEC")) {
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketCreateFailed;
        return fd;
    }
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketCreateFailed;
    posix_handle.setCloseOnExec(fd);
    return fd;
}

pub fn listen(allocator: std.mem.Allocator, path: []const u8) !c.fd_t {
    // Reject if another live daemon is already bound.
    if (connect(path)) |fd| {
        _ = c.close(fd);
        return error.DaemonAlreadyRunning;
    } else |_| {}

    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    _ = c.unlink(z.ptr);

    const fd = try streamSocket();
    errdefer _ = c.close(fd);

    const addr = try fillSockaddrUn(path);
    const old_umask = c.umask(0o177);
    const bind_rc = c.bind(fd, @ptrCast(&addr), @sizeOf(sockaddr_un));
    _ = c.umask(old_umask);
    if (bind_rc != 0) return error.BindFailed;

    if (c.chmod(z.ptr, 0o600) != 0) return error.ChmodFailed;

    if (c.listen(fd, 32) != 0) return error.ListenFailed;
    return fd;
}

pub fn connect(path: []const u8) !c.fd_t {
    const fd = try streamSocket();
    errdefer _ = c.close(fd);

    const addr = try fillSockaddrUn(path);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) {
        return error.ConnectFailed;
    }
    return fd;
}

pub fn accept(listener: c.fd_t) ?c.fd_t {
    while (true) {
        const fd = c.accept(listener, null, null);
        if (fd >= 0) {
            posix_handle.setCloseOnExec(fd);
            return fd;
        }
        if (std.posix.errno(fd) == .INTR) continue;
        return null;
    }
}

pub fn peerIsSameUser(fd: c.fd_t) bool {
    var uid: c.uid_t = undefined;
    var gid: c.gid_t = undefined;
    if (getpeereid(fd, &uid, &gid) != 0) return false;
    return uid == c.geteuid();
}

pub fn removeEndpoint(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = c.unlink(z.ptr);
}

pub fn lockAcquire(allocator: std.mem.Allocator, path: []const u8) !c.fd_t {
    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.LockOpenFailed;
    errdefer _ = c.close(fd);
    while (true) {
        const rc = c.flock(fd, c.LOCK.EX);
        if (rc == 0) return fd;
        if (std.posix.errno(rc) == .INTR) continue;
        return error.LockFailed;
    }
}

pub fn lockRelease(fd: c.fd_t) void {
    _ = c.flock(fd, c.LOCK.UN);
    _ = c.close(fd);
}
