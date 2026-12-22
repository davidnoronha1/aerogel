const std = @import("std");
const cdp = @import("cdp.zig");
const CdpSession = cdp.CdpSession;
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const platform = @import("../platform/platform.zig");

// ============================================================
// PWA domain — Chrome DevTools Protocol (experimental)
// https://chromedevtools.github.io/devtools-protocol/tot/PWA/
// ============================================================
//
// This module wraps the browser-scoped `PWA.*` CDP domain that lets a
// host install/launch/uninstall a page as a Progressive Web App with a
// manifest the host controls (custom icon, name, display, titlebar).
//
// All `PWA.*` methods are browser-scoped: they must be sent with
// `sessionId = null` on the browser-level CDP session (not the page
// flat session).  The domain is Chromium-only and gated behind
// `--enable-devtools-pwa-handler` + pipe or browser CDP session.
//
// Aerogel's file server already rewrites `manifest.json` start_url/scope
// (`server/http_server.zig`) so the manifest is host-controlled;
// this module provides the CDP side to install that manifest as a PWA
// instead of the current shortcut-wrap hack (`installer.zig:7`).

pub const DisplayMode = enum {
    standalone,
    browser,

    pub fn toString(self: DisplayMode) []const u8 {
        return switch (self) {
            .standalone => "standalone",
            .browser => "browser",
        };
    }
};

// ---- Params / Results (match PWA.pdl) ----

pub const InstallParams = struct {
    manifestId: []const u8,
    installUrlOrBundleUrl: ?[]const u8 = null,
};

pub const UninstallParams = struct {
    manifestId: []const u8,
};

pub const LaunchParams = struct {
    manifestId: []const u8,
    url: ?[]const u8 = null,
};

pub const LaunchResult = struct {
    targetId: []const u8 = "",
};

pub const LaunchFilesResult = struct {
    targetIds: []const []const u8 = &[_][]const u8{},
};

pub const ChangeAppUserSettingsParams = struct {
    manifestId: []const u8,
    displayMode: ?DisplayMode = null,
    linkCapturing: ?bool = null,
};

pub const OpenCurrentPageParams = struct {
    manifestId: []const u8,
};

pub const LaunchFilesParams = struct {
    manifestId: []const u8,
    files: []const []const u8,
};

pub const FileHandlerAccept = struct {
    mediaType: []const u8 = "",
    fileExtensions: []const []const u8 = &[_][]const u8{},
};

pub const FileHandler = struct {
    action: []const u8 = "",
    accepts: []FileHandlerAccept = &[_]FileHandlerAccept{},
    displayName: []const u8 = "",
};

pub const GetOsAppStateResult = struct {
    badgeCount: i32 = 0,
    fileHandlers: []FileHandler = &[_]FileHandler{},
};

// ============================================================
// Helpers — manifestId derivation
// ============================================================
//
// Spec: https://developer.chrome.com/docs/capabilities/pwa-manifest-id
// manifestId is an absolute URL.  If the manifest has an `id` field,
// resolve it against the manifest/origin; otherwise fall back to
// `start_url`.  Chromium's "Computed App Id" in DevTools > Application
// > Manifest shows the canonical value.
//
// For aerogel the origin is always `http://localhost:{port}` and the
// manifest is served from `origin/manifest.json`, so resolution is
// simple: absolute URLs pass through, relative ids are joined to origin.

/// Resolve a single raw id/start_url to absolute manifestId.
pub fn resolveManifestId(
    allocator: std.mem.Allocator,
    origin: []const u8,
    raw: []const u8,
) ![]u8 {
    // Already absolute (has scheme)
    if (std.mem.indexOf(u8, raw, "://") != null) {
        // Rewrite legacy http://localhost:8080 placeholder that
        // http_server.zig already rewrites it for the served manifest.
        if (std.mem.startsWith(u8, raw, "http://localhost:8080")) {
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ origin, raw["http://localhost:8080".len..] });
        }
        return try allocator.dupe(u8, raw);
    }
    // Relative: join to origin
    const trimmed_origin = std.mem.trimEnd(u8, origin, "/");
    if (raw.len == 0) return try allocator.dupe(u8, trimmed_origin);
    if (raw[0] == '/') {
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ trimmed_origin, raw });
    }
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed_origin, raw });
}

