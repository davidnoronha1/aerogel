const std = @import("std");
const platform = @import("../platform/platform.zig");
const socket_mod = @import("../net/socket.zig");
const js_api = @import("js_api.zig");
const cdp = @import("../protocol/cdp.zig");
const bidi = @import("../protocol/bidi.zig");
const pwa = @import("../protocol/pwa.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const wrapper_mod = @import("wrapper.zig");

pub const LaunchOptions = struct {
    url: []const u8,
    user_data_dir: []const u8,
    engine_pref: platform.BrowserEngine = .auto,
    browser_prefix: ?[]const u8 = null,
    /// Optional wrapper argv prepended before the browser executable:
    /// `<wrapper argv...> <browser path> <browser args...>`.
    browser_wrapper: ?[]const []const u8 = null,
    browser_path: ?[]const u8 = null,
    bridge_url: ?[]const u8 = null,
    bridge_origin: ?[]const u8 = null,
    bridge_token: ?[]const u8 = null,
    /// `launchArgs` JSON for the page, if the launch carries files.
    launch_args_json: ?[]const u8 = null,
    pwa: bool = false,
};

pub fn launchWithDebugging(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    options: LaunchOptions,
    browser_pid: ?*platform.process.Pid,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    log_mod.logger.info("Launching browser to {s}", .{options.url});

    const browser_info: platform.BrowserInfo = blk: {
        if (options.browser_path) |bp| {
            const eng = if (options.engine_pref == .auto) platform.BrowserEngine.chrome else options.engine_pref;
            break :blk .{ .path = bp, .engine = eng };
        } else {
            const found = try platform.findBrowser(arena_alloc, io, options.engine_pref, environ);
            if (found) |f| break :blk f;
            log_mod.logger.err("No supported browser (Chrome, Edge, Brave, or Firefox) found on system.", .{});
            return error.BrowserNotFound;
        }
    };

    const resolved_path = browser_info.path;
    const resolved_engine = browser_info.engine;

    const profile_dir = if (resolved_engine == .firefox)
        try platform.resolveFirefoxProfileDir(arena_alloc, io, options.user_data_dir, environ)
    else
        try arena_alloc.dupe(u8, options.user_data_dir);

    std.Io.Dir.cwd().createDirPath(io, profile_dir) catch {};

    const debug_port = socket_mod.findFreePort(io);

    var argv = std.array_list.Managed([]const u8).init(arena_alloc);
    if (options.browser_wrapper) |wrap| {
        if (wrap.len > 0) {
            const resolved_wrap = try wrapper_mod.resolveExecutable(arena_alloc, io, environ, wrap[0]);
            try argv.append(resolved_wrap);
            for (wrap[1..]) |wa| try argv.append(wa);
        }
    }
    try argv.append(resolved_path);

    const port_str = try std.fmt.allocPrint(arena_alloc, "{d}", .{debug_port});

    if (resolved_engine == .firefox) {
        try argv.append("-no-remote");
        try argv.append("-profile");
        try argv.append(profile_dir);
        try argv.append("--remote-debugging-port");
        try argv.append(port_str);
        try argv.append("-new-window");
        try argv.append(options.url);
    } else {
        const udir_arg = try std.fmt.allocPrint(arena_alloc, "--user-data-dir={s}", .{profile_dir});

        // PWA Mode: Check if app is installed in profile; if not, pre-install headlessly
        var app_id_opt: ?[]const u8 = null;
        if (options.pwa) {
            const manifest_id = try pwa.manifestIdForUrl(arena_alloc, options.url);
            if (pwa.findInstalledAppId(arena_alloc, io, profile_dir, manifest_id) catch null) |existing_id| {
                log_mod.logger.info("Found existing installed PWA App ID: {s}", .{existing_id});
                app_id_opt = existing_id;
            } else {
                log_mod.logger.info("PWA not yet installed in profile — performing silent headless pre-install...", .{});
                if (pwa.performHeadlessInstall(arena_alloc, io, resolved_path, profile_dir, options.url)) |new_id| {
                    app_id_opt = new_id;
                } else |err| {
                    log_mod.logger.warn("Headless PWA install failed: {any} — falling back to standard --app window", .{err});
                }
            }
        }

        try argv.append("--new-window");
        if (app_id_opt) |app_id| {
            const app_id_arg = try std.fmt.allocPrint(arena_alloc, "--app-id={s}", .{app_id});
            try argv.append(app_id_arg);
        } else {
            const app_arg = try std.fmt.allocPrint(arena_alloc, "--app={s}", .{options.url});
            try argv.append(app_arg);
        }

        try argv.append("--remote-debugging-pipe");
        try argv.append(udir_arg);
        try argv.append("--no-first-run");
        try argv.append("--no-default-browser-check");
        try argv.append("--disable-features=OutdatedBuildDetector");
        // Window Controls Overlay for custom titlebar
        try argv.append("--enable-features=WindowControlsOverlay");
        // Enable experimental PWA CDP domain (PWA.install/launch/uninstall)
        try argv.append("--enable-devtools-pwa-handler");
    }

    {
        var cmd_buf = std.array_list.Managed(u8).init(arena_alloc);
        defer cmd_buf.deinit();
        for (argv.items, 0..) |arg, idx| {
            if (idx != 0) try cmd_buf.append(' ');
            const needs_quote = std.mem.indexOfScalar(u8, arg, ' ') != null or std.mem.indexOfScalar(u8, arg, '"') != null;
            if (needs_quote) try cmd_buf.append('"');
            for (arg) |ch| {
                if (ch == '"') {
                    try cmd_buf.appendSlice("\\\"");
                } else {
                    try cmd_buf.append(ch);
                }
            }
            if (needs_quote) try cmd_buf.append('"');
        }
        log_mod.logger.info("Browser command: {s}", .{cmd_buf.items});
    }

    const bridge_url = options.bridge_url orelse "";
    const bridge_origin = options.bridge_origin orelse "";
    const bridge_token = options.bridge_token orelse "";
    const shim_source = try js_api.buildJSApiSourceWithLaunch(arena_alloc, bridge_url, bridge_origin, bridge_token, options.launch_args_json);

    var cdp_session_opt: ?cdp.CdpSession = null;

    var bidi_session_opt: ?bidi.BidiSession = null;

    if (resolved_engine == .firefox) {
        log_mod.logger.info("Spawning Firefox with debug port {d}", .{debug_port});
        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(io);

        bidi_session_opt = bidi.setupFirefoxRemoteDebugging(arena_alloc, io, debug_port, shim_source) catch |err| {
            log_mod.logger.err("Firefox remote debugging setup failed: {any}", .{err});
            child.kill(io);
            return err;
        };

        log_mod.logger.info("Browser active and attached.", .{});
        if (browser_pid) |bp| {
            if (child.id) |id| bp.* = platform.process.pidFromChild(id);
        }
    } else {
        log_mod.logger.info("Spawning Chromium with CDP pipes", .{});
        var spawned = try platform.spawnBrowserWithPipes(arena_alloc, argv.items);
        errdefer spawned.kill();

        cdp_session_opt = cdp.setupChromePipeDebugging(arena_alloc, spawned.read_fd, spawned.write_fd, shim_source) catch |err| blk: {
            log_mod.logger.warn("Chrome CDP pipe remote debugging not attached: {any} — continuing in standalone window mode", .{err});
            break :blk null;
        };

        if (cdp_session_opt) |*sess| {
            if (options.pwa) {
                // Background install PWA into profile
                const origin = blk: {
                    const parsed = std.Uri.parse(options.url) catch break :blk null;
                    const scheme = parsed.scheme;
                    const host = if (parsed.host) |h| h.percent_encoded else break :blk null;
                    const port = parsed.port;
                    var buf: [256]u8 = undefined;
                    const origin_slice = if (port) |p|
                        std.fmt.bufPrint(&buf, "{s}://{s}:{d}", .{ scheme, host, p }) catch break :blk null
                    else
                        std.fmt.bufPrint(&buf, "{s}://{s}", .{ scheme, host }) catch break :blk null;
                    break :blk arena_alloc.dupe(u8, origin_slice) catch null;
                };
                if (origin) |orig| {
                    if (pwa.resolveManifestId(arena_alloc, orig, "/")) |manifest_id| {
                        if (std.fmt.allocPrint(arena_alloc, "{s}/", .{std.mem.trimEnd(u8, orig, "/")})) |install_url| {
                            log_mod.logger.info("Installing PWA manifest {s} in background...", .{manifest_id});
                            var attempt: usize = 0;
                            while (attempt < 8) : (attempt += 1) {
                                time_mod.sleepMs(250);
                                if (sess.send(pwa.InstallParams, cdp.EmptyResult, "PWA.install", null, .{
                                    .manifestId = manifest_id,
                                    .installUrlOrBundleUrl = install_url,
                                })) |_| {
                                    log_mod.logger.info("PWA installed successfully on attempt {d}", .{attempt + 1});
                                    _ = sess.send(pwa.ChangeAppUserSettingsParams, cdp.EmptyResult, "PWA.changeAppUserSettings", null, .{
                                        .manifestId = manifest_id,
                                        .displayMode = .standalone,
                                    }) catch {};
                                    break;
                                } else |err| {
                                    if (attempt == 7) {
                                        log_mod.logger.warn("PWA install error after {d} attempts: {any}", .{ attempt + 1, err });
                                    }
                                }
                            }
                        } else |_| {}
                    } else |_| {}
                }
            }
        }

        log_mod.logger.info("Browser active and attached.", .{});
        if (browser_pid) |bp| {
            bp.* = spawned.pid;
        }
    }

    log_mod.logger.info("Browser launched successfully.", .{});
}
