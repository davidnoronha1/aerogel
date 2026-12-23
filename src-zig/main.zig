const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const app_mod = @import("app.zig");
const path_util = @import("util/path.zig");
const log_mod = @import("util/log.zig");
const time_mod = @import("util/time.zig");
const pwa_install = @import("pwa_install.zig");

pub const AEROGEL_VERSION = "0.0.1";

/// Disable Zig's default per-thread 256 KB signal-stack TLS buffer. It is
/// allocated for every thread in the process (and in each loaded native .so)
/// and dominates daemon RSS. Backtraces on normal crashes are unaffected.
pub const std_options: std.Options = .{ .signal_stack_size = null };

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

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
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        AEROGEL_VERSION,            esc,
        esc,                        esc,
        builtin.zig_version_string, esc,
    });
}

pub fn main(init: std.process.Init) !void {
    time_mod.setIo(init.io);
    const allocator = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    _ = args_iter.next(); // skip argv[0]

    // Peek first arg to dispatch daemon/launch subcommands without banner noise.
    const first_arg = args_iter.next();
    if (first_arg) |fa| {
        if (std.mem.eql(u8, fa, "daemon")) {
            try runDaemonCli(init, arena, &args_iter);
            return;
        }
        if (std.mem.eql(u8, fa, "launch")) {
            try runLaunchCli(init, arena, &args_iter);
            return;
        }
        if (std.mem.eql(u8, fa, "install-pwa")) {
            try runInstallPwaCli(init, arena, &args_iter);
            return;
        }
        if (std.mem.eql(u8, fa, "app")) {
            try runAppCli(init, arena, &args_iter);
            return;
        }
    }

    printBanner();

    var config_path: ?[]const u8 = null;
    var variant: ?[]const u8 = null;
    var working_dir: ?[]const u8 = null;
    var browser_prefix: ?[]const u8 = null;
    var browser_wrapper: ?[]const u8 = null;
    var build_package: ?[]const u8 = null;
    var aerogel_binary: ?[]const u8 = null;
    var auto_run_override: ?[]const u8 = null;
    var ignore_files: std.ArrayList([]const u8) = .empty;
    var saw_arg = false;

    var pending_arg = first_arg;
    while (pending_arg orelse args_iter.next()) |a| {
        pending_arg = null;
        saw_arg = true;
        if (std.mem.eql(u8, a, "--config") or std.mem.eql(u8, a, "-c")) {
            if (args_iter.next()) |v| config_path = v;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            config_path = a["--config=".len..];
        } else if (std.mem.eql(u8, a, "--variant") or std.mem.eql(u8, a, "-v")) {
            if (args_iter.next()) |v| variant = v;
        } else if (std.mem.startsWith(u8, a, "--variant=")) {
            variant = a["--variant=".len..];
        } else if (std.mem.eql(u8, a, "--workingDir") or std.mem.eql(u8, a, "--workingDirectory")) {
            if (args_iter.next()) |v| working_dir = v;
        } else if (std.mem.startsWith(u8, a, "--workingDir=")) {
            working_dir = a["--workingDir=".len..];
        } else if (std.mem.startsWith(u8, a, "--workingDirectory=")) {
            working_dir = a["--workingDirectory=".len..];
        } else if (std.mem.eql(u8, a, "--browserPrefix")) {
            if (args_iter.next()) |v| browser_prefix = v;
        } else if (std.mem.startsWith(u8, a, "--browserPrefix=")) {
            browser_prefix = a["--browserPrefix=".len..];
        } else if (std.mem.eql(u8, a, "--browser-wrapper")) {
            browser_wrapper = args_iter.next() orelse return error.MissingBrowserWrapperArgument;
        } else if (std.mem.startsWith(u8, a, "--browser-wrapper=")) {
            browser_wrapper = a["--browser-wrapper=".len..];
        } else if (std.mem.eql(u8, a, "--buildPackage")) {
            if (args_iter.next()) |v| build_package = v;
        } else if (std.mem.startsWith(u8, a, "--buildPackage=")) {
            build_package = a["--buildPackage=".len..];
        } else if (std.mem.eql(u8, a, "--aerogelBinary")) {
            if (args_iter.next()) |v| aerogel_binary = v;
        } else if (std.mem.startsWith(u8, a, "--aerogelBinary=")) {
            aerogel_binary = a["--aerogelBinary=".len..];
        } else if (std.mem.eql(u8, a, "--ignoreFile") or std.mem.eql(u8, a, "--ignore")) {
            if (args_iter.next()) |v| try ignore_files.append(arena, v);
        } else if (std.mem.startsWith(u8, a, "--ignoreFile=")) {
            try ignore_files.append(arena, a["--ignoreFile=".len..]);
        } else if (std.mem.startsWith(u8, a, "--ignore=")) {
            try ignore_files.append(arena, a["--ignore=".len..]);
        } else if (std.mem.eql(u8, a, "--autoRun")) {
            if (args_iter.next()) |v| auto_run_override = v;
        } else if (std.mem.startsWith(u8, a, "--autoRun=")) {
            auto_run_override = a["--autoRun=".len..];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            return;
        } else {
            log_mod.logger.warn("Unknown arg: {s}", .{a});
        }
    }

    // With no arguments, run only if a self-extracting package is attached;
    // otherwise print usage (matching the CLI behavior).
    if (!saw_arg) {
        const app = app_mod.App.init(init, .{}) catch |err| {
            if (err == error.MissingConfig) {
                printUsage();
                return;
            }
            return err;
        };
        defer app.deinit();
        try app.run();
        return;
    }

    if (config_path == null) {
        const candidates = [_][]const u8{
            "aerogel.cfg.json",
            "config.json",
        };
        for (candidates) |cand| {
            const target_path = if (working_dir) |wd|
                try std.fs.path.join(arena, &.{ wd, cand })
            else
                cand;
            if (std.Io.Dir.cwd().access(init.io, target_path, .{})) |_| {
                config_path = cand;
                break;
            } else |_| {}
        }
    }

    if (build_package) |out| {
        const cp = config_path orelse {
            log_mod.logger.err("Missing --config <path> (could not find aerogel.cfg.json)", .{});
            printUsage();
            return error.MissingConfig;
        };

        const resolved_config_path = try path_util.resolveConfigPath(arena, init.io, working_dir, cp);
        const cfg_text = try std.Io.Dir.cwd().readFileAlloc(init.io, resolved_config_path, arena, .limited(4 * 1024 * 1024));
        var cfg = try config_mod.Config.fromSlice(allocator, null, cfg_text, resolved_config_path, variant);
        defer cfg.deinit();
        if (auto_run_override) |aro| cfg.autoRun = if (aro.len == 0) null else aro;
        try cfg.validate();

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
        const pack = @import("packager/pack.zig");
        const lib = if (cfg.loadLibrary) |ll| if (ll.len > 0) ll[0] else null else null;
        if (lib == null) {
            log_mod.logger.err("Config missing loadLibrary for packaging", .{});
            return error.MissingConfig;
        }

        const resolved_lib = if (working_dir != null and !std.fs.path.isAbsolute(lib.?))
            try std.fs.path.join(arena, &.{ working_dir.?, lib.? })
        else
            lib.?;

        const resolved_app_dir = if (working_dir != null and !std.fs.path.isAbsolute(app_dir))
            try std.fs.path.join(arena, &.{ working_dir.?, app_dir })
        else
            app_dir;

        try pack.createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, false);
        log_mod.logger.info("Package written to {s}", .{out});
        return;
    }

    const app = app_mod.App.init(init, .{
        .config_path = config_path,
        .variant = variant,
        .working_dir = working_dir,
        .browser_prefix = browser_prefix,
        .browser_wrapper = browser_wrapper,
        .auto_run_override = auto_run_override,
    }) catch |err| {
        if (err == error.MissingConfig) {
            log_mod.logger.err("Missing --config <path> (could not find aerogel.cfg.json)", .{});
            printUsage();
        }
        return err;
    };
    defer app.deinit();

    try app.run();
}