// ============================================================
// CDP calls — all browser-scoped (sessionId = null)
// ============================================================

pub fn install(session: *CdpSession, manifest_id: []const u8, install_url: ?[]const u8) !void {
    const params = InstallParams{
        .manifestId = manifest_id,
        .installUrlOrBundleUrl = install_url,
    };
    const resp = try session.send(InstallParams, cdp.EmptyResult, "PWA.install", null, params);
    defer resp.deinit();
}

pub fn uninstall(session: *CdpSession, manifest_id: []const u8) !void {
    const params = UninstallParams{ .manifestId = manifest_id };
    const resp = try session.send(UninstallParams, cdp.EmptyResult, "PWA.uninstall", null, params);
    defer resp.deinit();
}

pub fn launch(session: *CdpSession, allocator: std.mem.Allocator, manifest_id: []const u8, url: ?[]const u8) ![]u8 {
    const params = LaunchParams{ .manifestId = manifest_id, .url = url };
    const resp = try session.send(LaunchParams, LaunchResult, "PWA.launch", null, params);
    defer resp.deinit();
    const target = if (resp.value.result) |r| r.targetId else "";
    return try allocator.dupe(u8, target);
}

pub fn changeAppUserSettings(
    session: *CdpSession,
    manifest_id: []const u8,
    display_mode: ?DisplayMode,
    link_capturing: ?bool,
) !void {
    const params = ChangeAppUserSettingsParams{
        .manifestId = manifest_id,
        .displayMode = display_mode,
        .linkCapturing = link_capturing,
    };
    const resp = try session.send(ChangeAppUserSettingsParams, cdp.EmptyResult, "PWA.changeAppUserSettings", null, params);
    defer resp.deinit();
}

pub fn getOsAppState(session: *CdpSession, manifest_id: []const u8) !std.json.Parsed(cdp.CdpResponse(GetOsAppStateResult)) {
    const params = UninstallParams{ .manifestId = manifest_id };
    return try session.send(UninstallParams, GetOsAppStateResult, "PWA.getOsAppState", null, params);
}

pub fn openCurrentPageInApp(session: *CdpSession, manifest_id: []const u8) !void {
    const params = OpenCurrentPageParams{ .manifestId = manifest_id };
    const resp = try session.send(OpenCurrentPageParams, cdp.EmptyResult, "PWA.openCurrentPageInApp", null, params);
    defer resp.deinit();
}

/// Compute Chromium's 32-character installed app ID from a normalized manifest ID
/// (equivalent to `GenerateAppIdFromManifestId`: strip any `#fragment`, take
/// double SHA-256, and map the first 16 bytes' nibbles `0..15` to `'a'..'p'`).
pub fn appIdFromManifestId(manifest_id: []const u8) [32]u8 {
    const trimmed = if (std.mem.indexOfScalar(u8, manifest_id, '#')) |hash_idx|
        manifest_id[0..hash_idx]
    else
        manifest_id;

    var inner: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(trimmed, &inner, .{});
    var outer: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&inner, &outer, .{});

    var out: [32]u8 = undefined;
    for (outer[0..16], 0..) |b, i| {
        out[i * 2] = 'a' + (b >> 4);
        out[i * 2 + 1] = 'a' + (b & 0x0f);
    }
    return out;
}

/// Return true if Chromium's profile contains an installed app directory for `app_id`
/// (`<profile_dir>/Default/Web Applications/Manifest Resources/<app_id>`).
pub fn isAppInstalled(io: std.Io, profile_dir: []const u8, app_id: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/Default/Web Applications/Manifest Resources/{s}", .{ profile_dir, app_id }) catch return false;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

/// Format the window-system identity Chromium assigns to an installed standalone PWA window.
pub fn formatWindowIdentity(allocator: std.mem.Allocator, app_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "chrome-{s}-Default", .{app_id});
}

