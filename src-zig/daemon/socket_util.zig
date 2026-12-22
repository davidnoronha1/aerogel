//! POSIX helpers for the daemon control socket, lock file, peer credentials,
//! and cryptographically random bridge secrets.

const std = @import("std");
const builtin = @import("builtin");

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

/// Resolve `$XDG_RUNTIME_DIR/aerogel/{daemon.sock,daemon.lock,daemon.log}`
/// (falling back to `/tmp/aerogel-<uid>/` when `XDG_RUNTIME_DIR` is unset).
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
        if (environ.get("XDG_RUNTIME_DIR")) |xdg| {
            if (xdg.len > 0) {
                break :blk try std.fs.path.join(allocator, &.{ xdg, "aerogel" });
            }
        }
        const uid: u32 = if (builtin.os.tag == .linux or builtin.os.tag == .macos)
            @intCast(std.c.geteuid())
        else
            0;
        break :blk try std.fmt.allocPrint(allocator, "/tmp/aerogel-{d}", .{uid});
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

/// Ensure the runtime directory exists with mode `0700`.
///
/// Opens the directory with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` before
/// calling `fchmod` or inspecting metadata, preventing symlink attacks on the
/// `/tmp/aerogel-<uid>` fallback (when `XDG_RUNTIME_DIR` is unset).
pub fn ensurePrivateDir(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        error.NotDir => return error.RuntimeDirNotDirectory,
        else => return err,
    };
    if (builtin.os.tag == .windows) return;

    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);

    if (builtin.os.tag != .linux) {
        if (std.c.chmod(z.ptr, 0o700) != 0) return error.ChmodFailed;
        return;
    }

    const dir_fd = std.c.open(
        z.ptr,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0),
    );
    if (dir_fd < 0) return error.RuntimeDirNotDirectory;
    defer _ = std.c.close(dir_fd);

    const linux = std.os.linux;
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const req_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
    const rc = linux.statx(dir_fd, "", linux.AT.EMPTY_PATH, req_mask, &st);
    if (@as(isize, @bitCast(rc)) < 0) return error.StatFailed;
    if (!st.mask.TYPE or !st.mask.MODE or !st.mask.UID) return error.StatFailed;

    const S_IFMT: u16 = 0o170000;
    const S_IFDIR: u16 = 0o040000;
    if ((st.mode & S_IFMT) != S_IFDIR) return error.RuntimeDirNotDirectory;
    if (st.uid != std.c.geteuid()) return error.RuntimeDirWrongOwner;

    if ((st.mode & 0o777) != 0o700) {
        if (std.c.fchmod(dir_fd, 0o700) != 0) return error.ChmodFailed;
        var st2: linux.Statx = std.mem.zeroes(linux.Statx);
        const rc2 = linux.statx(dir_fd, "", linux.AT.EMPTY_PATH, req_mask, &st2);
        if (@as(isize, @bitCast(rc2)) < 0) return error.StatFailed;
        if ((st2.mode & 0o777) != 0o700) return error.RuntimeDirInsecureMode;
    }
}

const sockaddr_un = std.c.sockaddr.un;

fn fillSockaddrUn(path: []const u8) !sockaddr_un {
    var addr = std.mem.zeroes(sockaddr_un);
    addr.family = std.c.AF.UNIX;
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    return addr;
}

/// Create, bind (mode 0600), and listen on a Unix domain stream socket.
/// Removes any stale socket file if nothing is listening on it.
pub fn listenUnix(allocator: std.mem.Allocator, path: []const u8) !std.posix.fd_t {
    // Reject if another live daemon is already bound.
    if (connectUnix(path)) |fd| {
        _ = std.c.close(fd);
        return error.DaemonAlreadyRunning;
    } else |_| {}

    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);

    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(fd);

    const addr = try fillSockaddrUn(path);
    const old_umask = std.c.umask(0o177);
    const bind_rc = std.c.bind(fd, @ptrCast(&addr), @sizeOf(sockaddr_un));
    _ = std.c.umask(old_umask);
    if (bind_rc != 0) return error.BindFailed;

    if (std.c.chmod(z.ptr, 0o600) != 0) return error.ChmodFailed;

    if (std.c.listen(fd, 32) != 0) return error.ListenFailed;
    return fd;
}

/// Connect to a Unix domain stream socket.
pub fn connectUnix(path: []const u8) !std.posix.fd_t {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(fd);

    const addr = try fillSockaddrUn(path);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) {
        return error.ConnectFailed;
    }
    return fd;
}