// ---------------------------------------------------------------------------
// Subcommands
// ---------------------------------------------------------------------------

fn runDaemonCli(init: std.process.Init, arena: std.mem.Allocator, args_iter: anytype) !void {
    const daemon_mod = @import("daemon/daemon.zig");
    const client_mod = @import("daemon/client.zig");
    const protocol = @import("daemon/protocol.zig");

    var opts: daemon_mod.Options = .{};
    var subcmd: ?[]const u8 = null;
    var close_target: ?[]const u8 = null;

    while (args_iter.next()) |a| {
        if (std.mem.eql(u8, a, "--socket")) {
            opts.socket_path = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--socket=")) {
            opts.socket_path = a["--socket=".len..];
        } else if (std.mem.eql(u8, a, "--port")) {
            if (args_iter.next()) |v| opts.port = try std.fmt.parseInt(u16, v, 10);
        } else if (std.mem.startsWith(u8, a, "--port=")) {
            opts.port = try std.fmt.parseInt(u16, a["--port=".len..], 10);
        } else if (std.mem.eql(u8, a, "--idle-timeout")) {
            if (args_iter.next()) |v| opts.idle_timeout_ms = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.startsWith(u8, a, "--idle-timeout=")) {
            opts.idle_timeout_ms = try std.fmt.parseInt(u64, a["--idle-timeout=".len..], 10);
        } else if (std.mem.eql(u8, a, "--profile-dir")) {
            opts.profile_dir = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--profile-dir=")) {
            opts.profile_dir = a["--profile-dir=".len..];
        } else if (std.mem.eql(u8, a, "--browser")) {
            opts.browser_path = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--browser=")) {
            opts.browser_path = a["--browser=".len..];
        } else if (std.mem.eql(u8, a, "--browser-wrapper")) {
            opts.browser_wrapper = args_iter.next() orelse return error.MissingBrowserWrapperArgument;
        } else if (std.mem.startsWith(u8, a, "--browser-wrapper=")) {
            opts.browser_wrapper = a["--browser-wrapper=".len..];
        } else if (std.mem.eql(u8, a, "--browser-args")) {
            opts.browser_args = args_iter.next() orelse return error.MissingBrowserArgsArgument;
        } else if (std.mem.startsWith(u8, a, "--browser-args=")) {
            opts.browser_args = a["--browser-args=".len..];
        } else if (std.mem.eql(u8, a, "--target")) {
            close_target = args_iter.next() orelse return error.MissingTargetArgument;
        } else if (std.mem.startsWith(u8, a, "--target=")) {
            close_target = a["--target=".len..];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            return;
        } else if (subcmd == null and (std.mem.eql(u8, a, "ping") or std.mem.eql(u8, a, "list") or std.mem.eql(u8, a, "close") or std.mem.eql(u8, a, "shutdown"))) {
            subcmd = a;
        } else if (subcmd != null and std.mem.eql(u8, subcmd.?, "close") and close_target == null) {
            close_target = a;
        } else {
            log_mod.logger.warn("Unknown daemon arg: {s}", .{a});
        }
    }

    if (subcmd) |sc| {
        const resp = if (std.mem.eql(u8, sc, "ping"))
            try client_mod.ping(arena, init.environ_map, opts.socket_path)
        else if (std.mem.eql(u8, sc, "list"))
            try client_mod.list(arena, init.environ_map, opts.socket_path)
        else if (std.mem.eql(u8, sc, "close"))
            try client_mod.close(arena, init.environ_map, opts.socket_path, close_target orelse return error.MissingTargetArgument)
        else
            try client_mod.shutdown(arena, init.environ_map, opts.socket_path);
        defer resp.deinit();

        const out = try protocol.encodeLine(arena, resp.value);
        try std.Io.File.stdout().writeStreamingAll(init.io, out);
        if (!resp.value.ok) return error.DaemonCommandFailed;
        return;
    }

    const d = try daemon_mod.Daemon.init(init, opts);
    defer d.deinit();
    try d.run();
}