/// The manifest id a page URL installs under: its origin plus "/" (what our installs use).
pub fn manifestIdForUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    const parsed = std.Uri.parse(url) catch return error.InvalidUrl;
    const host = if (parsed.host) |h| h.percent_encoded else return error.InvalidUrl;
    if (parsed.port) |p| return std.fmt.allocPrint(allocator, "{s}://{s}:{d}/", .{ parsed.scheme, host, p });
    return std.fmt.allocPrint(allocator, "{s}://{s}/", .{ parsed.scheme, host });
}

/// Chromium's app id can be computed (`appIdFromManifestId`), but that hash is a Chromium
/// internal, so installs also learn the id: the app directory Chromium creates under "Manifest
/// Resources" is the new one. Learned ids are recorded per manifest id in `aerogel-web-apps.tsv`
/// inside the profile, as a fallback in case the hash ever changes.
fn manifestResourcesPath(allocator: std.mem.Allocator, profile_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/Default/Web Applications/Manifest Resources", .{profile_dir});
}

/// Names of the app directories Chromium has in this profile right now.
pub fn listAppDirs(allocator: std.mem.Allocator, io: std.Io, profile_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const path = try manifestResourcesPath(allocator, profile_dir);
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try out.append(allocator, try allocator.dupe(u8, entry.name));
    }
    return out.items;
}

/// Waits (up to about 5 s) for an app directory that is not in `before`, the one our install made.
pub fn awaitNewAppId(allocator: std.mem.Allocator, io: std.Io, profile_dir: []const u8, before: []const []const u8) !?[]const u8 {
    var attempt: usize = 0;
    while (attempt < 25) : (attempt += 1) {
        for (try listAppDirs(allocator, io, profile_dir)) |name| {
            if (!containsName(before, name)) return name;
        }
        time_mod.sleepMs(200);
    }
    return null;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const app_map_file = "aerogel-web-apps.tsv";

/// Records `manifest_id` -> `app_id` in the profile (replacing any earlier record for it).
pub fn recordAppId(allocator: std.mem.Allocator, io: std.Io, profile_dir: []const u8, manifest_id: []const u8, app_id: []const u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ profile_dir, app_map_file });
    const old = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch "";
    var out: std.Io.Writer.Allocating = .init(allocator);
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, manifest_id) and line.len > manifest_id.len and line[manifest_id.len] == '\t') continue;
        try out.writer.print("{s}\n", .{line});
    }
    try out.writer.print("{s}\t{s}\n", .{ manifest_id, app_id });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

/// The app id for `manifest_id` if Chromium has that app in this profile: the computed id when
/// its directory exists, otherwise the recorded one.
pub fn findInstalledAppId(allocator: std.mem.Allocator, io: std.Io, profile_dir: []const u8, manifest_id: []const u8) !?[]const u8 {
    const computed = appIdFromManifestId(manifest_id);
    if (isAppInstalled(io, profile_dir, &computed)) return try allocator.dupe(u8, &computed);

    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ profile_dir, app_map_file });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        if (!std.mem.eql(u8, line[0..tab], manifest_id)) continue;
        const app_id = line[tab + 1 ..];
        const res = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ try manifestResourcesPath(allocator, profile_dir), app_id });
        var dir = std.Io.Dir.openDirAbsolute(io, res, .{}) catch return null;
        dir.close(io);
        return app_id;
    }
    return null;
}

