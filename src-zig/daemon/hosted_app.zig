//! An app loaded into the daemon: loading, its worker thread and unloading.

const std = @import("std");
const config_mod = @import("../config.zig");
const Config = config_mod.Config;
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const bridge_mod = @import("../bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("../server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const app_core = @import("../app_core.zig");
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const BuiltinFs = builtin_fs_mod.BuiltinFs;
const files_mod = @import("../files/grants.zig");
const FileGrants = files_mod.FileGrants;
const log_mod = @import("../util/log.zig");
const origin_mod = @import("origin.zig");
const daemon_mod = @import("daemon.zig");
const WORKER_STACK_SIZE = daemon_mod.WORKER_STACK_SIZE;
const Daemon = daemon_mod.Daemon;

pub const TargetEntry = struct {
    target_id: []u8,
    session_id: []u8,
    instance_key: ?[]u8 = null,
    window_identity: ?[]u8 = null,
    /// Owner scope for launcher-granted file capabilities of this window.
    /// `0` when the window was opened without file arguments.
    grant_scope: u64 = 0,

    pub fn deinit(self: *const TargetEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.target_id);
        allocator.free(self.session_id);
        if (self.instance_key) |k| allocator.free(k);
        if (self.window_identity) |w| allocator.free(w);
    }
};

pub const DaemonApp = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    slug: []u8,
    config_key: []u8,
    app_id: []u8,
    origin: []u8,
    ws_url: []u8,
    working_dir: []u8,
    config: Config,

    native_cap: ?NativeCapability = null,
    /// Built-in `fs_*` functions, if the config opts in. Runs on `worker_thread`,
    /// inside the worker's Landlock sandbox when that is enabled.
    builtin_fs: ?*BuiltinFs = null,
    /// Per-app file-grant registry. Created with the app, wired into the app's
    /// bridge (native `grant_file` callbacks and `/_aerogel/file/<token>` on
    /// this app's origin), and freed on unload. Tokens never resolve on another
    /// app's origin because each app's sub_server consults only this registry.
    files: *FileGrants,
    bridge: *BridgeServer,
    sub_server: *BridgeHttpServer,
    worker_thread: ?std.Thread = null,

    targets: std.ArrayList(TargetEntry) = .empty,
    unloading: bool = false,

    pub fn workerMain(self: *DaemonApp) void {
        app_core.sandboxThread(self.allocator, self.slug, &self.config, self.working_dir, self.builtin_fs);
        app_core.serveCalls(self.bridge);
    }

    pub fn startWorker(self: *DaemonApp) !void {
        if ((self.native_cap == null and self.builtin_fs == null) or self.worker_thread != null) return;
        self.bridge.queue.stopping.store(false, .release);
        self.worker_thread = try std.Thread.spawn(.{ .stack_size = WORKER_STACK_SIZE }, workerMain, .{self});
    }

    pub fn deinit(self: *DaemonApp) void {
        self.unloading = true;
        self.bridge.stopWorker();
        if (self.worker_thread) |th| {
            th.join();
            self.worker_thread = null;
        }

        for (self.targets.items) |t| t.deinit(self.allocator);
        self.targets.deinit(self.allocator);

        self.sub_server.deinit();
        self.bridge.deinit();
        if (self.builtin_fs) |b| b.deinit();
        self.files.deinit();
        if (self.native_cap) |*nc| nc.deinit();
        self.config.deinit();

        self.allocator.free(self.slug);
        self.allocator.free(self.config_key);
        self.allocator.free(self.app_id);
        self.allocator.free(self.origin);
        self.allocator.free(self.ws_url);
        self.allocator.free(self.working_dir);
        self.allocator.destroy(self);
    }
};

/// Revoke the grants owned by a closing window (window-scoped launcher files).
pub fn revokeWindowGrants(app: *DaemonApp, entry: *const TargetEntry) void {
    if (entry.grant_scope != 0) {
        _ = app.files.revokeScope(entry.grant_scope);
    }
}