fn runInstallPwaCli(init: std.process.Init, arena: std.mem.Allocator, args_iter: anytype) !void {
    var opts: pwa_install.Options = .{};
    while (args_iter.next()) |a| {
        if (std.mem.eql(u8, a, "--dir")) {
            opts.dir = args_iter.next();
        } else if (std.mem.eql(u8, a, "--port")) {
            if (args_iter.next()) |v| opts.port = try std.fmt.parseInt(u16, v, 10);
        } else if (std.mem.eql(u8, a, "--profile")) {
            opts.profile = args_iter.next();
        } else if (std.mem.eql(u8, a, "--browser")) {
            opts.browser = args_iter.next();
        } else if (std.mem.eql(u8, a, "--uninstall")) {
            opts.uninstall = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("{s}", .{install_pwa_usage});
            return;
        } else {
            std.debug.print("install-pwa: unknown argument {s}\n{s}", .{ a, install_pwa_usage });
            return error.UsageError;
        }
    }
    try pwa_install.run(arena, init.io, init.environ_map, opts);
}

fn runAppCli(init: std.process.Init, arena: std.mem.Allocator, args_iter: anytype) !void {
    const web_app = @import("web_app.zig");
    var opts: web_app.Options = .{};
    while (args_iter.next()) |a| {
        if (std.mem.eql(u8, a, "--dir")) {
            opts.dir = args_iter.next();
        } else if (std.mem.eql(u8, a, "--port")) {
            if (args_iter.next()) |v| opts.port = try std.fmt.parseInt(u16, v, 10);
        } else if (std.mem.eql(u8, a, "--profile")) {
            opts.profile = args_iter.next();
        } else if (std.mem.eql(u8, a, "--file")) {
            opts.file = args_iter.next();
        } else if (std.mem.eql(u8, a, "--browser")) {
            opts.browser = args_iter.next();
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("{s}", .{app_usage});
            return;
        } else {
            std.debug.print("app: unknown argument {s}\n{s}", .{ a, app_usage });
            return error.UsageError;
        }
    }
    try web_app.run(arena, init.io, init.environ_map, opts);
}