/// Perform a silent headless installation of the PWA in Chromium's profile, returning the registered App ID.
/// Deliberately runs the browser directly without `AEROGEL_BROWSER_WRAPPER`: this short-lived
/// `--headless=new` run creates no visible window, writes manifest state to disk, and exits.
pub fn performHeadlessInstall(
    allocator: std.mem.Allocator,
    io: std.Io,
    browser_path: []const u8,
    profile_dir: []const u8,
    url: []const u8,
) ![]const u8 {
    log_mod.logger.info("Performing silent headless PWA installation for {s}", .{url});

    const udir_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile_dir});
    defer allocator.free(udir_arg);

    const argv = [_][]const u8{
        browser_path,
        "--headless=new",
        "--remote-debugging-pipe",
        "--enable-devtools-pwa-handler",
        udir_arg,
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-features=OutdatedBuildDetector",
        url,
    };

    var spawned = try platform.spawnBrowserWithPipes(allocator, &argv);
    defer {
        spawned.kill();
        _ = spawned.wait() catch {};
    }

    var session = cdp.CdpSession.initPipe(allocator, spawned.read_fd, spawned.write_fd);
    defer session.close();

    // Derive manifestId and installUrl
    const origin = blk: {
        const parsed = std.Uri.parse(url) catch return error.InvalidUrl;
        const scheme = parsed.scheme;
        const host = if (parsed.host) |h| h.percent_encoded else return error.InvalidUrl;
        const port = parsed.port;
        var buf: [256]u8 = undefined;
        const origin_slice = if (port) |p|
            std.fmt.bufPrint(&buf, "{s}://{s}:{d}", .{ scheme, host, p }) catch return error.BufferTooSmall
        else
            std.fmt.bufPrint(&buf, "{s}://{s}", .{ scheme, host }) catch return error.BufferTooSmall;
        break :blk try allocator.dupe(u8, origin_slice);
    };
    defer allocator.free(origin);

    const manifest_id = try resolveManifestId(allocator, origin, "/");
    defer allocator.free(manifest_id);

    const install_url = try std.fmt.allocPrint(allocator, "{s}/", .{std.mem.trimEnd(u8, origin, "/")});
    defer allocator.free(install_url);

    // Wait for page to load manifest
    time_mod.sleepMs(600);

    const before = try listAppDirs(allocator, io, profile_dir);
    var installed = false;
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        install(&session, manifest_id, install_url) catch |err| {
            log_mod.logger.warn("Headless PWA install attempt {d} failed: {any}", .{ attempt + 1, err });
            time_mod.sleepMs(350);
            continue;
        };
        installed = true;
        log_mod.logger.info("Headless PWA install: succeeded on attempt {d}", .{attempt + 1});
        break;
    }

    if (!installed) return error.PwaInstallFailed;

    // Set standalone display mode
    changeAppUserSettings(&session, manifest_id, .standalone, null) catch {};

    // Wait a brief moment for Chromium to write Manifest Resources to disk
    time_mod.sleepMs(300);

    spawned.kill();
    _ = spawned.wait() catch {};

    // The app directory that appeared during this install is the app's id.
    if (try awaitNewAppId(allocator, io, profile_dir, before)) |app_id| {
        try recordAppId(allocator, io, profile_dir, manifest_id, app_id);
        log_mod.logger.info("PWA installed successfully with App ID: {s}", .{app_id});
        return app_id;
    }

    return error.AppIdNotFound;
}

// ============================================================
// Manifest generation — host-controlled PWA identity
// ============================================================

pub const PwaManifestOptions = struct {
    name: []const u8 = "Aerogel App",
    short_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    id: ?[]const u8 = null, // e.g. "/" or "/?homescreen=1"
    start_url: []const u8 = "/",
    scope: ?[]const u8 = null,
    display: []const u8 = "standalone",
    orientation: ?[]const u8 = null,
    background_color: []const u8 = "#ffffff",
    theme_color: []const u8 = "#0d6efd",
    icons: ?[]const u8 = null, // raw JSON fragments if custom
};