pub const AttachAppParams = struct {
    app_id: []const u8,
    origin: []const u8,
    ws_url: []const u8,
    working_dir: []const u8,
    config: Config,
    native_cap: ?NativeCapability = null,
    services: app_core.Services,
};

/// Register an already-constructed app (e.g. from `App` in single-app mode) on
/// this daemon. The daemon takes ownership of `config`, `native_cap`, and `services`.
pub fn attachSingleApp(self: *Daemon, params: AttachAppParams) !*DaemonApp {
    const slug = try origin_mod.sanitizeAppSlug(self.allocator, params.app_id);
    errdefer self.allocator.free(slug);
    const config_key = try self.allocator.dupe(u8, slug);
    errdefer self.allocator.free(config_key);
    const app_id_owned = try self.allocator.dupe(u8, params.app_id);
    errdefer self.allocator.free(app_id_owned);
    const origin_owned = try self.allocator.dupe(u8, params.origin);
    errdefer self.allocator.free(origin_owned);
    const ws_url_owned = try self.allocator.dupe(u8, params.ws_url);
    errdefer self.allocator.free(ws_url_owned);
    const wd_owned = try self.allocator.dupe(u8, params.working_dir);
    errdefer self.allocator.free(wd_owned);

    const app = try self.allocator.create(DaemonApp);
    errdefer self.allocator.destroy(app);
    app.* = .{
        .allocator = self.allocator,
        .io = self.io,
        .slug = slug,
        .config_key = config_key,
        .app_id = app_id_owned,
        .origin = origin_owned,
        .ws_url = ws_url_owned,
        .working_dir = wd_owned,
        .config = params.config,
        .native_cap = params.native_cap,
        .builtin_fs = params.services.builtin_fs,
        .files = params.services.files,
        .bridge = params.services.bridge,
        .sub_server = params.services.server,
    };

    try self.apps_by_slug.ensureUnusedCapacity(1);
    try self.apps_by_config.ensureUnusedCapacity(1);
    self.loop.attachOutbox(app.bridge);
    try app.startWorker();

    self.apps_by_slug.putAssumeCapacity(app.slug, app);
    self.apps_by_config.putAssumeCapacity(app.config_key, app);
    self.single_app = app;
    return app;
}

