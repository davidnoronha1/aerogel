const std = @import("std");
const config_mod = @import("config.zig");
const log_mod = @import("util/log.zig");
const platform = @import("platform/platform.zig");
const native_mod = @import("native.zig");
const NativeCapability = native_mod.NativeCapability;
const bridge_mod = @import("bridge/bridge.zig");
const bridge_mount = @import("bridge/http_mount.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("server/http_server.zig");
const HTTPServer = server_mod.HTTPServer;
const launch_mod = @import("browser/launch.zig");
const wrapper_mod = @import("browser/wrapper.zig");
const package_mod = @import("package.zig");
const PackageReader = package_mod.PackageReader;
const installer_mod = @import("installer.zig");
const socket_mod = @import("net/socket.zig");
const time_mod = @import("util/time.zig");
const path_util = @import("util/path.zig");
const sandbox_mod = @import("security/sandbox.zig");
const files_mod = @import("files/grants.zig");
const builtin_fs_mod = @import("files/builtin_fs.zig");
pub const FileGrants = files_mod.FileGrants;

pub const Config = config_mod.Config;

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
    browser_prefix: ?[]const u8 = null,
    /// Optional browser wrapper command overriding `AEROGEL_BROWSER_WRAPPER`
    /// (empty string disables an env-configured wrapper).
    browser_wrapper: ?[]const u8 = null,
    auto_run_override: ?[]const u8 = null,
    /// Detect a self-extracting package appended to this executable.
    allow_embedded_package: bool = true,
    /// Wire the built-in shortcut installer/uninstaller handlers to the bridge.
    default_installer: bool = true,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    config: Config,
    origin: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    browser_prefix: ?[]const u8 = null,
    browser_wrapper: ?[]const u8 = null,
    owned_auto_run: ?[]const u8 = null,
    browser_data_dir: ?[]const u8 = null,

    package: ?PackageReader = null,
    native_cap: ?NativeCapability = null,
    files: ?*FileGrants = null,
    builtin_fs: ?*builtin_fs_mod.BuiltinFs = null,
    bridge: ?*BridgeServer = null,
    server: ?*HTTPServer = null,
    server_future: ?std.Io.Future(void) = null,
    auto_run_child: ?std.process.Child = null,
    install_target_config: ?*Config = null,

    browser_pid: platform.process.Pid = platform.process.no_pid,
    started: bool = false,
    sandbox_applied: bool = false,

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
        };
        errdefer self.deinit();

        if (options.working_dir) |wd| {
            self.working_dir = try allocator.dupe(u8, wd);
        }
        if (options.browser_prefix) |bp| {
            self.browser_prefix = try allocator.dupe(u8, bp);
        }
        if (options.browser_wrapper) |bw| {
            self.browser_wrapper = try allocator.dupe(u8, bw);
        }

        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        // 1. Check for a self-extracting package appended to this executable.
        if (options.allow_embedded_package) {
            if (PackageReader.openSelf(allocator, io) catch null) |pkg| {
                self.package = pkg;
            }
        }

        var have_embedded_config = false;
        if (self.package) |*pkg| {
            if (pkg.getEmbeddedConfigJson() catch null) |json| {
                defer allocator.free(json);
                self.config = try Config.fromSlice(allocator, null, json, "embedded:config", null);
                self.config_path = try allocator.dupe(u8, "embedded:config");
                self.config.filePath = self.config_path;
                have_embedded_config = true;
            }
        }

        // 2. Otherwise load an explicit config file or use in-code config.
        if (!have_embedded_config) {
            if (options.config_path) |cfg_path| {
                const resolved = try path_util.resolveConfigPath(scratch, io, self.working_dir, cfg_path);
                self.config = try Config.fromFile(allocator, io, resolved, options.variant);
                self.config_path = try allocator.dupe(u8, resolved);
                // Keep filePath backed by owned memory (resolved may live in
                // the init scratch arena or caller-owned option slice).
                self.config.filePath = self.config_path;
                // Match the CLI host: default the working directory to the
                // config file's directory when the caller did not provide one.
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

        // 5. Resolve and load the native library.
        var native_lib_path: ?[]const u8 = null;
        if (self.package) |*pkg| {
            if (pkg.extractNativeLibToTempFile(io, process_init.environ_map)) |path| {
                native_lib_path = path;
            } else |err| {
                log_mod.logger.warn("Failed to extract native lib from package: {any}", .{err});
            }
        } else if (self.config.loadLibrary) |libs| {
            if (libs.len > 0) native_lib_path = libs[0];
        }

        if (native_lib_path) |nlp| {
            if (self.working_dir) |wd| {
                if (!std.fs.path.isAbsolute(nlp)) {
                    native_lib_path = try std.fs.path.join(scratch, &.{ wd, nlp });
                }
            }
        }

        if (native_lib_path) |nlp| {
            log_mod.logger.info("Loading native library: {s}", .{nlp});
            if (NativeCapability.load(allocator, io, nlp)) |cap| {
                self.native_cap = cap;
            } else |err| {
                if (err == error.LibcDependencyInNolibcHost) {
                    log_mod.logger.warn("Skipped loading '{s}' on libc-free host. Run with the standard 'aerogel' binary (with libc) to use native C/glibc libraries.", .{nlp});
                } else {
                    log_mod.logger.err("Failed to load native library {s}: {any}", .{ nlp, err });
                }
            }
        } else {
            log_mod.logger.warn("No native library specified, only launching browser.", .{});
        }

        // 6. File grants registry & bridge server.
        self.files = try FileGrants.init(allocator, io);
        const initial_port = self.config.port;
        self.origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{initial_port});
        self.bridge = try BridgeServer.init(
            allocator,
            io,
            if (self.native_cap) |*nc| nc else null,
            self.origin.?,
            self.config.permissions,
        );
        self.bridge.?.files = self.files;
        if (self.config.builtinFs) |bc| {
            self.builtin_fs = builtin_fs_mod.BuiltinFs.init(allocator, self.working_dir orelse ".", bc, self.files.?, self.environ_map.get("HOME")) catch |err| blk: {
                log_mod.logger.err("builtinFs disabled: {any}", .{err});
                break :blk null;
            };
            if (self.builtin_fs) |b| {
                self.bridge.?.attachBuiltinFs(b) catch |err| {
                    log_mod.logger.err("builtinFs disabled: {any}", .{err});
                    b.deinit();
                    self.builtin_fs = null;
                };
            }
        }
        self.bridge.?.installHostApi();
        if (options.default_installer) {
            self.bridge.?.setInstallHandler(self, handleInstallHook);
            self.bridge.?.setUninstallHandler(self, handleUninstallHook);
        }

        // 7. HTTP server (bridge mount + static file server middleware).
        var preferred_port = self.config.port;
        if (!self.config.fileServer) {
            preferred_port = socket_mod.findFreePort(io);
        }

        var resolved_base_dir: []const u8 = self.config.appDirectory orelse "./www";
        if (!self.config.fileServer) {
            resolved_base_dir = ".";
        } else if (self.working_dir) |wd| {
            if (!std.fs.path.isAbsolute(resolved_base_dir)) {
                resolved_base_dir = try std.fs.path.join(scratch, &.{ wd, resolved_base_dir });
            }
        }
        const asset_src: server_mod.AssetSource = blk: {
            if (!self.config.fileServer) break :blk .{ .disk = resolved_base_dir };
            if (self.package) |*p| break :blk .{ .package = p };
            break :blk .{ .disk = resolved_base_dir };
        };

        self.server = try HTTPServer.init(
            allocator,
            io,
            preferred_port,
            self.origin.?,
            asset_src,
            self.working_dir,
            self.config.allowedPaths,
        );
        // All middleware is registered here, in config setup, so `start()` and
        // `run()` never add any. Order matters: the bridge goes first so its
        // WS/blob/shim routes win, then the static file server is the fallback.
        if (self.bridge) |br| try bridge_mount.mount(allocator, self.server.?, br);
        try self.server.?.addDefaultMiddleware();
        const actual_port = self.server.?.port;
        if (self.config.fileServer and actual_port != preferred_port) {
            log_mod.logger.warn("Port {d} was in use; switched HTTP server to port {d}", .{ preferred_port, actual_port });
            const new_origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{actual_port});
            allocator.free(self.origin.?);
            self.origin = new_origin;
            if (self.bridge) |b| {
                try b.setOrigin(self.origin.?);
            }
            try self.server.?.setOrigin(self.origin.?);
        }

        log_mod.logger.info("Starting HTTP server for app {s} on port {d}", .{
            self.config.appId orelse "app",
            actual_port,
        });

        return self;
    }

    fn buildInstallerConfig(self: *App) !?Config {
        // File-based configs (including external packages) load their
        // `installer` variant from the config/variant file, matching the CLI.
        if (self.config_path) |p| {
            if (!std.mem.eql(u8, p, "embedded:config")) {
                return try Config.fromFile(self.allocator, self.io, p, "installer");
            }
        }
        if (self.package) |*pkg| {
            if (pkg.getEmbeddedConfigJson() catch null) |json| {
                defer self.allocator.free(json);
                return try Config.fromSlice(self.allocator, null, json, "embedded:config", "installer");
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
        const cfg: *const Config = self.install_target_config orelse &self.config;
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
        const cfg: *const Config = self.install_target_config orelse &self.config;
        try installer_mod.uninstallApp(self.allocator, self.io, self.environ_map, cfg);
    }

    pub fn setInstallHandler(self: *App, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        if (self.bridge) |br| br.setInstallHandler(ctx, callback);
    }

    pub fn setUninstallHandler(self: *App, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        if (self.bridge) |br| br.setUninstallHandler(ctx, callback);
    }

    fn runServerThread(server: *HTTPServer) void {
        server.run() catch |err| {
            log_mod.logger.err("HTTPServer error: {any}", .{err});
        };
    }

    fn startAutoRun(self: *App) void {
        const cmd = self.config.autoRun orelse return;
        if (cmd.len == 0) return;
        log_mod.logger.info("Auto-running startup command: {s}", .{cmd});
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const auto_argv = parseCommandArgs(arena.allocator(), cmd) catch |err| {
            log_mod.logger.err("Failed to parse autoRun command '{s}': {any}", .{ cmd, err });
            return;
        };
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

    /// Start the file server and launch the browser window. Non-blocking.
    pub fn start(self: *App) !void {
        if (self.started) return error.AlreadyStarted;
        self.startAutoRun();

        const srv = self.server orelse return error.NoServer;
        self.server_future = try self.io.concurrent(runServerThread, .{srv});
        errdefer {
            srv.stop();
            if (self.server_future) |*f| {
                _ = f.await(self.io);
                self.server_future = null;
            }
        }

        if (self.config.launchBrowser) {
            const wrapper_argv = try wrapper_mod.parseAndResolve(self.allocator, self.io, self.environ_map, self.browser_wrapper);
            defer if (wrapper_argv) |w| wrapper_mod.freeArgv(self.allocator, w);

            const engine_pref: platform.BrowserEngine = blk: {
                if (std.mem.eql(u8, self.config.browser, "firefox")) break :blk .firefox;
                if (std.mem.eql(u8, self.config.browser, "chrome")) break :blk .chrome;
                break :blk .auto;
            };

            var bridge_url_buf: [128]u8 = undefined;
            const bridge_url = try std.fmt.bufPrint(&bridge_url_buf, "ws://localhost:{d}{s}", .{ srv.port, bridge_mod.WsPath });
            var bridge_origin_buf: [128]u8 = undefined;
            const bridge_origin = try std.fmt.bufPrint(&bridge_origin_buf, "http://localhost:{d}", .{srv.port});
            var launch_url_buf: [128]u8 = undefined;
            const launch_url = try std.fmt.bufPrint(&launch_url_buf, "{s}/", .{self.origin.?});
            const bridge_token_str: []const u8 = if (self.bridge) |b| &b.secret else "";

            try launch_mod.launchWithDebugging(
                self.allocator,
                self.io,
                self.environ_map,
                .{
                    .url = launch_url,
                    .user_data_dir = self.browser_data_dir orelse "/tmp/aerogel-browser",
                    .engine_pref = engine_pref,
                    .browser_prefix = self.browser_prefix,
                    .browser_wrapper = if (wrapper_argv) |w| w else null,
                    .bridge_url = bridge_url,
                    .bridge_origin = bridge_origin,
                    .bridge_token = bridge_token_str,
                    .launch_args_json = if (self.bridge) |b| b.launch_args_json else null,
                    .pwa = self.config.pwa,
                },
                &self.browser_pid,
            );
            if (self.browser_pid != platform.process.no_pid) {
                if (self.bridge) |b| b.watchBrowser(self.browser_pid) catch |err| {
                    platform.process.terminate(self.browser_pid);
                    return err;
                };
            }
        } else {
            log_mod.logger.info("Host ready (no browser launch requested)", .{});
        }

        self.started = true;
    }

    /// Block and dispatch native calls from the browser bridge until exit.
    pub fn wait(self: *App) void {
        if (!self.sandbox_applied) {
            self.sandbox_applied = true;
            if (self.config.permissions.sandbox.enabled) {
                const extra = if (self.builtin_fs) |b| b.sandboxPaths(self.allocator) catch null else null;
                defer if (extra) |e| {
                    self.allocator.free(e.read);
                    self.allocator.free(e.write);
                };
                sandbox_mod.applySandbox(
                    self.allocator,
                    self.io,
                    self.config.permissions.sandbox,
                    self.config.allowedPaths,
                    self.working_dir,
                    if (extra) |e| e.read else @as([]const []const u8, &.{}),
                    if (extra) |e| e.write else @as([]const []const u8, &.{}),
                ) catch |err| {
                    log_mod.logger.warn("Failed to apply sandbox: {any}", .{err});
                };
            }
        }

        if (self.bridge) |br| {
            while (br.waitForNativeCall()) |req| {
                br.executeNativeCall(req);
            }
        } else {
            while (true) time_mod.sleepMs(1000);
        }
    }

    /// Start the server/window and block until the browser exits.
    pub fn run(self: *App) !void {
        try self.start();
        self.wait();
    }

    pub fn deinit(self: *App) void {
        if (self.server) |srv| {
            srv.stop();
            if (self.server_future) |*f| {
                _ = f.await(self.io);
                self.server_future = null;
            }
            srv.deinit();
            self.server = null;
        }
        if (self.auto_run_child) |*ch| {
            log_mod.logger.info("Terminating auto-run child process...", .{});
            ch.kill(self.io);
        }
        self.auto_run_child = null;
        if (self.bridge) |br| {
            br.deinit();
            self.bridge = null;
        }
        if (self.builtin_fs) |b| {
            b.deinit();
            self.builtin_fs = null;
        }
        if (self.files) |fg| {
            fg.deinit();
            self.files = null;
        }
        if (self.native_cap) |*nat| nat.deinit();
        self.native_cap = null;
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
        if (self.browser_prefix) |bp| {
            self.allocator.free(bp);
            self.browser_prefix = null;
        }
        if (self.browser_wrapper) |bw| {
            self.allocator.free(bw);
            self.browser_wrapper = null;
        }
        self.allocator.destroy(self);
    }
};

fn parseCommandArgs(arena: std.mem.Allocator, cmd: []const u8) ![][]const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var token: std.ArrayList(u8) = .empty;

    var i: usize = 0;
    while (i < cmd.len) {
        while (i < cmd.len and std.ascii.isWhitespace(cmd[i])) : (i += 1) {}
        if (i >= cmd.len) break;

        token.clearRetainingCapacity();

        while (i < cmd.len) {
            const c = cmd[i];
            if (std.ascii.isWhitespace(c)) {
                break;
            } else if (c == '"' or c == '\'') {
                const quote = c;
                i += 1;
                while (i < cmd.len and cmd[i] != quote) : (i += 1) {
                    if (cmd[i] == '\\' and i + 1 < cmd.len) i += 1;
                    try token.append(arena, cmd[i]);
                }
                if (i < cmd.len and cmd[i] == quote) {
                    i += 1;
                }
            } else if (c == '\\' and i + 1 < cmd.len) {
                i += 1;
                try token.append(arena, cmd[i]);
                i += 1;
            } else {
                try token.append(arena, c);
                i += 1;
            }
        }

        if (token.items.len > 0) {
            try args.append(arena, try arena.dupe(u8, token.items));
        }
    }

    return args.items;
}