/// Generate a minimal valid Web App Manifest JSON with the given options.
/// Returned slice owned by caller; origin is substituted into start_url/scope/id if they
/// contain the placeholder `http://localhost:8080`.
pub fn generateManifest(allocator: std.mem.Allocator, origin: []const u8, opts: PwaManifestOptions) ![]u8 {
    // Resolve start_url/scope/id against origin for absolute manifest
    const resolved_start = try resolveManifestId(allocator, origin, opts.start_url);
    defer allocator.free(resolved_start);
    const resolved_scope = if (opts.scope) |s| try resolveManifestId(allocator, origin, s) else null;
    defer if (resolved_scope) |v| allocator.free(v);
    const resolved_id = if (opts.id) |i| try resolveManifestId(allocator, origin, i) else null;
    defer if (resolved_id) |v| allocator.free(v);

    var buf = std.array_list.Managed(u8).init(allocator);
    defer buf.deinit();

    try buf.appendSlice("{\n");
    if (resolved_id) |id| {
        try buf.appendSlice("  \"id\": \"");
        try appendJsonEscaped(&buf, id);
        try buf.appendSlice("\",\n");
    }
    try buf.appendSlice("  \"name\": \"");
    try appendJsonEscaped(&buf, opts.name);
    try buf.appendSlice("\",\n");
    const short = opts.short_name orelse opts.name;
    try buf.appendSlice("  \"short_name\": \"");
    try appendJsonEscaped(&buf, short);
    try buf.appendSlice("\",\n");
    if (opts.description) |d| {
        try buf.appendSlice("  \"description\": \"");
        try appendJsonEscaped(&buf, d);
        try buf.appendSlice("\",\n");
    }
    try buf.appendSlice("  \"start_url\": \"");
    try appendJsonEscaped(&buf, resolved_start);
    try buf.appendSlice("\",\n");
    const scope_val = resolved_scope orelse resolved_start;
    try buf.appendSlice("  \"scope\": \"");
    try appendJsonEscaped(&buf, scope_val);
    try buf.appendSlice("\",\n");
    try buf.appendSlice("  \"display\": \"");
    try appendJsonEscaped(&buf, opts.display);
    try buf.appendSlice("\",\n");
    if (opts.orientation) |o| {
        try buf.appendSlice("  \"orientation\": \"");
        try appendJsonEscaped(&buf, o);
        try buf.appendSlice("\",\n");
    }
    try buf.appendSlice("  \"background_color\": \"");
    try appendJsonEscaped(&buf, opts.background_color);
    try buf.appendSlice("\",\n");
    try buf.appendSlice("  \"theme_color\": \"");
    try appendJsonEscaped(&buf, opts.theme_color);
    try buf.appendSlice("\"");
    // icons
    if (opts.icons) |ic| {
        try buf.appendSlice(",\n  \"icons\": ");
        try buf.appendSlice(ic);
        try buf.appendSlice("\n");
    } else {
        // default minimal icon — host should override with real asset
        try buf.appendSlice(",\n  \"icons\": [{\"src\": \"/icon.svg\", \"sizes\": \"any\", \"type\": \"image/svg+xml\"}]\n");
    }
    try buf.appendSlice("}\n");
    return try buf.toOwnedSlice();
}

fn appendJsonEscaped(buf: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice("\\\""),
            '\\' => try buf.appendSlice("\\\\"),
            '\n' => try buf.appendSlice("\\n"),
            '\r' => try buf.appendSlice("\\r"),
            '\t' => try buf.appendSlice("\\t"),
            else => try buf.append(c),
        }
    }
}

// ============================================================
// Tests — pwa_test
// ============================================================

test "pwa: appIdFromManifestId produces 32 a-p chars and strips fragment" {
    const a = appIdFromManifestId("http://my-app.localhost:20000/");
    const b = appIdFromManifestId("http://my-app.localhost:20000/#frag");
    const c = appIdFromManifestId("http://other-app.localhost:20000/");

    try std.testing.expectEqual(@as(usize, 32), a.len);
    for (a) |ch| {
        try std.testing.expect(ch >= 'a' and ch <= 'p');
    }
    try std.testing.expectEqualStrings(&a, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &c));

    // Independently check the double SHA-256 nibble mapping for a known input.
    var inner: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("http://my-app.localhost:20000/", &inner, .{});
    var outer: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&inner, &outer, .{});
    try std.testing.expectEqual(@as(u8, 'a' + (outer[0] >> 4)), a[0]);
    try std.testing.expectEqual(@as(u8, 'a' + (outer[0] & 0x0f)), a[1]);
}

