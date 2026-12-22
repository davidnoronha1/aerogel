//! Windows IPC.
//!
//! NOT IMPLEMENTED (cannot be verified from Linux). Plan: AF_UNIX (Windows 10
//! 1803+) or a named pipe under %LOCALAPPDATA%\aerogel, peer check via the
//! named-pipe client token or an owner-only ACL, and a named mutex as the
//! single-instance lock. Until then every call fails and `peerIsSameUser`
//! refuses, so launchers fall back to standalone mode.

const std = @import("std");
const windows = std.os.windows;

const H = windows.HANDLE;

pub fn defaultRuntimeDir(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    const base = environ.get("LOCALAPPDATA") orelse environ.get("TEMP") orelse "C:\\Temp";
    return std.fs.path.join(allocator, &.{ base, "aerogel", "run" });
}

pub fn listen(allocator: std.mem.Allocator, path: []const u8) !H {
    _ = allocator;
    _ = path;
    return error.Unsupported;
}

pub fn connect(path: []const u8) !H {
    _ = path;
    return error.Unsupported;
}

pub fn accept(listener: H) ?H {
    _ = listener;
    return null;
}

pub fn peerIsSameUser(conn: H) bool {
    _ = conn;
    return false;
}

pub fn removeEndpoint(allocator: std.mem.Allocator, path: []const u8) void {
    _ = allocator;
    _ = path;
}

pub fn lockAcquire(allocator: std.mem.Allocator, path: []const u8) !H {
    _ = allocator;
    _ = path;
    return error.Unsupported;
}

pub fn lockRelease(h: H) void {
    _ = h;
}

pub fn listenLoopback(port: u16) !@import("../ipc.zig").LoopbackListener {
    _ = port;
    return error.Unsupported;
}
