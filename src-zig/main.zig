const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const log_mod = @import("util/log.zig");
const platform = @import("util/platform.zig");
const native_mod = @import("native.zig");
const NativeCapability = native_mod.NativeCapability;
const bridge_mod = @import("bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("server/file_server.zig");
const FileServer = server_mod.FileServer;
const launch_mod = @import("browser/launch.zig");
const package_mod = @import("package.zig");
const PackageReader = package_mod.PackageReader;
const installer_mod = @import("installer.zig");
const socket_mod = @import("net/socket.zig");
const time_mod = @import("util/time.zig");

pub const AEROGEL_VERSION = "0.0.1";

pub fn printBanner() void {
    const esc = "\x1b";
    std.debug.print(
        \\{s}[38;5;51m    ___    ______ ____   ____   ______ ______ __   {s}[0m
        \\{s}[38;5;45m   /   |  / ____// __ \ / __ \ / ____// ____// /   {s}[0m
        \\{s}[38;5;39m  / /| | / __/  / /_/ // / / // / __ / __/  / /    {s}[0m
        \\{s}[38;5;33m / ___ |/ /___ / _, _// /_/ // /_/ // /___ / /___  {s}[0m
        \\{s}[38;5;27m/_/  |_/_____//_/ |_| \____/ \____//_____//_____/  {s}[0m
        \\
        \\  {s}[1mAerogel{s}[0m v{s} {s}[90m•{s}[0m Built with {s}[38;5;214mZig {s}{s}[0m
        \\
    , .{
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc, AEROGEL_VERSION, esc, esc, esc, builtin.zig_version_string, esc,
    });
}

pub fn main(init: std.process.Init) !void {
    printBanner();
    time_mod.setIo(init.io);
    const allocator = init.gpa;

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    var args_list = std.array_list.Managed([]const u8).init(allocator);
    defer args_list.deinit();
    while (args_iter.next()) |a| try args_list.append(a);
    const args = args_list.items;

    // Check for self-extracting package before parsing CLI flags
    if (try tryOpenSelfPackage(allocator, init.io)) |pkg| {
        var p = pkg;
        defer p.deinit();
        log_mod.logger.info("Running as self-extracting package", .{});
        const cfg_json = try p.getEmbeddedConfigJson() orelse {
            log_mod.logger.err("Package has no embedded config", .{});
            return error.MissingConfig;
        };
        defer allocator.free(cfg_json);
        var cfg = try config_mod.Config.fromSlice(allocator, null, cfg_json, "embedded:config", null);
        defer cfg.deinit();

        if (cfg.performInstallOnFirstRun) {
            const is_first_run = !installer_mod.isInstalled(allocator, init.io, init.environ_map, &cfg);
            if (is_first_run) {
                log_mod.logger.info("First run detected, starting installation flow", .{});
                var installer_cfg = try config_mod.Config.fromSlice(allocator, null, cfg_json, "embedded:config", "installer");
                defer installer_cfg.deinit();
                log_mod.logger.info("Serving installer UI from: {s}", .{installer_cfg.appDirectory orelse "default"});
                try runMicroapp(allocator, init, &installer_cfg, &p, null, null, null, &cfg);
                return;
            } else if (cfg.verifyShortcutsOnRun) {
                try installer_mod.installApp(allocator, init.io, init.environ_map, &cfg, "", ".");
            }
        }

        try runMicroapp(allocator, init, &cfg, &p, null, null, null, null);
        return;
    }

    const app_args = if (args.len > 1) args[1..] else &[_][]const u8{};

    if (app_args.len == 0) {
        printUsage();
        return;
    }

    var config_path: ?[]const u8 = null;
    var variant: ?[]const u8 = null;
    var working_dir: ?[]const u8 = null;
    var browser_prefix: ?[]const u8 = null;
    var build_package: ?[]const u8 = null;
    var aerogel_binary: ?[]const u8 = null;
    var auto_run_override: ?[]const u8 = null;
    var ignore_files = std.array_list.Managed([]const u8).init(allocator);
    defer ignore_files.deinit();

    var i: usize = 0;
    while (i < app_args.len) : (i += 1) {
        const a = app_args[i];
        if (std.mem.eql(u8, a, "--config") and i + 1 < app_args.len) {
            config_path = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            config_path = a["--config=".len..];
        } else if ((std.mem.eql(u8, a, "--variant") or std.mem.eql(u8, a, "-v")) and i + 1 < app_args.len) {
            variant = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--variant=")) {
            variant = a["--variant=".len..];
        } else if ((std.mem.eql(u8, a, "--workingDir") or std.mem.eql(u8, a, "--workingDirectory")) and i + 1 < app_args.len) {
            working_dir = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--workingDir=")) {
            working_dir = a["--workingDir=".len..];
        } else if (std.mem.startsWith(u8, a, "--workingDirectory=")) {
            working_dir = a["--workingDirectory=".len..];
        } else if (std.mem.eql(u8, a, "--browserPrefix") and i + 1 < app_args.len) {
            browser_prefix = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--browserPrefix=")) {
            browser_prefix = a["--browserPrefix=".len..];
        } else if (std.mem.eql(u8, a, "--buildPackage") and i + 1 < app_args.len) {
            build_package = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--buildPackage=")) {
            build_package = a["--buildPackage=".len..];
        } else if (std.mem.eql(u8, a, "--aerogelBinary") and i + 1 < app_args.len) {
            aerogel_binary = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--aerogelBinary=")) {
            aerogel_binary = a["--aerogelBinary=".len..];
        } else if ((std.mem.eql(u8, a, "--ignoreFile") or std.mem.eql(u8, a, "--ignore")) and i + 1 < app_args.len) {
            try ignore_files.append(app_args[i + 1]);
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--ignoreFile=")) {
            try ignore_files.append(a["--ignoreFile=".len..]);
        } else if (std.mem.startsWith(u8, a, "--ignore=")) {
            try ignore_files.append(a["--ignore=".len..]);
        } else if (std.mem.eql(u8, a, "--autoRun") and i + 1 < app_args.len) {
            auto_run_override = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--autoRun=")) {
            auto_run_override = a["--autoRun=".len..];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            return;
        } else {
            log_mod.logger.warn("Unknown arg: {s}", .{a});
        }
    }

    if (config_path == null) {
        const candidates = [_][]const u8{
            "aerogel.cfg.json",
            "config.json",
        };
        for (candidates) |cand| {
            var check_buf: [std.fs.max_path_bytes]u8 = undefined;
            const target_path = if (working_dir) |wd|
                std.fmt.bufPrint(&check_buf, "{s}/{s}", .{ wd, cand }) catch cand
            else
                cand;
            if (std.Io.Dir.cwd().access(init.io, target_path, .{})) |_| {
                config_path = cand;
                break;
            } else |_| {}
        }
    }

    if (config_path == null) {
        log_mod.logger.err("Missing --config <path> (could not find aerogel.cfg.json)", .{});
        printUsage();
        return error.MissingConfig;
    }

    var resolved_config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var resolved_config_path: []const u8 = config_path.?;
    if (working_dir) |wd| {
        if (!std.fs.path.isAbsolute(config_path.?)) {
            // Only prepend wd if config_path does not exist directly in cwd
            const exists_direct = if (std.Io.Dir.cwd().access(init.io, config_path.?, .{})) |_| true else |_| false;
            if (!exists_direct) {
                resolved_config_path = std.fmt.bufPrint(&resolved_config_path_buf, "{s}/{s}", .{ wd, config_path.? }) catch config_path.?;
            }
        }
    }

    var cfg = try config_mod.Config.fromFile(allocator, init.io, resolved_config_path, variant);
    defer cfg.deinit();
    if (auto_run_override) |aro| cfg.autoRun = if (aro.len == 0) null else aro;
    try cfg.validate();

    if (build_package) |out| {
        if (cfg.autoRun) |ar| {
            if (ar.len > 0) {
                log_mod.logger.err("autoRun cannot be used when packaging: '{s}'", .{ar});
                return error.AutoRunForbiddenInPackageVariant;
            }
        }
        const bin = aerogel_binary orelse {
            log_mod.logger.err("--buildPackage requires --aerogelBinary", .{});
            return error.MissingArg;
        };
        const app_dir = cfg.appDirectory orelse {
            log_mod.logger.err("Config missing appDirectory for packaging", .{});
            return error.MissingConfig;
        };
        const cfg_text = try std.Io.Dir.cwd().readFileAlloc(init.io, resolved_config_path, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(cfg_text);
        const packager_mod = @import("packager.zig");
        const lib = if (cfg.loadLibrary) |ll| if (ll.len > 0) ll[0] else null else null;
        if (lib == null) {
            log_mod.logger.err("Config missing loadLibrary for packaging", .{});
            return error.MissingConfig;
        }

        const resolved_lib = if (working_dir) |wd|
            (if (!std.fs.path.isAbsolute(lib.?)) try std.fs.path.join(allocator, &[_][]const u8{ wd, lib.? }) else try allocator.dupe(u8, lib.?))
        else
            try allocator.dupe(u8, lib.?);
        defer allocator.free(resolved_lib);

        const resolved_app_dir = if (working_dir) |wd|
            (if (!std.fs.path.isAbsolute(app_dir)) try std.fs.path.join(allocator, &[_][]const u8{ wd, app_dir }) else try allocator.dupe(u8, app_dir))
        else
            try allocator.dupe(u8, app_dir);
        defer allocator.free(resolved_app_dir);

        try packager_mod.createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, false);
        log_mod.logger.info("Package written to {s}", .{out});
        return;
    }

    // Check external package if configured
    var ext_package_opt: ?PackageReader = null;
    if (cfg.package) |pkg_path| {
        ext_package_opt = PackageReader.open(allocator, init.io, pkg_path) catch |err| {
            log_mod.logger.err("Failed to open package {s}: {any}", .{ pkg_path, err });
            return err;
        };
    }
    defer if (ext_package_opt) |*p| p.deinit();

    const active_pkg: ?*PackageReader = if (ext_package_opt) |*p| p else null;

    const effective_working_dir = working_dir orelse (std.fs.path.dirname(resolved_config_path) orelse ".");

    if (cfg.performInstallOnFirstRun) {
        const is_first_run = !installer_mod.isInstalled(allocator, init.io, init.environ_map, &cfg);
        if (is_first_run) {
            log_mod.logger.info("First run detected, starting installation flow", .{});
            var installer_cfg = try config_mod.Config.fromFile(allocator, init.io, resolved_config_path, "installer");
            defer installer_cfg.deinit();
            if (auto_run_override) |aro| installer_cfg.autoRun = aro;
            log_mod.logger.info("Serving installer UI from: {s}", .{installer_cfg.appDirectory orelse "default"});
            try runMicroapp(allocator, init, &installer_cfg, active_pkg, browser_prefix, effective_working_dir, resolved_config_path, &cfg);
            return;
        } else if (cfg.verifyShortcutsOnRun) {
            try installer_mod.installApp(allocator, init.io, init.environ_map, &cfg, resolved_config_path, effective_working_dir);
        }
    }

    try runMicroapp(allocator, init, &cfg, active_pkg, browser_prefix, effective_working_dir, resolved_config_path, null);
}

fn printUsage() void {
    std.debug.print(
        \\aerogel (zig) — microapp host
        \\
        \\Usage:
        \\  aerogel --config <path> [--variant <name>] [--workingDir <dir>] [--browserPrefix <str>] [--autoRun <cmd>] [--buildPackage <out> --aerogelBinary <path>]
        \\
        \\Options:
        \\  --config, -c <path>    config file (json)
        \\  --variant, -v <name>   config variant to use (e.g. package, firefox, macos, windows)
        \\  --workingDir <dir>     working directory
        \\  --browserPrefix <str>  custom browser launch prefix
        \\  --autoRun <cmd>        command to run in background on startup (uses user's $PATH)
        \\  --buildPackage <out>   build self-extracting package (needs --aerogelBinary)
        \\  --aerogelBinary <path> host binary to prepend for --buildPackage
        \\  --help                 this help
        \\
    , .{});
}

fn parseCommandArgs(allocator: std.mem.Allocator, cmd: []const u8) ![][]const u8 {
    var args = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (args.items) |a| allocator.free(a);
        args.deinit();
    }

    var i: usize = 0;
    while (i < cmd.len) {
        // Skip leading whitespace
        while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t' or cmd[i] == '\r' or cmd[i] == '\n')) : (i += 1) {}
        if (i >= cmd.len) break;

        var token = std.array_list.Managed(u8).init(allocator);
        defer token.deinit();

        while (i < cmd.len) {
            const c = cmd[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                break;
            } else if (c == '"' or c == '\'') {
                const quote = c;
                i += 1;
                while (i < cmd.len and cmd[i] != quote) : (i += 1) {
                    if (cmd[i] == '\\' and i + 1 < cmd.len) {
                        i += 1;
                        try token.append(cmd[i]);
                    } else {
                        try token.append(cmd[i]);
                    }
                }
                if (i < cmd.len and cmd[i] == quote) {
                    i += 1;
                }
            } else if (c == '\\' and i + 1 < cmd.len) {
                i += 1;
                try token.append(cmd[i]);
                i += 1;
            } else {
                try token.append(c);
                i += 1;
            }
        }

        if (token.items.len > 0) {
            try args.append(try allocator.dupe(u8, token.items));
        }
    }

    return try args.toOwnedSlice();
}

fn tryOpenSelfPackage(allocator: std.mem.Allocator, io: std.Io) !?PackageReader {
    const res = PackageReader.openSelf(allocator, io) catch return null;
    if (res) |r| return r;
    return null;
}

fn runMicroapp(
    allocator: std.mem.Allocator,
    init: std.process.Init,
    cfg: *config_mod.Config,
    pkg: ?*PackageReader,
    browser_prefix: ?[]const u8,
    working_dir: ?[]const u8,
    config_file_path: ?[]const u8,
    target_install_cfg: ?*const config_mod.Config,
) !void {
    const data_dir = try cfg.browserDataDir(allocator, init.environ_map);
    defer allocator.free(data_dir);
    log_mod.logger.info("Browser data dir: {s}", .{data_dir});

    std.Io.Dir.cwd().createDirPath(init.io, data_dir) catch {};

    // 0. Auto-run startup command if configured (using user's $PATH via init.environ_map)
    var auto_run_child: ?std.process.Child = null;
    if (cfg.autoRun) |cmd| {
        log_mod.logger.info("Auto-running startup command: {s}", .{cmd});
        const auto_argv = parseCommandArgs(allocator, cmd) catch |err| blk: {
            log_mod.logger.err("Failed to parse autoRun command '{s}': {any}", .{ cmd, err });
            break :blk null;
        };
        if (auto_argv) |argv| {
            defer {
                for (argv) |arg| allocator.free(arg);
                allocator.free(argv);
            }
            if (argv.len > 0) {
                auto_run_child = std.process.spawn(init.io, .{
                    .argv = argv,
                    .cwd = if (working_dir) |wd| .{ .path = wd } else .inherit,
                    .environ_map = init.environ_map,
                    .stdin = .ignore,
                    .stdout = .inherit,
                    .stderr = .inherit,
                }) catch |err| blk: {
                    log_mod.logger.err("Failed to auto-run command '{s}': {any}", .{ cmd, err });
                    break :blk null;
                };
            }
        }
    }
    defer if (auto_run_child) |*ch| {
        log_mod.logger.info("Terminating auto-run child process...", .{});
        ch.kill(init.io);
    };

    // 1. Resolve browser preference
    const engine_pref: platform.BrowserEngine = blk: {
        if (std.mem.eql(u8, cfg.browser, "firefox")) break :blk .firefox;
        if (std.mem.eql(u8, cfg.browser, "chrome")) break :blk .chrome;
        break :blk .auto;
    };

    // 1. Resolve native library path
    var temp_extracted_lib: ?[]const u8 = null;
    var native_lib_path: ?[]const u8 = null;
    if (pkg) |p| {
        temp_extracted_lib = p.extractNativeLibToTempFile(init.io, init.environ_map) catch |err| blk: {
            log_mod.logger.warn("Failed to extract native lib from package: {any}", .{err});
            break :blk null;
        };
        native_lib_path = temp_extracted_lib;
    } else if (cfg.loadLibrary) |libs| {
        if (libs.len > 0) {
            native_lib_path = libs[0];
        }
    }

    var resolved_native_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (native_lib_path) |nlp| {
        if (working_dir) |wd| {
            if (!std.fs.path.isAbsolute(nlp)) {
                native_lib_path = std.fmt.bufPrint(&resolved_native_path_buf, "{s}/{s}", .{ wd, nlp }) catch nlp;
            }
        }
    }

    // 2. Load native capability
    var native_cap_opt: ?NativeCapability = null;
    if (native_lib_path) |nlp| {
        log_mod.logger.info("Loading native library: {s}", .{nlp});
        native_cap_opt = NativeCapability.load(allocator, init.io, nlp) catch |err| blk: {
            if (err == error.LibcDependencyInNolibcHost) {
                log_mod.logger.warn("Skipped loading '{s}' on libc-free host. Run with the standard 'aerogel' binary (with libc) to use native C/glibc libraries.", .{nlp});
            } else {
                log_mod.logger.err("Failed to load native library {s}: {any}", .{ nlp, err });
            }
            break :blk null;
        };
    } else {
        log_mod.logger.warn("No native library specified, only launching browser.", .{});
    }
    defer if (native_cap_opt) |*nc| nc.deinit();

    // 3. Initialize Bridge
    var app_origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{cfg.port});
    defer allocator.free(app_origin);

    const bridge_server = try BridgeServer.init(allocator, init.io, if (native_cap_opt) |*nc| nc else null, app_origin, cfg.permissions);
    bridge_server.installHostApi();
    defer bridge_server.deinit();

    const InstallCtx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        cfg: *const config_mod.Config,
        config_path: []const u8,
        working_dir: []const u8,

        fn handleInstall(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            installer_mod.installApp(self.allocator, self.io, self.environ, self.cfg, self.config_path, self.working_dir) catch |err| {
                log_mod.logger.err("Install handler failed: {any}", .{err});
            };
        }

        fn handleUninstall(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            installer_mod.uninstallApp(self.allocator, self.io, self.environ, self.cfg) catch |err| {
                log_mod.logger.err("Uninstall handler failed: {any}", .{err});
            };
        }
    };
    var install_ctx = InstallCtx{
        .allocator = allocator,
        .io = init.io,
        .environ = init.environ_map,
        .cfg = target_install_cfg orelse cfg,
        .config_path = config_file_path orelse "",
        .working_dir = working_dir orelse ".",
    };
    bridge_server.setInstallHandler(&install_ctx, &InstallCtx.handleInstall);
    bridge_server.setUninstallHandler(&install_ctx, &InstallCtx.handleUninstall);

    const bridge_opt: ?*BridgeServer = bridge_server;
    var bridge_port = cfg.port;

    // 4. Start FileServer or standalone Bridge
    var file_server_opt: ?*FileServer = null;
    var server_future: ?std.Io.Future(void) = null;
    if (cfg.fileServer) {
        var resolved_base_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        var resolved_base_dir: []const u8 = cfg.appDirectory orelse "./www";
        if (working_dir) |wd| {
            if (!std.fs.path.isAbsolute(resolved_base_dir)) {
                resolved_base_dir = std.fmt.bufPrint(&resolved_base_dir_buf, "{s}/{s}", .{ wd, resolved_base_dir }) catch resolved_base_dir;
            }
        }
        const asset_src: server_mod.AssetSource = if (pkg) |p|
            .{ .package = p }
        else
            .{ .disk = resolved_base_dir };

        file_server_opt = try FileServer.init(allocator, init.io, cfg.port, app_origin, asset_src, bridge_opt, working_dir, cfg.allowedPaths);
        const actual_port = file_server_opt.?.port;
        bridge_port = actual_port;

        if (actual_port != cfg.port) {
            log_mod.logger.warn("Port {d} was in use; switched file server to port {d}", .{ cfg.port, actual_port });
            allocator.free(app_origin);
            app_origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{actual_port});
            if (bridge_opt) |b| {
                try b.setOrigin(app_origin);
            }
        }

        log_mod.logger.info("Starting file server for app {s} on port {d}", .{
            cfg.appId orelse "app",
            actual_port,
        });

        server_future = try init.io.concurrent(runFileServer, .{file_server_opt.?});
    } else {
        if (bridge_opt) |br| {
            bridge_port = socket_mod.findFreePort(init.io);
            file_server_opt = try FileServer.init(allocator, init.io, bridge_port, app_origin, .{ .disk = "." }, br, working_dir, cfg.allowedPaths);
            bridge_port = file_server_opt.?.port;
            log_mod.logger.info("Running standalone bridge server on port {d}", .{bridge_port});
            server_future = try init.io.concurrent(runFileServer, .{file_server_opt.?});
        }
    }
    defer {
        if (file_server_opt) |fs| {
            fs.stop();
        }
        if (server_future) |*f| {
            _ = f.await(init.io);
        }
        if (file_server_opt) |fs| {
            fs.deinit();
        }
    }

    // 5. Launch Browser
    var browser_pid: std.c.pid_t = 0;
    if (cfg.launchBrowser) {
        var bridge_url_buf: [128]u8 = undefined;
        const bridge_url = try std.fmt.bufPrint(&bridge_url_buf, "ws://localhost:{d}{s}", .{
            bridge_port,
            bridge_mod.WsPath,
        });

        var bridge_origin_buf: [128]u8 = undefined;
        const bridge_origin = try std.fmt.bufPrint(&bridge_origin_buf, "http://localhost:{d}", .{bridge_port});

        var launch_url_buf: [128]u8 = undefined;
        const launch_url = try std.fmt.bufPrint(&launch_url_buf, "{s}/", .{app_origin});

        const bridge_token_str = if (bridge_opt) |b| &b.secret else "";

        try launch_mod.launchWithDebugging(allocator, init.io, init.environ_map, .{
            .url = launch_url,
            .user_data_dir = data_dir,
            .engine_pref = engine_pref,
            .browser_prefix = browser_prefix,
            .bridge_url = bridge_url,
            .bridge_origin = bridge_origin,
            .bridge_token = bridge_token_str,
            .pwa = cfg.pwa,
        }, &browser_pid);
        if (browser_pid != 0) {
            bridge_server.browser_pid = browser_pid;
        }
    } else {
        log_mod.logger.info("Host ready (no browser launch requested)", .{});
    }

    // 6. Apply sandbox to main thread AFTER all init is complete, then
    //    enter the native call dispatch loop. The main thread is now
    //    sandboxed via Landlock and handles all native sync + async calls.
    const sandbox_mod = @import("security/sandbox.zig");
    if (cfg.permissions.sandbox.enabled) {
        sandbox_mod.applySandbox(allocator, init.io, cfg.permissions.sandbox, cfg.allowedPaths, working_dir) catch |err| {
            log_mod.logger.warn("Failed to apply sandbox: {any}", .{err});
        };
    }

    log_mod.logger.info("Entering native call dispatch loop", .{});
    while (bridge_server.waitForNativeCall()) |req| {
        bridge_server.executeNativeCall(req);
    }
}

fn runFileServer(server: *FileServer) void {
    server.run() catch |err| {
        log_mod.logger.err("FileServer error: {any}", .{err});
    };
}

test {
    _ = @import("config.zig");
    _ = @import("util/mime.zig");
    _ = @import("util/ignore.zig");
    _ = @import("util/random.zig");
    _ = @import("util/platform.zig");
    _ = @import("package.zig");
    _ = @import("net/socket.zig");
    _ = @import("net/raw_http.zig");
    _ = @import("net/websocket.zig");
    _ = @import("protocol/cdp.zig");
    _ = @import("protocol/bidi.zig");
    _ = @import("protocol/pwa.zig");
    _ = @import("bridge/bridge.zig");
    _ = @import("browser/js_api.zig");
    _ = @import("server/file_server.zig");
    _ = @import("installer.zig");
    _ = @import("security/sandbox.zig");
}
