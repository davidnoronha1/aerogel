//! What an app needs behind its pages, whichever host runs it: the standalone
//! `App` (one app per process) or the daemon (many). The host owns the pieces
//! and serves the pages; this builds them and runs their calls.

const std = @import("std");
const log_mod = @import("util/log.zig");
const native_mod = @import("native.zig");
const bridge_mod = @import("bridge/bridge.zig");
const config_mod = @import("config.zig");
const files_mod = @import("files/grants.zig");
const builtin_fs_mod = @import("files/builtin_fs.zig");
const sandbox_mod = @import("security/sandbox.zig");

const NativeCapability = native_mod.NativeCapability;
const BridgeServer = bridge_mod.BridgeServer;
const BuiltinFs = builtin_fs_mod.BuiltinFs;
const FileGrants = files_mod.FileGrants;
const Config = config_mod.Config;

/// Load the app's native library. A failure is logged and the app runs without it.
pub fn loadNative(allocator: std.mem.Allocator, io: std.Io, label: []const u8, path: []const u8) ?NativeCapability {
    log_mod.logger.info("[{s}] Loading native library: {s}", .{ label, path });
    return NativeCapability.load(allocator, io, path) catch |err| {
        if (err == error.LibcDependencyInNolibcHost) {
            log_mod.logger.warn("[{s}] Skipped loading '{s}' on libc-free host. Run with the standard 'aerogel' binary (with libc) to use native C/glibc libraries.", .{ label, path });
        } else {
            log_mod.logger.err("[{s}] Failed to load native library {s}: {any}", .{ label, path, err });
        }
        return null;
    };
}

pub const Bridge = struct {
    server: *BridgeServer,
    /// Null unless the config opts in. The caller frees it after `server`.
    builtin_fs: ?*BuiltinFs,
};

pub const BridgeOptions = struct {
    label: []const u8,
    /// Must stay at this address while the bridge lives.
    native: ?*NativeCapability,
    origin: []const u8,
    config: *const Config,
    /// Relative `builtinFs` roots resolve against this.
    base_dir: []const u8,
    /// The app's file grants, for native grants and `builtinFs`.
    files: *FileGrants,
    home: ?[]const u8,
};

/// A bridge with the app's grants, built-in functions and native callbacks wired up.
pub fn createBridge(allocator: std.mem.Allocator, io: std.Io, options: BridgeOptions) !Bridge {
    const server = try BridgeServer.init(allocator, io, options.native, options.origin, options.config.permissions);
    server.files = options.files;

    var builtin_fs: ?*BuiltinFs = null;
    if (options.config.builtinFs) |bc| {
        builtin_fs = BuiltinFs.init(allocator, options.base_dir, bc, options.files, options.home) catch |err| blk: {
            log_mod.logger.err("[{s}] builtinFs disabled: {any}", .{ options.label, err });
            break :blk null;
        };
        if (builtin_fs) |b| {
            server.attachBuiltinFs(b) catch |err| {
                log_mod.logger.err("[{s}] builtinFs disabled: {any}", .{ options.label, err });
                b.deinit();
                builtin_fs = null;
            };
        }
    }

    server.installHostApi();
    return .{ .server = server, .builtin_fs = builtin_fs };
}

/// Apply the config's sandbox to the calling thread, which will run native code.
/// Does nothing unless the config enables it.
pub fn sandboxThread(
    allocator: std.mem.Allocator,
    io: std.Io,
    label: []const u8,
    config: *const Config,
    working_dir: ?[]const u8,
    builtin_fs: ?*const BuiltinFs,
) void {
    if (!config.permissions.sandbox.enabled) return;
    const extra = if (builtin_fs) |b| b.sandboxPaths(allocator) catch null else null;
    defer if (extra) |e| {
        allocator.free(e.read);
        allocator.free(e.write);
    };
    sandbox_mod.applySandbox(
        allocator,
        io,
        config.permissions.sandbox,
        config.allowedPaths,
        working_dir,
        if (extra) |e| e.read else @as([]const []const u8, &.{}),
        if (extra) |e| e.write else @as([]const []const u8, &.{}),
    ) catch |err| {
        log_mod.logger.warn("[{s}] Failed to apply sandbox: {any}", .{ label, err });
    };
}

/// Run the bridge's calls on this thread until it is told to stop.
pub fn serveCalls(bridge: *BridgeServer) void {
    while (bridge.waitForNativeCall()) |req| bridge.executeNativeCall(req);
}
