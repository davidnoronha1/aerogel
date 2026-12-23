const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const app_mod = @import("app.zig");
const path_util = @import("util/path.zig");
const log_mod = @import("util/log.zig");
const time_mod = @import("util/time.zig");
const pwa_install = @import("pwa_install.zig");
const banner = @import("banner.zig");
const cli_args = @import("cli_args.zig");

/// Disable Zig's default per-thread 256 KB signal-stack TLS buffer. It is
/// allocated for every thread in the process (and in each loaded native .so)
/// and dominates daemon RSS. Backtraces on normal crashes are unaffected.
pub const std_options: std.Options = .{ .signal_stack_size = null };

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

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

    banner.print("Aerogel");

    var config_path: ?[]const u8 = null;
    var variant: ?[]const u8 = null;
    var working_dir: ?[]const u8 = null;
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
        if (cli_args.value(&args_iter, a, &.{ "--config", "-c" })) |v| {
            config_path = v orelse config_path;
        } else if (cli_args.value(&args_iter, a, &.{ "--variant", "-v" })) |v| {
            variant = v orelse variant;
        } else if (cli_args.value(&args_iter, a, &.{ "--workingDir", "--workingDirectory" })) |v| {
            working_dir = v orelse working_dir;
        } else if (cli_args.value(&args_iter, a, &.{"--browser-wrapper"})) |v| {
            browser_wrapper = v orelse return error.MissingBrowserWrapperArgument;
        } else if (cli_args.value(&args_iter, a, &.{"--buildPackage"})) |v| {
            build_package = v orelse build_package;
        } else if (cli_args.value(&args_iter, a, &.{"--aerogelBinary"})) |v| {
            aerogel_binary = v orelse aerogel_binary;
        } else if (cli_args.value(&args_iter, a, &.{ "--ignoreFile", "--ignore" })) |v| {
            if (v) |path| try ignore_files.append(arena, path);
        } else if (cli_args.value(&args_iter, a, &.{"--autoRun"})) |v| {
            auto_run_override = v orelse auto_run_override;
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

    if (config_path == null) config_path = config_mod.findDefaultName(init.io, working_dir);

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

        const resolved_lib = try config_mod.pathIn(arena, working_dir, lib.?);
        const resolved_app_dir = try config_mod.pathIn(arena, working_dir, app_dir);

        try pack.createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, false);
        log_mod.logger.info("Package written to {s}", .{out});
        return;
    }

    const app = app_mod.App.init(init, .{
        .config_path = config_path,
        .variant = variant,
        .working_dir = working_dir,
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
        if (cli_args.value(args_iter, a, &.{"--socket"})) |v| {
            opts.socket_path = v;
        } else if (cli_args.value(args_iter, a, &.{"--port"})) |v| {
            if (v) |port| opts.port = try std.fmt.parseInt(u16, port, 10);
        } else if (cli_args.value(args_iter, a, &.{"--idle-timeout"})) |v| {
            if (v) |ms| opts.idle_timeout_ms = try std.fmt.parseInt(u64, ms, 10);
        } else if (cli_args.value(args_iter, a, &.{"--profile-dir"})) |v| {
            opts.profile_dir = v;
        } else if (cli_args.value(args_iter, a, &.{"--browser"})) |v| {
            opts.browser_path = v;
        } else if (cli_args.value(args_iter, a, &.{"--browser-wrapper"})) |v| {
            opts.browser_wrapper = v orelse return error.MissingBrowserWrapperArgument;
        } else if (cli_args.value(args_iter, a, &.{"--browser-args"})) |v| {
            opts.browser_args = v orelse return error.MissingBrowserArgsArgument;
        } else if (cli_args.value(args_iter, a, &.{"--target"})) |v| {
            close_target = v orelse return error.MissingTargetArgument;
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
        } else if (cli_args.value(args_iter, a, &.{ "--config", "-c" })) |v| {
            opts.config_path = v;
        } else if (cli_args.value(args_iter, a, &.{ "--variant", "-v" })) |v| {
            opts.variant = v;
        } else if (cli_args.value(args_iter, a, &.{ "--workingDir", "--appDir" })) |v| {
            opts.app_dir = v;
        } else if (cli_args.value(args_iter, a, &.{"--socket"})) |v| {
            opts.socket_path = v;
        } else if (cli_args.value(args_iter, a, &.{"--instance-key"})) |v| {
            opts.instance_key = v;
        } else if (cli_args.value(args_iter, a, &.{"--idle-timeout"})) |v| {
            if (v) |ms| opts.daemon_idle_timeout_ms = try std.fmt.parseInt(u64, ms, 10);
        } else if (cli_args.value(args_iter, a, &.{"--file"})) |v| {
            try file_requests.append(arena, .{ .path = v orelse return error.MissingFileArgument, .access = .read });
        } else if (cli_args.value(args_iter, a, &.{"--file-rw"})) |v| {
            try file_requests.append(arena, .{ .path = v orelse return error.MissingFileArgument, .access = .read_write });
        } else if (cli_args.value(args_iter, a, &.{"--browser-wrapper"})) |v| {
            opts.browser_wrapper = v orelse return error.MissingBrowserWrapperArgument;
        } else if (cli_args.value(args_iter, a, &.{"--browser-args"})) |v| {
            opts.browser_args = v orelse return error.MissingBrowserArgsArgument;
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

    const Out = struct {
        mode: []const u8,
        appId: []const u8,
        origin: []const u8,
        url: []const u8,
        targetId: []const u8,
        reused: bool,
        windowIdentity: ?[]const u8 = null,
        files: []const client_mod.LaunchFileResult,
    };
    const line = try protocol.encodeLine(arena, Out{
        .mode = @tagName(res.mode),
        .appId = res.app_id,
        .origin = res.origin,
        .url = res.url,
        .targetId = res.target_id,
        .reused = res.reused,
        .windowIdentity = res.window_identity,
        .files = res.files,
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
        \\  aerogel --config <path> [--variant <name>] [--workingDir <dir>] [--browser-wrapper <cmd>] [--autoRun <cmd>] [--buildPackage <out> --aerogelBinary <path>]
        \\  aerogel daemon [ping|list|close --target <id>|shutdown] [--socket <path>] [--port <port>] [--idle-timeout <ms>] [--profile-dir <dir>] [--browser <path>] [--browser-wrapper <cmd>] [--browser-args <str>]
        \\  aerogel launch --config <path> [--variant <name>] [--workingDir <dir>] [--socket <path>] [--instance-key <key>] [--browser-wrapper <cmd>] [--browser-args <str>] [--file <path>] [--file-rw <path>] [--no-daemon] [-- <argv...>]
        \\
        \\Options:
        \\  --config, -c <path>    config file (json)
        \\  --variant, -v <name>   config variant to use (e.g. package, macos, windows)
        \\  --workingDir <dir>     working directory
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
    _ = cli_args;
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
    _ = @import("server/tasks.zig");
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