pub fn getOrLoadApp(
    self: *Daemon,
    abs_config_path: []const u8,
    variant: ?[]const u8,
    app_dir_override: ?[]const u8,
) !*DaemonApp {
    var key_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const config_key = if (variant) |v|
        (if (v.len > 0) try std.fmt.bufPrint(&key_buf, "{s}#{s}", .{ abs_config_path, v }) else abs_config_path)
    else
        abs_config_path;

    if (self.apps_by_config.get(config_key)) |existing| {
        if (!existing.unloading) return existing;
    }

    var cfg = try Config.fromFile(self.allocator, self.io, abs_config_path, variant);
    errdefer cfg.deinit();

    const base_dir = if (app_dir_override) |d|
        (if (d.len > 0) d else (std.fs.path.dirname(abs_config_path) orelse "."))
    else
        (std.fs.path.dirname(abs_config_path) orelse ".");
    const abs_wd = try std.fs.path.resolve(self.allocator, &.{base_dir});
    errdefer self.allocator.free(abs_wd);

    const raw_app_id = cfg.appId orelse std.fs.path.basename(abs_wd);
    var slug = try origin_mod.sanitizeAppSlug(self.allocator, raw_app_id);
    errdefer self.allocator.free(slug);

    if (self.apps_by_slug.contains(slug)) {
        const salted_input = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ raw_app_id, config_key });
        defer self.allocator.free(salted_input);
        self.allocator.free(slug);
        slug = try origin_mod.sanitizeAppSlug(self.allocator, salted_input);
    }

    const app_id_owned = try self.allocator.dupe(u8, raw_app_id);
    errdefer self.allocator.free(app_id_owned);
    const config_key_owned = try self.allocator.dupe(u8, config_key);
    errdefer self.allocator.free(config_key_owned);
    const app_origin = try origin_mod.formatOrigin(self.allocator, slug, self.http_port);
    errdefer self.allocator.free(app_origin);
    const ws_url = try std.fmt.allocPrint(self.allocator, "ws://{s}.localhost:{d}{s}", .{ slug, self.http_port, bridge_mod.WsPath });
    errdefer self.allocator.free(ws_url);

    var native_cap: ?NativeCapability = null;
    errdefer if (native_cap) |*nc| nc.deinit();
    if (cfg.loadLibrary) |libs| {
        if (libs.len > 0) {
            native_cap = try app_core.loadNativeFrom(self.allocator, self.io, slug, abs_wd, libs[0]);
        }
    }

    const cfg_app_dir = cfg.appDirectory orelse ".";
    const resolved_app_dir = if (std.fs.path.isAbsolute(cfg_app_dir))
        try self.allocator.dupe(u8, cfg_app_dir)
    else
        try std.fs.path.resolve(self.allocator, &.{ abs_wd, cfg_app_dir });
    defer self.allocator.free(resolved_app_dir);

    const app = try self.allocator.create(DaemonApp);
    errdefer self.allocator.destroy(app);

    app.* = .{
        .allocator = self.allocator,
        .io = self.io,
        .slug = slug,
        .config_key = config_key_owned,
        .app_id = app_id_owned,
        .origin = app_origin,
        .ws_url = ws_url,
        .working_dir = abs_wd,
        .config = cfg,
        .native_cap = native_cap,
        .files = undefined,
        .bridge = undefined,
        .sub_server = undefined,
    };
    cfg = .{};
    native_cap = null;
    // `app` owns these now; its struct is destroyed last on failure.
    errdefer app.config.deinit();
    errdefer if (app.native_cap) |*nc| nc.deinit();

    const services = try app_core.createServices(self.allocator, self.io, .{
        .label = slug,
        .native = if (app.native_cap) |*nc| nc else null,
        .origin = app.origin,
        .config = &app.config,
        .base_dir = abs_wd,
        .home = self.environ_map.get("HOME"),
        .listen = false,
        .port = self.http_port,
        .assets = .{ .disk = resolved_app_dir },
        .working_dir = app.working_dir,
        .ws_handoff = self.loop.wsHandoff(),
    });
    errdefer services.files.deinit();
    errdefer if (services.builtin_fs) |b| b.deinit();
    errdefer services.bridge.deinit();
    errdefer services.server.deinit();
    app.files = services.files;
    app.builtin_fs = services.builtin_fs;
    app.bridge = services.bridge;
    app.sub_server = services.server;
    self.loop.attachOutbox(services.bridge);

    // Reserve first: nothing may fail once the worker thread is running.
    try self.apps_by_slug.ensureUnusedCapacity(1);
    try self.apps_by_config.ensureUnusedCapacity(1);
    try app.startWorker();

    self.apps_by_slug.putAssumeCapacity(app.slug, app);
    self.apps_by_config.putAssumeCapacity(app.config_key, app);

    log_mod.logger.info("[daemon:{s}] App loaded (origin={s}, native={}, workerStack={d}KB)", .{
        app.slug, app.origin, app.native_cap != null, WORKER_STACK_SIZE / 1024,
    });
    return app;
}

pub fn detachApp(self: *Daemon, app: *DaemonApp) void {
    app.unloading = true;
    _ = self.apps_by_slug.remove(app.slug);
    _ = self.apps_by_config.remove(app.config_key);
    self.pending_unloads.append(self.allocator, app) catch {};
}

pub fn reapPendingUnloads(self: *Daemon) void {
    if (self.pending_unloads.items.len == 0) return;
    const batch = self.pending_unloads.toOwnedSlice(self.allocator) catch return;
    defer self.allocator.free(batch);

    for (batch) |app| {
        log_mod.logger.info("[daemon:{s}] Unloading native module (unloadOnClose)", .{app.slug});
        self.loop.closeConnsForBridge(app.bridge);
        self.loop.engine.forgetGrants(app.files);
        app.deinit();
    }
}