test "pwa: isAppInstalled checks Manifest Resources for exact app id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const app_id = appIdFromManifestId("http://my-app.localhost:20000/");
    const other_id = appIdFromManifestId("http://other-app.localhost:20000/");
    const profile_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(profile_abs);

    try std.testing.expect(!isAppInstalled(io, profile_abs, &app_id));

    const rel_dir = try std.fmt.allocPrint(alloc, "Default/Web Applications/Manifest Resources/{s}", .{&app_id});
    defer alloc.free(rel_dir);
    try tmp.dir.createDirPath(io, rel_dir);

    try std.testing.expect(isAppInstalled(io, profile_abs, &app_id));
    try std.testing.expect(!isAppInstalled(io, profile_abs, &other_id));

    const win_id = try formatWindowIdentity(alloc, &app_id);
    defer alloc.free(win_id);
    const expected = try std.fmt.allocPrint(alloc, "chrome-{s}-Default", .{&app_id});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, win_id);
}

test "pwa: manifestId from explicit absolute id" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:5183", "http://localhost:5183/?homescreen=1");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:5183/?homescreen=1", id);
}

test "pwa: manifestId absolute localhost:8080 rewritten to origin" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:9000", "http://localhost:8080/app");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:9000/app", id);
}

test "pwa: manifestId relative with leading slash" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:5183", "/myapp");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:5183/myapp", id);
}

test "pwa: manifestId relative without leading slash" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:5183", "myapp");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:5183/myapp", id);
}

test "pwa: manifestId fallback start_url relative" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:8080", "/");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:8080/", id);
}

test "pwa: resolveManifestId empty raw returns origin" {
    const alloc = std.testing.allocator;
    const id = try resolveManifestId(alloc, "http://localhost:5183", "");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:5183", id);
}

test "pwa: InstallParams serialization omits optional null" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(InstallParams){
        .id = 1,
        .method = "PWA.install",
        .params = .{ .manifestId = "http://localhost:5183/" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.install") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "manifestId") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "http://localhost:5183/") != null);
    // optional installUrlOrBundleUrl should be omitted
    try std.testing.expect(std.mem.indexOf(u8, json, "installUrlOrBundleUrl") == null);
}

test "pwa: InstallParams serialization with installUrl" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(InstallParams){
        .id = 2,
        .method = "PWA.install",
        .params = .{
            .manifestId = "http://localhost:5183/",
            .installUrlOrBundleUrl = "http://localhost:5183/",
        },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "installUrlOrBundleUrl") != null);
}

test "pwa: ChangeAppUserSettingsParams displayMode serialization" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(ChangeAppUserSettingsParams){
        .id = 3,
        .method = "PWA.changeAppUserSettings",
        .params = .{
            .manifestId = "http://localhost:5183/",
            .displayMode = .standalone,
        },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "standalone") != null);
    // linkCapturing omitted
    try std.testing.expect(std.mem.indexOf(u8, json, "linkCapturing") == null);
}

test "pwa: LaunchParams serialization" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(LaunchParams){
        .id = 4,
        .method = "PWA.launch",
        .params = .{ .manifestId = "http://localhost:5183/", .url = "http://localhost:5183/settings" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.launch") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "settings") != null);
}

test "pwa: LaunchResult parsing" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"id":4,"result":{"targetId":"ABC123"}}
    ;
    const parsed = try std.json.parseFromSlice(cdp.CdpResponse(LaunchResult), alloc, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ABC123", parsed.value.result.?.targetId);
}

test "pwa: GetOsAppStateResult parsing" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"id":5,"result":{"badgeCount":3,"fileHandlers":[]}}
    ;
    const parsed = try std.json.parseFromSlice(cdp.CdpResponse(GetOsAppStateResult), alloc, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i32, 3), parsed.value.result.?.badgeCount);
}

test "pwa: DisplayMode toString" {
    try std.testing.expectEqualStrings("standalone", DisplayMode.standalone.toString());
    try std.testing.expectEqualStrings("browser", DisplayMode.browser.toString());
}

test "pwa: generateManifest minimal contains required fields" {
    const alloc = std.testing.allocator;
    const js = try generateManifest(alloc, "http://localhost:5183", .{
        .name = "My App",
        .short_name = "MyApp",
        .id = "/",
        .start_url = "/",
        .display = "standalone",
    });
    defer alloc.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"name\": \"My App\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"id\": \"http://localhost:5183/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"start_url\": \"http://localhost:5183/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"display\": \"standalone\"") != null);
    // valid JSON
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, js, .{});
    defer parsed.deinit();
}