const app_usage =
    \\usage: aerogel app --dir <webroot> [--port N] [--profile <dir>] [--browser <chromium>]
    \\       aerogel app --dir <webroot> --port N --file <path> [--profile <dir>] [--browser <chromium>]
    \\  Runs a front-end-only web app (no bridge, no shim, no secret). Without --file it serves the
    \\  folder and opens a window for as long as the profile's browser runs. With --file it installs
    \\  the app on localhost:N if the profile lacks it, then opens it with ?file=<real path>.
    \\  --profile defaults to <aerogel data dir>/webapps.
    \\
;

const install_pwa_usage =
    \\usage: aerogel install-pwa --dir <webroot> --port <fixed port> --profile <dir> [--browser <chromium>]
    \\       aerogel install-pwa --uninstall --port <fixed port> --profile <dir> [--browser <chromium>]
    \\  Installs the folder as a headless Chromium web app (serves it on localhost:<port> while
    \\  installing, waits for its service worker, sets standalone, removes Chromium's duplicate
    \\  desktop entry) and prints the app id. The installed app needs no server.
    \\
;

fn runLaunchCli(init: std.process.Init, arena: std.mem.Allocator, args_iter: anytype) !void {
    const client_mod = @import("daemon/client.zig");
    const protocol = @import("daemon/protocol.zig");

    var opts: client_mod.LaunchOptions = .{};
    var app_argv: std.ArrayList([]const u8) = .empty;
    var file_requests: std.ArrayList(client_mod.LaunchFileRequest) = .empty;
    var after_dash_dash = false;

    while (args_iter.next()) |a| {
        if (after_dash_dash) {
            try app_argv.append(arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            after_dash_dash = true;
        } else if (std.mem.eql(u8, a, "--config") or std.mem.eql(u8, a, "-c")) {
            opts.config_path = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            opts.config_path = a["--config=".len..];
        } else if (std.mem.eql(u8, a, "--variant") or std.mem.eql(u8, a, "-v")) {
            opts.variant = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--variant=")) {
            opts.variant = a["--variant=".len..];
        } else if (std.mem.eql(u8, a, "--workingDir") or std.mem.eql(u8, a, "--appDir")) {
            opts.app_dir = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--workingDir=")) {
            opts.app_dir = a["--workingDir=".len..];
        } else if (std.mem.startsWith(u8, a, "--appDir=")) {
            opts.app_dir = a["--appDir=".len..];
        } else if (std.mem.eql(u8, a, "--socket")) {
            opts.socket_path = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--socket=")) {
            opts.socket_path = a["--socket=".len..];
        } else if (std.mem.eql(u8, a, "--instance-key")) {
            opts.instance_key = args_iter.next();
        } else if (std.mem.startsWith(u8, a, "--instance-key=")) {
            opts.instance_key = a["--instance-key=".len..];
        } else if (std.mem.eql(u8, a, "--idle-timeout")) {
            if (args_iter.next()) |v| opts.daemon_idle_timeout_ms = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.startsWith(u8, a, "--idle-timeout=")) {
            opts.daemon_idle_timeout_ms = try std.fmt.parseInt(u64, a["--idle-timeout=".len..], 10);
        } else if (std.mem.eql(u8, a, "--file") or std.mem.eql(u8, a, "--file-rw")) {
            const access: client_mod.LaunchFileAccess = if (std.mem.eql(u8, a, "--file-rw"))
                .read_write
            else
                .read;
            const path = args_iter.next() orelse return error.MissingFileArgument;
            try file_requests.append(arena, .{ .path = path, .access = access });
        } else if (std.mem.startsWith(u8, a, "--file=")) {
            try file_requests.append(arena, .{ .path = a["--file=".len..], .access = .read });
        } else if (std.mem.startsWith(u8, a, "--file-rw=")) {
            try file_requests.append(arena, .{ .path = a["--file-rw=".len..], .access = .read_write });
        } else if (std.mem.eql(u8, a, "--browser-wrapper")) {
            opts.browser_wrapper = args_iter.next() orelse return error.MissingBrowserWrapperArgument;
        } else if (std.mem.startsWith(u8, a, "--browser-wrapper=")) {
            opts.browser_wrapper = a["--browser-wrapper=".len..];
        } else if (std.mem.eql(u8, a, "--browser-args")) {
            opts.browser_args = args_iter.next() orelse return error.MissingBrowserArgsArgument;
        } else if (std.mem.startsWith(u8, a, "--browser-args=")) {
            opts.browser_args = a["--browser-args=".len..];
        } else if (std.mem.eql(u8, a, "--no-daemon")) {
            opts.no_daemon = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            return;
        } else {
            try app_argv.append(arena, a);
        }
    }

    opts.argv = app_argv.items;
    opts.files = file_requests.items;
    var res = try client_mod.launch(init, opts);
    defer res.deinit(init.gpa);

    const OutFile = struct {
        path: []const u8,
        requested: client_mod.LaunchFileAccess,
        granted: client_mod.LaunchFileAccess,
    };
    const out_files = try arena.alloc(OutFile, res.files.len);
    for (res.files, 0..) |f, i| {
        out_files[i] = .{ .path = f.path, .requested = f.requested, .granted = f.granted };
    }
    const Out = struct {
        mode: []const u8,
        appId: []const u8,
        origin: []const u8,
        url: []const u8,
        targetId: []const u8,
        reused: bool,
        windowIdentity: ?[]const u8 = null,
        files: []const OutFile,
    };
    const line = try protocol.encodeLine(arena, Out{
        .mode = @tagName(res.mode),
        .appId = res.app_id,
        .origin = res.origin,
        .url = res.url,
        .targetId = res.target_id,
        .reused = res.reused,
        .windowIdentity = res.window_identity,
        .files = out_files,
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

// ---------------------------------------------------------------------------
// Usage
// ---------------------------------------------------------------------------

fn printUsage() void {
    std.debug.print(
        \\aerogel (zig) — microapp host
        \\
        \\Usage:
        \\  aerogel --config <path> [--variant <name>] [--workingDir <dir>] [--browserPrefix <str>] [--browser-wrapper <cmd>] [--autoRun <cmd>] [--buildPackage <out> --aerogelBinary <path>]
        \\  aerogel daemon [ping|list|close --target <id>|shutdown] [--socket <path>] [--port <port>] [--idle-timeout <ms>] [--profile-dir <dir>] [--browser <path>] [--browser-wrapper <cmd>] [--browser-args <str>]
        \\  aerogel launch --config <path> [--variant <name>] [--workingDir <dir>] [--socket <path>] [--instance-key <key>] [--browser-wrapper <cmd>] [--browser-args <str>] [--file <path>] [--file-rw <path>] [--no-daemon] [-- <argv...>]
        \\
        \\Options:
        \\  --config, -c <path>    config file (json)
        \\  --variant, -v <name>   config variant to use (e.g. package, macos, windows)
        \\  --workingDir <dir>     working directory
        \\  --browserPrefix <str>  custom browser launch prefix
        \\  --browser-wrapper <cmd> run the browser through this argv wrapper (overrides AEROGEL_BROWSER_WRAPPER)
        \\  --browser-args <str>   extra browser arguments appended after aerogel's own (overrides AEROGEL_BROWSER_ARGS)
        \\  --autoRun <cmd>        command to run in background on startup (uses user's $PATH)
        \\  --buildPackage <out>   build self-extracting package (needs --aerogelBinary)
        \\  --aerogelBinary <path> host binary to prepend for --buildPackage
        \\  --ignoreFile <glob>    ignore pattern for --buildPackage (alias: --ignore)
        \\  --help                 this help
        \\
    , .{});
}

test {
    _ = @import("config.zig");
    _ = @import("util/mime.zig");
    _ = @import("util/ignore.zig");
    _ = @import("platform/platform.zig");
    _ = @import("util/path.zig");
    _ = @import("packager/package.zig");
    _ = @import("net/socket.zig");
    _ = @import("net/ws_frame.zig");
    _ = @import("protocol/cdp.zig");
    _ = @import("protocol/pwa.zig");
    _ = @import("bridge/bridge.zig");
    _ = @import("browser/js_api.zig");
    _ = @import("browser/wrapper.zig");
    _ = @import("app.zig");
    _ = @import("web_app.zig");
    _ = @import("lib.zig");
    _ = @import("server/bridge_http_server.zig");
    _ = @import("installer.zig");
    _ = @import("security/sandbox.zig");
    _ = @import("files/builtin_fs.zig");
    _ = @import("daemon/protocol.zig");
    _ = @import("daemon/origin.zig");
    _ = @import("daemon/idle.zig");
    _ = @import("daemon/socket_util.zig");
    _ = @import("daemon/window_url.zig");
    _ = @import("daemon/client.zig");
    _ = @import("daemon/daemon.zig");
    _ = @import("daemon/http_conn.zig");
    _ = @import("daemon/worker.zig");
}
