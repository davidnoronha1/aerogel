//! Single-app launcher over the shared `Daemon` host: loads config / embedded
//! packages, attaches the app to a `Daemon` configured with no control socket
//! and `exit_on_last_window = true`, wires optional `autoRun` and installer
//! hooks, and runs the exact same Chromium/CDP/event-loop path as daemon mode.

const std = @import("std");
const config_mod = @import("config.zig");
const log_mod = @import("util/log.zig");
const native_mod = @import("native.zig");
const app_core = @import("app_core.zig");
const wrapper_mod = @import("browser/wrapper.zig");
const bridge_mod = @import("bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const Outbox = @import("bridge/outbox.zig").Outbox;
const server_mod = @import("server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const package_mod = @import("packager/package.zig");
const PackageReader = package_mod.PackageReader;
const installer_mod = @import("installer.zig");
const socket_mod = @import("net/socket.zig");
const time_mod = @import("util/time.zig");
const platform = @import("platform/platform.zig");
const path_util = @import("util/path.zig");
const files_mod = @import("files/grants.zig");
const builtin_fs_mod = @import("files/builtin_fs.zig");
const daemon_mod = @import("daemon/daemon.zig");
const Daemon = daemon_mod.Daemon;
const DaemonApp = @import("daemon/hosted_app.zig").DaemonApp;
const FileGrants = files_mod.FileGrants;

const Config = config_mod.Config;
const Tasks = @import("server/tasks.zig").Tasks;
const client = @import("daemon/client.zig");
const socket_util = @import("daemon/socket_util.zig");
const DesktopWindow = @import("desktop.zig");
const capability_mod = @import("capability.zig");

pub const Options = struct {
    /// In-code configuration. Ignored if an embedded package is present or
    /// `config_path` is provided. When used, `App.deinit()` calls `deinit()`
    /// on it (do not double-free caller-owned `Config.fromFile` values).
    config: ?Config = null,
    /// Path to an aerogel.cfg.json file. Embedded packages take precedence.
    config_path: ?[]const u8 = null,
    /// Variant name used when loading `config_path`.
    variant: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    /// Optional browser wrapper command overriding `AEROGEL_BROWSER_WRAPPER`
    /// (empty string disables an env-configured wrapper).
    browser_wrapper: ?[]const u8 = null,
    auto_run_override: ?[]const u8 = null,
    /// Detect a self-extracting package appended to this executable.
    allow_embedded_package: bool = true,
    /// Wire the built-in shortcut installer/uninstaller handlers to the bridge.
    default_installer: bool = true,
    /// Native features compiled into this program, started here and stopped by
    /// `App.deinit()`.
    capabilities: []const capability_mod.Capability = &.{},
    /// Files compiled into this program, which the file server then serves
    /// instead of `config.appDirectory`. They must outlive the app.
    assets: ?[]const server_mod.Asset = null,
    /// Watch `index.html` in `config.appDirectory` (when serving from disk) and
    /// send `aerogel.reload` whenever it changes. Also disables HTTP caching.
    watch_ui: bool = false,
};

const UiWatcher = struct {
    io: std.Io,
    index_path: []u8,
    outbox: *Outbox,
    next_check: i64,
    last_mtime: ?i96 = null,
    last_size: ?u64 = null,

    const interval_ms: i64 = 250;

    fn init(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, outbox: *Outbox, now: i64) !UiWatcher {
        return .{
            .io = io,
            .index_path = try std.fs.path.join(allocator, &.{ dir, "index.html" }),
            .outbox = outbox,
            .next_check = now + interval_ms,
        };
    }

    fn deinit(self: *UiWatcher, allocator: std.mem.Allocator) void {
        allocator.free(self.index_path);
    }

    pub fn deadline(self: *const UiWatcher) ?i64 {
        return self.next_check;
    }

    pub fn step(self: *UiWatcher, _: []const platform.event.PollFd, now: i64) void {
        if (now < self.next_check) return;
        self.next_check = now + interval_ms;
        const file = std.Io.Dir.cwd().openFile(self.io, self.index_path, .{}) catch return;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return;
        if (self.last_mtime) |prev_mtime| {
            if (st.mtime.nanoseconds != prev_mtime or st.size != self.last_size.?) {
                self.last_mtime = st.mtime.nanoseconds;
                self.last_size = st.size;
                self.outbox.sendEvent("aerogel.reload", .{});
            }
            return;
        }
        self.last_mtime = st.mtime.nanoseconds;
        self.last_size = st.size;
    }
};

pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    /// Owned only until handed off to `daemon` in `init()`.
    config: Config,
    origin: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    browser_wrapper: ?[]const u8 = null,
    owned_auto_run: ?[]const u8 = null,
    browser_data_dir: ?[]const u8 = null,

    package: ?PackageReader = null,
    /// Owned only until handed off to `daemon` in `init()`.
    native_caps: native_mod.LibraryList,
    daemon: ?*Daemon = null,
    hosted_app: ?*DaemonApp = null,
    /// Borrowed pointers into `hosted_app` (owned by `daemon`).
    files: ?*FileGrants = null,
    builtin_fs: ?*builtin_fs_mod.BuiltinFs = null,
    bridge: ?*BridgeServer = null,
    server: ?*BridgeHttpServer = null,
    capabilities: ?*capability_mod.Capabilities = null,
    ui_watcher: ?*UiWatcher = null,
    auto_run_child: ?std.process.Child = null,
    install_target_config: ?*Config = null,

    started: bool = false,
    desktop_window: ?DesktopWindow = null,

    pub fn init(process_init: std.process.Init, options: Options) !*App {
        const allocator = process_init.gpa;
        const io = process_init.io;
        time_mod.setIo(io);

        const self = try allocator.create(App);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .environ_map = process_init.environ_map,
            .config = .{},
            .native_caps = native_mod.LibraryList.init(allocator),
        };
        errdefer self.deinit();

        if (options.working_dir) |wd| {
            self.working_dir = try allocator.dupe(u8, wd);
        }
        if (options.browser_wrapper) |bw| {
            self.browser_wrapper = try allocator.dupe(u8, bw);
        }

        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        // 1. Check for a self-extracting package appended to this executable.
        if (options.allow_embedded_package) {
            self.package = PackageReader.openSelf(allocator, io);
        }

        var have_embedded_config = false;
        if (self.package) |*pkg| {
            if (pkg.find("config")) |entry| {
                self.config = try Config.fromSlice(allocator, null, entry.content, "embedded:config", null);
                self.config_path = try allocator.dupe(u8, "embedded:config");
                have_embedded_config = true;
            }
        }

        // 2. Otherwise load an explicit config file or use in-code config.
        if (!have_embedded_config) {
            if (options.config_path) |cfg_path| {
                const resolved = try path_util.resolveConfigPath(scratch, io, self.working_dir, cfg_path);
                self.config = try Config.fromFile(allocator, io, resolved, options.variant);
                self.config_path = try allocator.dupe(u8, resolved);
                if (self.working_dir == null) {
                    const base_dir = std.fs.path.dirname(resolved) orelse ".";
                    self.working_dir = try allocator.dupe(u8, base_dir);
                }
            } else if (options.config) |cfg| {
                self.config = cfg;
            } else {
                return error.MissingConfig;
            }
        }

        // External package file listed in config (`"package": "app.aerogel"`).
        if (self.package == null) {
            if (self.config.package) |pkg_path| {
                self.package = PackageReader.open(allocator, io, pkg_path) catch |err| {
                    log_mod.logger.err("Failed to open package {s}: {any}", .{ pkg_path, err });
                    return err;
                };
            }
        }

        if (options.auto_run_override) |aro| {
            const dup = try allocator.dupe(u8, aro);
            self.owned_auto_run = dup;
            self.config.autoRun = if (dup.len == 0) null else dup;
        }
        try self.config.validate();
        if (self.config.port == 0) {
            self.config.port = socket_mod.stablePort(self.config.appId orelse self.config.appName orelse "aerogel");
        }

        // 3. First-run installer flow / shortcut verification.
        if (self.config.performInstallOnFirstRun) {
            if (!installer_mod.isInstalled(allocator, io, process_init.environ_map, &self.config)) {
                const inst_opt = try self.buildInstallerConfig();
                if (inst_opt) |inst_cfg_val| {
                    log_mod.logger.info("First run detected, starting installation flow", .{});
                    var inst_cfg = inst_cfg_val;
                    const target = allocator.create(Config) catch |err| {
                        inst_cfg.deinit();
                        return err;
                    };
                    target.* = self.config;
                    self.install_target_config = target;
                    self.config = inst_cfg;
                    if (self.owned_auto_run) |aro| {
                        self.config.autoRun = if (aro.len == 0) null else aro;
                    }
                    log_mod.logger.info("Serving installer UI from: {s}", .{self.config.appDirectory orelse "default"});
                } else {
                    log_mod.logger.warn("performInstallOnFirstRun set, but no config file/package is available for an installer variant", .{});
                }
            } else if (self.config.verifyShortcutsOnRun) {
                installer_mod.installApp(
                    allocator,
                    io,
                    process_init.environ_map,
                    &self.config,
                    self.config_path orelse "embedded:config",
                    self.working_dir orelse ".",
                ) catch |err| {
                    log_mod.logger.warn("Shortcut verification failed: {any}", .{err});
                };
            }
        }

        // 4. Browser profile directory.
        const data_dir = try self.config.browserDataDir(allocator, process_init.environ_map);
        log_mod.logger.info("Browser data dir: {s}", .{data_dir});
        std.Io.Dir.cwd().createDirPath(io, data_dir) catch {};
        self.browser_data_dir = data_dir;

        // 5. Resolve and load the native libraries.
        const label = self.config.appId orelse "app";
        if (self.package) |*pkg| {
            const paths = pkg.extractNativeLibs(io, process_init.environ_map) catch |err| blk: {
                log_mod.logger.warn("Failed to extract native libs from package: {any}", .{err});
                break :blk @as([][]const u8, &.{});
            };
            defer allocator.free(paths);
            self.native_caps = try app_core.loadAllNativesFrom(allocator, io, label, self.working_dir orelse ".", paths);
        } else if (self.config.loadLibrary) |libs| {
            self.native_caps = try app_core.loadAllNativesFrom(allocator, io, label, self.working_dir orelse ".", libs);
        } else {
            log_mod.logger.warn("No native library specified, only launching browser.", .{});
        }

        // 6. Initialize the shared Daemon in single-app mode (no control socket).
        const preferred_port = if (self.config.fileServer) self.config.port else socket_mod.findFreePort(io);
        const daemon = try Daemon.init(process_init, .{
            .control_socket = false,
            .exit_on_last_window = true,
            .port = preferred_port,
            .profile_dir = data_dir,
            .browser_wrapper = self.browser_wrapper,
        });
        self.daemon = daemon;

        const actual_port = daemon.http_port;
        if (self.config.fileServer and actual_port != preferred_port) {
            log_mod.logger.warn("Port {d} was in use; switched HTTP server to port {d}", .{ preferred_port, actual_port });
        }

        const origin_port = if (self.config.fileServer) actual_port else self.config.port;
        self.origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{origin_port});
        const ws_url = try std.fmt.allocPrint(scratch, "ws://localhost:{d}{s}", .{ actual_port, bridge_mod.WsPath });

        var resolved_base_dir: []const u8 = self.config.appDirectory orelse "./www";
        if (!self.config.fileServer) {
            resolved_base_dir = ".";
        } else if (self.working_dir) |wd| {
            if (!std.fs.path.isAbsolute(resolved_base_dir)) {
                resolved_base_dir = try std.fs.path.join(scratch, &.{ wd, resolved_base_dir });
            }
        }
        var asset_src: server_mod.AssetSource = .{ .disk = resolved_base_dir };
        if (self.config.fileServer) {
            if (self.package) |*p| {
                asset_src = .{ .package = p };
            } else if (options.assets) |files| asset_src = .{ .embedded = files };
        }

        const services = try app_core.createServices(allocator, io, .{
            .label = label,
            .natives = self.native_caps.items,
            .origin = self.origin.?,
            .config = &self.config,
            .base_dir = self.working_dir orelse ".",
            .home = self.environ_map.get("HOME"),
            .listen = false,
            .port = actual_port,
            .assets = asset_src,
            .working_dir = self.working_dir,
            .ws_handoff = daemon.loop.wsHandoff(),
        });
        errdefer {
            services.server.deinit();
            services.bridge.deinit();
            if (services.builtin_fs) |b| b.deinit();
            services.files.deinit();
        }
        if (options.default_installer) {
            services.bridge.setInstallHandler(self, handleInstallHook);
            services.bridge.setUninstallHandler(self, handleUninstallHook);
        }

        const hosted = try daemon.attachSingleApp(.{
            .app_id = label,
            .origin = self.origin.?,
            .ws_url = ws_url,
            .working_dir = self.working_dir orelse ".",
            .config = self.config,
            .native_caps = self.native_caps,
            .services = services,
        });
        // Ownership transferred to `daemon`.
        self.config = .{};
        self.native_caps = native_mod.LibraryList.init(allocator);
        self.hosted_app = hosted;
        self.files = hosted.files;
        self.builtin_fs = hosted.builtin_fs;
        self.bridge = hosted.bridge;
        self.server = hosted.sub_server;

        if (options.capabilities.len > 0) {
            self.capabilities = try .start(allocator, io, options.capabilities, .{
                .environ_map = self.environ_map,
                .loop = &daemon.loop.tasks,
                .outbox = &hosted.bridge.outbox,
            });
            hosted.bridge.capabilities = self.capabilities;
        }

        if (options.watch_ui and hosted.sub_server.assets == .disk and process_init.environ_map.get("AEROGEL_DEV_URL") == null) {
            hosted.sub_server.no_cache = true;
            hosted.sub_server.compress_assets = false;
            const watcher = try allocator.create(UiWatcher);
            errdefer allocator.destroy(watcher);
            watcher.* = try UiWatcher.init(allocator, io, hosted.sub_server.assets.disk, &hosted.bridge.outbox, daemon.loop.tasks.now());
            errdefer watcher.deinit(allocator);
            try daemon.loop.tasks.add(.init(watcher));
            self.ui_watcher = watcher;
        }

        log_mod.logger.info("Starting app {s} on port {d} (daemon single-app mode)", .{
            label,
            actual_port,
        });
        return self;
    }

    fn currentConfig(self: *const App) *const Config {
        return if (self.hosted_app) |ha| &ha.config else &self.config;
    }

    fn buildInstallerConfig(self: *App) !?Config {
        if (self.config_path) |p| {
            if (!std.mem.eql(u8, p, "embedded:config")) {
                return try Config.fromFile(self.allocator, self.io, p, "installer");
            }
        }
        if (self.package) |*pkg| {
            if (pkg.find("config")) |entry| {
                return try Config.fromSlice(self.allocator, null, entry.content, "embedded:config", "installer");
            }
        }
        return null;
    }

    fn handleInstallHook(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.install() catch |err| {
            log_mod.logger.err("Install handler failed: {any}", .{err});
        };
    }

    fn handleUninstallHook(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.uninstall() catch |err| {
            log_mod.logger.err("Uninstall handler failed: {any}", .{err});
        };
    }

    pub fn install(self: *App) !void {
        const cfg: *const Config = self.install_target_config orelse self.currentConfig();
        try installer_mod.installApp(
            self.allocator,
            self.io,
            self.environ_map,
            cfg,
            self.config_path orelse "embedded:config",
            self.working_dir orelse ".",
        );
    }

    pub fn uninstall(self: *App) !void {
        const cfg: *const Config = self.install_target_config orelse self.currentConfig();
        try installer_mod.uninstallApp(self.allocator, self.io, self.environ_map, cfg);
    }

    pub fn setInstallHandler(self: *App, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        if (self.bridge) |br| br.setInstallHandler(ctx, callback);
    }

    pub fn setUninstallHandler(self: *App, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        if (self.bridge) |br| br.setUninstallHandler(ctx, callback);
    }

    fn startAutoRun(self: *App) void {
        const cmd = self.currentConfig().autoRun orelse return;
        if (cmd.len == 0) return;
        log_mod.logger.info("Auto-running startup command: {s}", .{cmd});
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const auto_argv = (wrapper_mod.parse(arena.allocator(), cmd, .args) catch |err| {
            log_mod.logger.err("Failed to parse autoRun command '{s}': {any}", .{ cmd, err });
            return;
        }) orelse return;
        if (auto_argv.len == 0) return;
        if (std.process.spawn(self.io, .{
            .argv = auto_argv,
            .cwd = if (self.working_dir) |wd| .{ .path = wd } else .inherit,
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        })) |child| {
            self.auto_run_child = child;
        } else |err| {
            log_mod.logger.err("Failed to auto-run command '{s}': {any}", .{ cmd, err });
        }
    }

    /// Launch the browser window (and `autoRun`, if configured). Non-blocking.
    pub fn start(self: *App) !void {
        if (self.started) return error.AlreadyStarted;
        self.startAutoRun();

        const daemon = self.daemon orelse return error.NoServer;
        const hosted = self.hosted_app orelse return error.NoServer;
        if (hosted.config.launchBrowser) {
            try daemon.launchAttachedApp(hosted);
        } else {
            log_mod.logger.info("Host ready (no browser launch requested)", .{});
        }
        self.started = true;
    }

    /// The app's own loop, for native code to schedule work on. It runs inside
    /// `run` or `wait`; its `worker()` is for work that takes a while. Null
    /// without a server.
    pub fn tasks(self: *App) ?*Tasks {
        const daemon = self.daemon orelse return null;
        return &daemon.loop.tasks;
    }

    /// Make `run` or `wait` return. From any thread.
    pub fn requestStop(self: *App) void {
        const daemon = self.daemon orelse return;
        daemon.loop.tasks.post(daemon, stopDaemon) catch {};
    }

    fn stopDaemon(daemon: *Daemon) void {
        daemon.stop_requested = true;
    }

    /// Run the daemon event loop until the window closes or stop is requested.
    pub fn wait(self: *App) void {
        const daemon = self.daemon orelse return;
        daemon.run() catch |err| {
            log_mod.logger.err("Aerogel loop error: {any}", .{err});
        };
    }

    /// Launch the window and run the daemon event loop until exit.
    pub fn run(self: *App) !void {
        try self.start();
        const daemon = self.daemon orelse return error.NoServer;
        try daemon.run();
    }

    pub const DesktopOptions = struct {
        widget: ?DesktopWindow.Widget = null,
        fixed_size: ?DesktopWindow.Size = null,
        allow_fallback: bool = false,
        /// The `?k=` that opens the page, for an app that also checks it itself.
        /// Random if left out; aerogel's file server always checks it.
        token: ?*const [32]u8 = null,
        proxy: ?[]const u8 = null,
        browser_args: ?[]const u8 = null,
        /// Run the channel hub (docs/daemon.md) if this starts the daemon.
        hub: bool = false,
    };

    /// Chromium needs a distinct URL for each surface. Keep the original URL
    /// and query intact, and let the app serve its usual index route.
    fn desktopIndex(ctx: ?*anyopaque, req: *server_mod.Request, _: *server_mod.Response, next: *const server_mod.Next) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, req.path, self.desktop_window.?.path) and
            (std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "HEAD")))
            req.path = "/";
        try next.run();
    }

    /// Call after adding middleware and before start() when managing the loop yourself.
    pub fn prepareDesktopWindow(self: *App, process_init: std.process.Init, opts: DesktopOptions) !client.WindowOptions {
        if (self.started or self.desktop_window != null) return error.AlreadyStarted;
        const server = self.server orelse return error.NoServer;
        const hosted = self.hosted_app orelse return error.NoServer;
        const id = hosted.config.appId orelse "app";
        // A reverse-domain ID or display name may contain URL punctuation.
        var name: [60]u8 = undefined;
        const len = @min(name.len, id.len);
        for (id[0..len], 0..) |c, i| name[i] = if (std.ascii.isAlphanumeric(c) or c == '_') c else '-';
        const window = try DesktopWindow.init(process_init, .{
            .name = if (len == 0) "app" else name[0..len],
            .widget = opts.widget,
            .fixed_size = opts.fixed_size,
            .allow_fallback = opts.allow_fallback,
            .proxy = opts.proxy,
        });
        const token = if (opts.token) |t| t.* else platform.random.hex16();
        server.page_token = token;
        var options = try window.options(server.port, &token);
        if (process_init.environ_map.get("AEROGEL_DEV_URL")) |dev_url| {
            const dev = std.mem.trimEnd(u8, dev_url, "/");
            const bridge_secret: []const u8 = if (self.bridge) |b| &b.secret else "";
            try notifyDevServer(self.allocator, self.io, dev, self.origin.?, bridge_secret);
            options.url = try std.fmt.allocPrint(process_init.arena.allocator(), "{s}{s}{s}{s}", .{
                dev,
                window.path,
                if (opts.token != null) @as([]const u8, "?k=") else "",
                if (opts.token) |t| t else "",
            });
        }
        if (opts.browser_args) |args| options.browser_args = args;
        options.hub = opts.hub;
        try server.useFirst(self, desktopIndex);
        self.desktop_window = window;
        if (window.popoutHeight() != null) {
            if (self.bridge) |bridge| bridge.popout_window = &self.desktop_window.?;
        }
        hosted.config.launchBrowser = false;
        return options;
    }

    /// Serve the index page in one shared-daemon window until it closes.
    pub fn runDesktopWindow(self: *App, process_init: std.process.Init, opts: DesktopOptions) !client.WindowExitReason {
        const options = try self.prepareDesktopWindow(process_init, opts);
        return self.runInDaemonWindow(process_init, options);
    }

    pub fn setPopout(self: *App, surface: DesktopWindow.Surface) !void {
        const window = self.desktop_window orelse return error.PopoutsDisabled;
        try window.setPopout(surface);
    }

    /// Show the app in a window of the shared daemon and serve it until the
    /// window closes or stop is requested. `options.stop_flag` is replaced.
    pub fn runInDaemonWindow(self: *App, process_init: std.process.Init, options: client.WindowOptions) !client.WindowExitReason {
        if (self.builtin_fs) |builtin_fs| {
            var paths = try socket_util.resolveRuntimePaths(self.allocator, process_init.environ_map, options.socket_path);
            defer paths.deinit(self.allocator);
            if (builtin_fs.daemon_socket == null) builtin_fs.daemon_socket = try builtin_fs.allocator.dupe(u8, paths.socket);
        }
        try self.start();
        var stop: std.atomic.Value(bool) = .init(false);
        // `openWindow` waits for the window to close; the loop serves it meanwhile.
        const Window = struct {
            app: *App,
            process_init: std.process.Init,
            options: client.WindowOptions,
            result: anyerror!client.WindowExitReason = .stopped,

            fn open(window: *@This()) void {
                window.result = client.openWindow(window.process_init, window.options);
                window.app.requestStop();
            }
        };
        var window: Window = .{ .app = self, .process_init = process_init, .options = options };
        window.options.stop_flag = &stop;
        const thread = try std.Thread.spawn(.{}, Window.open, .{&window});
        self.wait();
        stop.store(true, .release);
        thread.join();
        return window.result;
    }

    pub fn deinit(self: *App) void {
        // First: they use the loop and the bridge.
        if (self.capabilities) |capabilities| {
            if (self.bridge) |bridge| bridge.capabilities = null;
            capabilities.stop();
            self.capabilities = null;
        }
        if (self.daemon) |d| {
            d.deinit();
            self.daemon = null;
        }
        if (self.ui_watcher) |w| {
            w.deinit(self.allocator);
            self.allocator.destroy(w);
            self.ui_watcher = null;
        }
        self.hosted_app = null;
        self.files = null;
        self.builtin_fs = null;
        self.bridge = null;
        self.server = null;

        if (self.auto_run_child) |*ch| {
            log_mod.logger.info("Terminating auto-run child process...", .{});
            ch.kill(self.io);
        }
        self.auto_run_child = null;

        native_mod.deinitAll(&self.native_caps);
        if (self.package) |*pkg| pkg.deinit();
        self.package = null;
        if (self.install_target_config) |cfg| {
            cfg.deinit();
            self.allocator.destroy(cfg);
        }
        self.install_target_config = null;
        self.config.deinit();
        self.config = .{};
        if (self.owned_auto_run) |s| {
            self.allocator.free(s);
            self.owned_auto_run = null;
        }
        if (self.origin) |o| {
            self.allocator.free(o);
            self.origin = null;
        }
        if (self.browser_data_dir) |d| {
            self.allocator.free(d);
            self.browser_data_dir = null;
        }
        if (self.working_dir) |w| {
            self.allocator.free(w);
            self.working_dir = null;
        }
        if (self.config_path) |p| {
            self.allocator.free(p);
            self.config_path = null;
        }
        if (self.browser_wrapper) |bw| {
            self.allocator.free(bw);
            self.browser_wrapper = null;
        }
        self.allocator.destroy(self);
    }
};

fn notifyDevServer(allocator: std.mem.Allocator, io: std.Io, dev_url: []const u8, origin: []const u8, token: []const u8) !void {
    const uri_str = try std.fmt.allocPrint(allocator, "{s}/__aerogel_ready", .{dev_url});
    defer allocator.free(uri_str);
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .origin = origin, .token = token }, .{});
    defer allocator.free(body);

    var http_client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer http_client.deinit();
    var request = try http_client.request(.POST, try std.Uri.parse(uri_str), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
        },
    });
    defer request.deinit();
    try request.sendBodyComplete(body);
    const response = try request.receiveHead(&.{});
    if (response.head.status != .ok) return error.DevServerRejected;
}