test "pwa: generateManifest with window-controls-overlay style display_override would be added by caller but defaults still valid json" {
    const alloc = std.testing.allocator;
    const js = try generateManifest(alloc, "http://localhost:9000", .{
        .name = "Aerogel Demo",
        .description = "Demo PWA",
        .id = "/?homescreen=1",
        .start_url = "/?homescreen=1",
        .display = "standalone",
        .theme_color = "#0d6efd",
    });
    defer alloc.free(js);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, js, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.contains("icons"));
}

test "pwa: UninstallParams json" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(UninstallParams){
        .id = 6,
        .method = "PWA.uninstall",
        .params = .{ .manifestId = "http://localhost:5183/" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.uninstall") != null);
}

test "pwa: install over pipe session" {
    const alloc = std.testing.allocator;
    const pipe1 = try platform.handle.pipe();
    const pipe2 = try platform.handle.pipe();

    var sess = cdp.CdpSession.initPipe(alloc, pipe2[0], pipe1[1]);
    defer sess.close();
    defer {
        platform.handle.close(pipe1[0]);
        platform.handle.close(pipe2[1]);
    }

    const mock_resp = "{\"id\":1,\"result\":{}}\x00";
    try platform.handle.writeAll(pipe2[1], mock_resp);

    try install(&sess, "http://localhost:5190/", "http://localhost:5190/");
}

test "pwa: live browser PWA domain over pipe" {
    const alloc = std.testing.allocator;
    const browser_path = "/opt/microsoft/msedge/msedge";
    std.Io.Dir.accessAbsolute(std.testing.io, browser_path, .{ .execute = true }) catch return;

    const argv = [_][]const u8{
        browser_path,
        "--headless=new",
        "--remote-debugging-pipe",
        "--enable-devtools-pwa-handler",
        "--user-data-dir=/tmp/aerogel-test-pwa-install-live",
        "--no-first-run",
        "--no-default-browser-check",
        "about:blank",
    };

    var spawned = try platform.spawnBrowserWithPipes(alloc, &argv);
    defer {
        spawned.kill();
        _ = spawned.wait() catch {};
    }

    var sess = cdp.CdpSession.initPipe(alloc, spawned.read_fd, spawned.write_fd);
    defer sess.close();

    // Browser.getVersion to verify pipe communication
    const ver = try sess.send(cdp.EmptyParams, cdp.EmptyResult, "Browser.getVersion", null, null);
    defer ver.deinit();
    try std.testing.expect(ver.value.id != null);
}

test "pwa: findInstalledAppId is keyed by manifest id, not by the first entry" {
    // The lookup returns a slice of the map file's text, so use an arena that owns it all.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try tmp.dir.createDirPath(io, "profile/Default/Web Applications/Manifest Resources/" ++ id_a);
    try tmp.dir.createDirPath(io, "profile/Default/Web Applications/Manifest Resources/" ++ id_b);
    // The lookup needs an absolute profile dir, as Chromium's real profile path is.
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", alloc);
    defer alloc.free(profile);

    // Two origins installed in one profile: a different port is a different manifest id.
    const map = try std.fmt.allocPrint(alloc, "http://localhost:41000/\t{s}\nhttp://localhost:41001/\t{s}\n", .{ id_a, id_b });
    defer alloc.free(map);
    const map_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ profile, app_map_file });
    defer alloc.free(map_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = map_path, .data = map });

    const second = (try findInstalledAppId(alloc, io, profile, "http://localhost:41001/")).?;
    try std.testing.expectEqualStrings(id_b, second);

    const first = (try findInstalledAppId(alloc, io, profile, "http://localhost:41000/")).?;
    try std.testing.expectEqualStrings(id_a, first);

    // An origin with no entry is not installed, even though other apps are.
    try std.testing.expect((try findInstalledAppId(alloc, io, profile, "http://localhost:41002/")) == null);
}