/// Verify that the peer on a Unix domain socket has the same effective UID as us.
pub fn verifyPeerUid(fd: std.posix.fd_t) bool {
    if (builtin.os.tag != .linux) return true;
    const ucred = extern struct {
        pid: std.c.pid_t,
        uid: std.c.uid_t,
        gid: std.c.gid_t,
    };
    var cred: ucred = undefined;
    var len: std.c.socklen_t = @sizeOf(ucred);
    const SO_PEERCRED: u32 = 17;
    if (std.c.getsockopt(fd, std.c.SOL.SOCKET, SO_PEERCRED, @ptrCast(&cred), &len) != 0) {
        return false;
    }
    return cred.uid == std.c.geteuid();
}

/// Unlink a socket path, ignoring ENOENT.
pub fn unlinkQuiet(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);
}

/// Acquire an exclusive advisory lock (`flock`) on `path`. Returns the lock fd.
pub fn acquireLock(allocator: std.mem.Allocator, path: []const u8) !std.posix.fd_t {
    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    const fd = std.c.open(z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.LockOpenFailed;
    errdefer _ = std.c.close(fd);
    while (true) {
        const rc = std.c.flock(fd, std.c.LOCK.EX);
        if (rc == 0) return fd;
        if (std.posix.errno(rc) == .INTR) continue;
        return error.LockFailed;
    }
}

pub fn releaseLock(fd: std.posix.fd_t) void {
    _ = std.c.flock(fd, std.c.LOCK.UN);
    _ = std.c.close(fd);
}

/// Generate a cryptographically random 128-bit lowercase hex string (32 chars).
pub fn secureRandomHex16() [32]u8 {
    var raw: [16]u8 = undefined;
    if (builtin.os.tag == .linux) {
        var filled: usize = 0;
        while (filled < raw.len) {
            const res = std.os.linux.getrandom(raw[filled..].ptr, raw.len - filled, 0);
            const signed: isize = @bitCast(res);
            if (signed < 0) {
                const err = std.posix.errno(signed);
                if (err == .INTR) continue;
                break;
            }
            filled += @intCast(signed);
        }
        if (filled == raw.len) return std.fmt.bytesToHex(raw, .lower);
    }
    const urandom = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (urandom >= 0) {
        defer _ = std.c.close(urandom);
        var filled: usize = 0;
        while (filled < raw.len) {
            const n = std.c.read(urandom, raw[filled..].ptr, raw.len - filled);
            if (n <= 0) break;
            filled += @intCast(n);
        }
        if (filled == raw.len) return std.fmt.bytesToHex(raw, .lower);
    }
    @panic("CSPRNG unavailable for bridge secret generation");
}

test "socket_util: unix socket bind/connect/peercred/unlink" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    const path = "/tmp/aerogel-test-daemon-sock.sock";
    unlinkQuiet(alloc, path);
    defer unlinkQuiet(alloc, path);

    const listener = try listenUnix(alloc, path);
    defer _ = std.c.close(listener);

    const client_fd = try connectUnix(path);
    defer _ = std.c.close(client_fd);

    const server_fd = std.c.accept(listener, null, null);
    try std.testing.expect(server_fd >= 0);
    defer _ = std.c.close(server_fd);

    try std.testing.expect(verifyPeerUid(server_fd));
    try std.testing.expect(verifyPeerUid(client_fd));

    const hex = secureRandomHex16();
    try std.testing.expectEqual(@as(usize, 32), hex.len);
}

test "socket_util: ensurePrivateDir rejects symlinks and enforces 0700" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const real_dir = "/tmp/aerogel-test-priv-dir";
    const link_path = "/tmp/aerogel-test-priv-link";
    const file_path = "/tmp/aerogel-test-priv-file";

    _ = std.c.rmdir(real_dir);
    unlinkQuiet(alloc, link_path);
    unlinkQuiet(alloc, file_path);
    defer {
        _ = std.c.rmdir(real_dir);
        unlinkQuiet(alloc, link_path);
        unlinkQuiet(alloc, file_path);
    }

    try ensurePrivateDir(alloc, io, real_dir);
    // Re-running on an existing owned dir succeeds.
    try ensurePrivateDir(alloc, io, real_dir);

    // Symlink must be refused.
    const rc = std.os.linux.symlink(real_dir, link_path);
    try std.testing.expectEqual(@as(usize, 0), rc);
    try std.testing.expectError(error.RuntimeDirNotDirectory, ensurePrivateDir(alloc, io, link_path));

    // Regular file must be refused.
    const ffd = std.c.open(file_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(ffd >= 0);
    _ = std.c.close(ffd);
    try std.testing.expectError(error.RuntimeDirNotDirectory, ensurePrivateDir(alloc, io, file_path));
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
