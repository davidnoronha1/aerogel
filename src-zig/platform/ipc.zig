//! Local IPC for the daemon: a per-user control socket, a same-user check on
//! the peer, and a single-instance lock.
//!
//! | Piece             | Linux                     | posix (macOS/BSD)                | Windows         |
//! |-------------------|---------------------------|----------------------------------|-----------------|
//! | control channel   | AF_UNIX in $XDG_RUNTIME_DIR | AF_UNIX in $TMPDIR (per-user on macOS) or /tmp/aerogel-<uid> | unsupported |
//! | peer is same user | SO_PEERCRED               | getpeereid                       | unsupported (refuses) |
//! | one daemon only   | flock                     | flock                            | unsupported     |
//!
//! Windows (AF_UNIX on Win10+ or a named pipe, client token check, named
//! mutex) is the documented plan; it is not implemented because it cannot be
//! verified here. Launchers on Windows fall back to standalone mode.

const std = @import("std");
const builtin = @import("builtin");
const handle = @import("handle.zig");

const impl = switch (builtin.os.tag) {
    .linux => @import("linux/ipc.zig"),
    .windows => @import("windows/ipc.zig"),
    else => @import("posix/ipc.zig"),
};

/// The per-user directory that holds the daemon's socket, lock and log.
pub fn defaultRuntimeDir(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    return impl.defaultRuntimeDir(allocator, environ);
}

/// Create, bind (owner-only) and listen on the control endpoint at `path`.
/// Fails with `error.DaemonAlreadyRunning` if something answers there;
/// removes a stale endpoint otherwise.
pub fn listen(allocator: std.mem.Allocator, path: []const u8) !handle.Handle {
    return impl.listen(allocator, path);
}

/// Connect to the control endpoint at `path` (blocking).
pub fn connect(path: []const u8) !handle.Handle {
    return impl.connect(path);
}

/// Accept one pending connection on a non-blocking stream listener (the
/// control socket, or the daemon's TCP listener), or null. The returned
/// handle is close-on-exec, so spawned browsers never inherit it.
pub fn accept(listener: handle.Handle) ?handle.Handle {
    return impl.accept(listener);
}

/// True only if the connected peer runs as our effective user. Backends
/// without a reliable check return false (refuse).
pub fn peerIsSameUser(conn: handle.Handle) bool {
    return impl.peerIsSameUser(conn);
}

/// Remove the endpoint file at `path`, ignoring errors.
pub fn removeEndpoint(allocator: std.mem.Allocator, path: []const u8) void {
    impl.removeEndpoint(allocator, path);
}

/// An exclusive, process-lifetime lock (released on exit or crash).
pub const InstanceLock = struct {
    h: handle.Handle,

    /// Block until the lock at `path` is ours.
    pub fn acquire(allocator: std.mem.Allocator, path: []const u8) !InstanceLock {
        return .{ .h = try impl.lockAcquire(allocator, path) };
    }

    pub fn release(self: *InstanceLock) void {
        impl.lockRelease(self.h);
        self.h = handle.invalid;
    }
};

test "ipc: listen/connect/peer check/accept/remove" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "/tmp/aerogel-test-daemon-sock.sock";
    removeEndpoint(alloc, path);
    defer removeEndpoint(alloc, path);

    const listener = try listen(alloc, path);
    defer handle.close(listener);
    try std.testing.expectError(error.DaemonAlreadyRunning, listen(alloc, path));

    const client_fd = try connect(path);
    defer handle.close(client_fd);

    const server_fd = accept(listener) orelse return error.AcceptFailed;
    defer handle.close(server_fd);

    try std.testing.expect(peerIsSameUser(server_fd));
    try std.testing.expect(peerIsSameUser(client_fd));
}

test "ipc: instance lock" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "/tmp/aerogel-test-instance.lock";
    var l = try InstanceLock.acquire(alloc, path);
    l.release();
    var l2 = try InstanceLock.acquire(alloc, path);
    l2.release();
    removeEndpoint(alloc, path);
}
