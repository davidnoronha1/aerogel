//! Generic POSIX IPC: AF_UNIX stream sockets, getpeereid, flock.

const std = @import("std");
const builtin = @import("builtin");
const c = std.posix.system;
const posix_handle = @import("handle.zig");
const ok = posix_handle.ok;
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
        const rc = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        if (!ok(rc)) return error.SocketCreateFailed;
        return @intCast(rc);
    }
    const rc = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (!ok(rc)) return error.SocketCreateFailed;
    const fd: c.fd_t = @intCast(rc);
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
    const old_umask = umask(0o177);
    const bind_rc = c.bind(fd, @ptrCast(&addr), @sizeOf(sockaddr_un));
    _ = umask(old_umask);
    if (bind_rc != 0) return error.BindFailed;

    if (c.chmod(z.ptr, 0o600) != 0) return error.ChmodFailed;

    if (c.listen(fd, 32) != 0) return error.ListenFailed;
    return fd;
}

fn umask(mode: c.mode_t) c.mode_t {
    if (builtin.link_libc) return c.umask(mode);
    return @intCast(c.syscall1(.umask, mode)); // std has no wrapper for it.
}

const loopback_backlog = 128;

fn tcpSocket(family: c_uint) !c.fd_t {
    const rc = c.socket(family, c.SOCK.STREAM, 0);
    if (!ok(rc)) return error.AddressFamilyUnsupported;
    const fd: c.fd_t = @intCast(rc);
    posix_handle.setCloseOnExec(fd);
    return fd;
}

fn bindError(rc: anytype) error{ AddressInUse, AccessDenied, AddressUnavailable } {
    return switch (std.posix.errno(rc)) {
        .ADDRINUSE => error.AddressInUse,
        .ACCES => error.AccessDenied,
        else => error.AddressUnavailable,
    };
}

pub fn listenLoopback(port: u16) !@import("../ipc.zig").LoopbackListener {
    var attempts: u8 = 0;
    while (true) : (attempts += 1) {
        const fd = try tcpSocket(c.AF.INET);
        errdefer _ = c.close(fd);
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int));
        var addr: c.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        };
        const rc = c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in));
        if (rc != 0) return bindError(rc);
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.AddressUnavailable;
        const actual = std.mem.bigToNative(u16, addr.port);

        const guard = guardIp6(actual) catch |err| {
            // An ephemeral port that is busy on ::1: pick another.
            if (port == 0 and attempts < 8) {
                _ = c.close(fd);
                continue;
            }
            return err;
        };
        errdefer if (guard) |g| {
            _ = c.close(g);
        };
        if (c.listen(fd, loopback_backlog) != 0) return error.AddressInUse;
        return .{ .handle = fd, .port = actual, .guard = guard };
    }
}

/// Bind `[::1]:port` without SO_REUSEADDR and without listening: connections
/// there are refused (so clients use 127.0.0.1) and nobody else can bind it.
fn guardIp6(port: u16) error{AddressInUse}!?c.fd_t {
    const fd = tcpSocket(c.AF.INET6) catch return null;
    var loopback: [16]u8 = @splat(0);
    loopback[15] = 1;
    const addr: c.sockaddr.in6 = .{
        .port = std.mem.nativeToBig(u16, port),
        .flowinfo = 0,
        .addr = loopback,
        .scope_id = 0,
    };
    const rc = c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6));
    if (rc == 0) return fd;
    const in_use = std.posix.errno(rc) == .ADDRINUSE;
    _ = c.close(fd);
    return if (in_use) error.AddressInUse else null;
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
        const rc = c.accept(listener, null, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const fd: c.fd_t = @intCast(rc);
                posix_handle.setCloseOnExec(fd);
                return fd;
            },
            .INTR => continue,
            else => return null,
        }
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
    const opened = c.open(z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (!ok(opened)) return error.LockOpenFailed;
    const fd: c.fd_t = @intCast(opened);
    errdefer _ = c.close(fd);
    while (true) {
        const rc = c.flock(fd, std.posix.LOCK.EX);
        if (rc == 0) return fd;
        if (std.posix.errno(rc) == .INTR) continue;
        return error.LockFailed;
    }
}

pub fn lockRelease(fd: c.fd_t) void {
    _ = c.flock(fd, std.posix.LOCK.UN);
    _ = c.close(fd);
}
