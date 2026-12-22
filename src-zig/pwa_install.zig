//! `aerogel install-pwa` and `aerogel install-pwa --uninstall`: the install-time half of a
//! front-end-only web app. It serves a folder on a fixed localhost port, waits until the app's
//! service worker is active (its install step has then cached everything it precaches), installs
//! the app headlessly into a Chromium profile, sets standalone display, and removes the duplicate
//! desktop entry Chromium writes. It prints the app id on stdout. Nothing here runs when the
//! installed app runs: the app works from its service worker cache alone.

const std = @import("std");
const pwa = @import("protocol/pwa.zig");
const cdp = @import("protocol/cdp.zig");
const platform = @import("platform/platform.zig");
const server_mod = @import("server/http_server.zig");
const log_mod = @import("util/log.zig");
const time_mod = @import("util/time.zig");

pub const Options = struct {
    dir: ?[]const u8 = null,
    port: u16 = 0,
    profile: ?[]const u8 = null,
    browser: ?[]const u8 = null,
    uninstall: bool = false,
};

const EvaluateResult = struct {
    result: struct { value: ?[]const u8 = null } = .{},
};

const page_ready_js =
    \\(async () => {
    \\  const ready = navigator.serviceWorker.ready.then(() => 'ready');
    \\  const timeout = new Promise((r) => setTimeout(() => r('timeout'), 30000));
    \\  return Promise.race([ready, timeout]);
    \\})()
;

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, opts: Options) !void {
    const profile = opts.profile orelse return usage("--profile is required");
    if (opts.port == 0) return usage("--port is required (a fixed port: the app's identity is its origin)");
    const origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{opts.port});
    const manifest_id = try pwa.resolveManifestId(allocator, origin, "/");
    const browser = opts.browser orelse "/usr/bin/chromium";

    const url = try std.fmt.allocPrint(allocator, "{s}/", .{origin});
    const udir_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile});

    if (!opts.uninstall) {
        const dir = opts.dir orelse return usage("--dir is required for install");
        var srv = try server_mod.HTTPServer.init(allocator, io, opts.port, origin, .{ .disk = dir }, null, null);
        defer srv.deinit();
        try srv.addDefaultMiddleware();
        try srv.start();
        if (srv.port != opts.port) {
            log_mod.logger.err("port {d} is in use; refusing to install under a different origin", .{opts.port});
            return error.PortInUse;
        }
        var serving = try io.concurrent(serveThread, .{srv});
        defer {
            srv.stop();
            _ = serving.await(io);
        }
        return installApp(allocator, io, environ, browser, udir_arg, url, manifest_id, origin, profile);
    }

    const argv = [_][]const u8{ browser, "--headless=new", "--remote-debugging-pipe", "--enable-devtools-pwa-handler", udir_arg, "--no-first-run", "--no-default-browser-check", "about:blank" };
    var spawned = try platform.spawnBrowserWithPipes(allocator, &argv);
    defer {
        spawned.kill();
        _ = spawned.wait() catch {};
    }
    var session = cdp.CdpSession.initPipe(allocator, spawned.read_fd, spawned.write_fd);
    defer session.close();
    try pwa.uninstall(&session, manifest_id);
    log_mod.logger.info("uninstalled {s}", .{manifest_id});
}

fn serveThread(srv: *server_mod.HTTPServer) void {
    srv.run() catch |err| log_mod.logger.err("install-pwa server: {any}", .{err});
}

fn installApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    browser: []const u8,
    udir_arg: []const u8,
    url: []const u8,
    manifest_id: []const u8,
    origin: []const u8,
    profile: []const u8,
) !void {
    const argv = [_][]const u8{ browser, "--headless=new", "--remote-debugging-pipe", "--enable-devtools-pwa-handler", udir_arg, "--no-first-run", "--no-default-browser-check", "--disable-features=OutdatedBuildDetector", url };
    var spawned = try platform.spawnBrowserWithPipes(allocator, &argv);
    defer {
        spawned.kill();
        _ = spawned.wait() catch {};
    }
    var session = cdp.CdpSession.initPipe(allocator, spawned.read_fd, spawned.write_fd);
    defer session.close();

    const page = try waitForPage(allocator, &session, origin);
    defer allocator.free(page);

    // The page registers the service worker; "ready" resolves only once its install step
    // (the precache) has finished and the worker is active.
    const eval = try session.send(cdp.EvaluateParams, EvaluateResult, "Runtime.evaluate", page, .{
        .expression = page_ready_js,
        .awaitPromise = true,
        .returnByValue = true,
    });
    defer eval.deinit();
    const state = if (eval.value.result) |r| r.result.value orelse "" else "";
    if (!std.mem.eql(u8, state, "ready")) {
        log_mod.logger.err("service worker did not become ready (state: '{s}')", .{state});
        return error.ServiceWorkerNotReady;
    }

    // A profile that already has this origin's app keeps its id; PWA.install updates it in place.
    const known = try pwa.findInstalledAppId(allocator, io, profile, manifest_id);
    const before = try pwa.listAppDirs(allocator, io, profile);

    var installed = false;
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        pwa.install(&session, manifest_id, url) catch |err| {
            log_mod.logger.warn("PWA.install attempt {d} failed: {any}", .{ attempt + 1, err });
            time_mod.sleepMs(350);
            continue;
        };
        installed = true;
        break;
    }
    if (!installed) return error.InstallFailed;
    pwa.changeAppUserSettings(&session, manifest_id, .standalone, null) catch |err| {
        log_mod.logger.warn("could not set standalone display: {any}", .{err});
    };

    const app_id = known orelse blk: {
        const new_id = (try pwa.awaitNewAppId(allocator, io, profile, before)) orelse return error.AppIdNotFound;
        try pwa.recordAppId(allocator, io, profile, manifest_id, new_id);
        break :blk new_id;
    };

    try removeChromiumDesktopEntries(allocator, io, environ, app_id);
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(allocator, "{s}\n", .{app_id}));
}

