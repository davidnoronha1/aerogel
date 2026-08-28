const std = @import("std");
const platform = @import("../util/platform.zig");
const socket_mod = @import("../net/socket.zig");
const js_api = @import("js_api.zig");
const cdp = @import("../protocol/cdp.zig");
const bidi = @import("../protocol/bidi.zig");
const log_mod = @import("../util/log.zig");

pub const LaunchOptions = struct {
    url: []const u8,
    user_data_dir: []const u8,
    engine_pref: platform.BrowserEngine = .auto,
    browser_prefix: ?[]const u8 = null,
    browser_path: ?[]const u8 = null,
    bridge_url: ?[]const u8 = null,
    bridge_origin: ?[]const u8 = null,
    bridge_token: ?[]const u8 = null,
};

pub fn launchWithDebugging(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    options: LaunchOptions,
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

    platform.killBrowsersUsingDir(arena_alloc, io, profile_dir) catch |err| {
        log_mod.logger.warn("killBrowsersUsingDir warning: {any}", .{err});
    };

    const debug_port = socket_mod.findFreePort(io);

    var argv = std.array_list.Managed([]const u8).init(arena_alloc);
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
        const app_arg = try std.fmt.allocPrint(arena_alloc, "--app={s}", .{options.url});
        const rport_arg = try std.fmt.allocPrint(arena_alloc, "--remote-debugging-port={d}", .{debug_port});
        const udir_arg = try std.fmt.allocPrint(arena_alloc, "--user-data-dir={s}", .{profile_dir});

        try argv.append("--new-window");
        try argv.append(app_arg);
        try argv.append(rport_arg);
        try argv.append(udir_arg);
        try argv.append("--no-first-run");
        try argv.append("--no-default-browser-check");
        try argv.append("--disable-features=OutdatedBuildDetector");
    }

    log_mod.logger.info("Spawning browser: {s} with debug port {d}", .{ resolved_path, debug_port });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    const bridge_url = options.bridge_url orelse "";
    const bridge_origin = options.bridge_origin orelse "";
    const bridge_token = options.bridge_token orelse "";
    const shim_source = try js_api.buildJSApiSource(arena_alloc, bridge_url, bridge_origin, bridge_token);

    // Run remote debugging setup
    if (resolved_engine == .firefox) {
        bidi.setupFirefoxRemoteDebugging(arena_alloc, io, debug_port, shim_source) catch |err| {
            log_mod.logger.err("Firefox remote debugging setup failed: {any}", .{err});
            child.kill(io);
            return err;
        };
    } else {
        cdp.setupChromeRemoteDebugging(arena_alloc, io, debug_port, shim_source) catch |err| {
            log_mod.logger.err("Chrome CDP remote debugging setup failed: {any}", .{err});
            child.kill(io);
            return err;
        };
    }

    log_mod.logger.info("Browser active and attached. Waiting for window close...", .{});

    // Wait for browser process to exit
    _ = try child.wait(io);
    log_mod.logger.info("Browser window closed. Exiting.", .{});
}
