//! What an app needs behind its pages, whichever host runs it: the standalone
//! `App` (one app per process) or the daemon (many). The host owns the pieces
//! and serves the pages; this builds them and runs their calls.

const std = @import("std");
const log_mod = @import("util/log.zig");
const native_mod = @import("native.zig");
const bridge_mod = @import("bridge/bridge.zig");
const host_api = @import("bridge/host_api.zig");
const config_mod = @import("config.zig");
const files_mod = @import("files/grants.zig");
const builtin_fs_mod = @import("files/builtin_fs.zig");
const sandbox_mod = @import("security/sandbox.zig");
const server_mod = @import("server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;

const NativeCapability = native_mod.NativeCapability;
const BridgeServer = bridge_mod.BridgeServer;
const BuiltinFs = builtin_fs_mod.BuiltinFs;
const FileGrants = files_mod.FileGrants;
const Config = config_mod.Config;

/// Load the app's native library, a relative path being taken from `base_dir`.
/// A failure is logged and the app runs without it.
pub fn loadNativeFrom(allocator: std.mem.Allocator, io: std.Io, label: []const u8, base_dir: []const u8, path: []const u8) !?NativeCapability {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const full = try config_mod.pathIn(arena.allocator(), base_dir, path);
    log_mod.logger.info("[{s}] Loading native library: {s}", .{ label, full });
    return NativeCapability.load(allocator, io, full) catch |err| {
        if (err == error.LibcDependencyInNolibcHost) {
            log_mod.logger.warn("[{s}] Skipped loading '{s}' on libc-free host. Run with the standard 'aerogel' binary (with libc) to use native C/glibc libraries.", .{ label, full });
        } else {
            log_mod.logger.err("[{s}] Failed to load native library {s}: {any}", .{ label, full, err });
        }
        return null;
    };
}

/// Load every path, in order. A library that fails to load is logged and left
/// out; function ids span the ones that did load, in this order.
pub fn loadAllNativesFrom(
    allocator: std.mem.Allocator,
    io: std.Io,
    label: []const u8,
    base_dir: []const u8,
    paths: []const []const u8,
) !native_mod.LibraryList {
    var list = native_mod.LibraryList.init(allocator);
    errdefer native_mod.deinitAll(&list);
    for (paths) |path| {
        if (try loadNativeFrom(allocator, io, label, base_dir, path)) |cap| try list.append(cap);
    }
    return list;
}

/// What stands behind an app's pages. The host owns all of it, and frees the
/// server first, then the bridge, `builtin_fs` and the grants.
pub const Services = struct {
    files: *FileGrants,
    bridge: *BridgeServer,
    /// Null unless the config opts in.
    builtin_fs: ?*BuiltinFs,
    /// Serves the bridge and the app's files.
    server: *BridgeHttpServer,
};

pub const ServicesOptions = struct {
    label: []const u8,
    /// The app's loaded libraries, in load order. Must stay at these addresses
    /// while the bridge lives.
    natives: []NativeCapability,
    origin: []const u8,
    config: *const Config,
    /// Relative `builtinFs` roots resolve against this.
    base_dir: []const u8,
    home: ?[]const u8,
    /// Listen on `port`. Otherwise the server only answers requests the host
    /// hands to it, and `port` is the port the host listens on.
    listen: bool,
    port: u16,
    assets: server_mod.AssetSource,
    working_dir: ?[]const u8,
    ws_handoff: ?server_mod.WsHandoff = null,
};

pub fn createServices(allocator: std.mem.Allocator, io: std.Io, options: ServicesOptions) !Services {
    const files = try FileGrants.init(allocator, io);
    errdefer files.deinit();
    const bridge = try BridgeServer.init(allocator, io, options.natives, options.config.permissions);
    var builtin_fs: ?*BuiltinFs = null;
    errdefer if (builtin_fs) |b| b.deinit();
    errdefer bridge.deinit();
    // Native grants and `/_aerogel/file/*` use this app's own registry.
    bridge.files = files;

    if (options.config.builtinFs) |bc| {
        builtin_fs = BuiltinFs.init(allocator, options.base_dir, bc, files, options.home) catch |err| blk: {
            log_mod.logger.err("[{s}] builtinFs disabled: {any}", .{ options.label, err });
            break :blk null;
        };
        if (builtin_fs) |b| {
            bridge.attachBuiltinFs(b) catch |err| {
                log_mod.logger.err("[{s}] builtinFs disabled: {any}", .{ options.label, err });
                b.deinit();
                builtin_fs = null;
            };
        }
    }
    host_api.install(bridge);

    const server = try BridgeHttpServer.init(allocator, io, .{
        .port = options.port,
        .origin = options.origin,
        .assets = options.assets,
        .working_dir = options.working_dir,
        .allowed_paths = options.config.allowedPaths,
        .listen = options.listen,
        .bridge = bridge,
        .ws_handoff = options.ws_handoff,
    });
    errdefer server.deinit();
    try server.addDefaultMiddleware();

    return .{ .files = files, .bridge = bridge, .builtin_fs = builtin_fs, .server = server };
}

/// Apply the config's sandbox to the calling thread, which will run native code.
/// Does nothing unless the config enables it.
pub fn sandboxThread(
    allocator: std.mem.Allocator,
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
    while (bridge.queue.wait()) |req| bridge.executeNativeCall(req);
}