/// Attaches to the first page under `origin` and returns its session id (owned by caller).
fn waitForPage(allocator: std.mem.Allocator, session: *cdp.CdpSession, origin: []const u8) ![]u8 {
    var attempt: usize = 0;
    while (attempt < 150) : (attempt += 1) {
        const targets = try session.send(cdp.EmptyParams, cdp.GetTargetsResult, "Target.getTargets", null, cdp.EmptyParams{});
        defer targets.deinit();
        if (targets.value.result) |r| {
            for (r.targetInfos) |t| {
                if (!std.mem.eql(u8, t.type, "page") or !std.mem.startsWith(u8, t.url, origin)) continue;
                const attached = try session.send(cdp.AttachToTargetParams, cdp.AttachToTargetResult, "Target.attachToTarget", null, .{
                    .targetId = t.targetId,
                    .flatten = true,
                });
                defer attached.deinit();
                if (attached.value.result) |a| {
                    const sid = try allocator.dupe(u8, a.sessionId);
                    if (try pageIsOrigin(allocator, session, sid, origin)) return sid;
                    allocator.free(sid);
                }
            }
        }
        time_mod.sleepMs(200);
    }
    return error.NoPageTarget;
}

/// The attached target starts as about:blank and is replaced by the app page; only evaluate
/// once the document really is the app (its service worker API exists only on that origin).
fn pageIsOrigin(allocator: std.mem.Allocator, session: *cdp.CdpSession, sid: []const u8, origin: []const u8) !bool {
    const expr = try std.fmt.allocPrint(allocator, "(location.href.startsWith('{s}/') && document.readyState !== 'loading' && 'serviceWorker' in navigator) ? 'yes' : 'no'", .{origin});
    const r = try session.send(cdp.EvaluateParams, EvaluateResult, "Runtime.evaluate", sid, .{ .expression = expr, .returnByValue = true });
    defer r.deinit();
    const v = if (r.value.result) |x| x.result.value orelse "" else "";
    return std.mem.eql(u8, v, "yes");
}

/// Deletes the desktop entries Chromium wrote for `app_id` (ours replaces them). Waits briefly,
/// because Chromium writes them asynchronously; it is not an error if none appear.
fn removeChromiumDesktopEntries(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, app_id: []const u8) !void {
    const apps_dir = if (environ.get("XDG_DATA_HOME")) |x|
        try std.fmt.allocPrint(allocator, "{s}/applications", .{x})
    else if (environ.get("HOME")) |h|
        try std.fmt.allocPrint(allocator, "{s}/.local/share/applications", .{h})
    else
        return;
    const needle = try std.fmt.allocPrint(allocator, "--app-id={s}", .{app_id});

    var round: usize = 0;
    while (round < 25) : (round += 1) {
        var removed: usize = 0;
        if (std.Io.Dir.openDirAbsolute(io, apps_dir, .{ .iterate = true })) |dir_const| {
            var dir = dir_const;
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".desktop")) continue;
                const text = dir.readFileAlloc(io, entry.name, allocator, .limited(64 * 1024)) catch continue;
                if (std.mem.indexOf(u8, text, needle) == null) continue;
                try dir.deleteFile(io, entry.name);
                log_mod.logger.info("removed Chromium desktop entry {s}", .{entry.name});
                removed += 1;
            }
        } else |_| {}
        if (removed > 0) return;
        time_mod.sleepMs(200);
    }
}

fn usage(msg: []const u8) error{UsageError} {
    log_mod.logger.err("install-pwa: {s}", .{msg});
    return error.UsageError;
}
