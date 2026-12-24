const std = @import("std");
const cdp = @import("cdp.zig");
const CdpSession = cdp.CdpSession;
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
// (`server/bridge_http_server.zig`) so the manifest is host-controlled;
// this module provides the CDP side to install that manifest as a PWA
// instead of the current shortcut-wrap hack (`installer.zig:7`).

pub const DisplayMode = enum {
    standalone,
    browser,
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

pub const ChangeAppUserSettingsParams = struct {
    manifestId: []const u8,
    displayMode: ?DisplayMode = null,
    linkCapturing: ?bool = null,
};

/// The manifestId (an absolute URL) of the app served at `origin`, whose
/// manifest has `start_url: "/"`. Chromium shows it as "Computed App Id" in
/// DevTools > Application > Manifest. See
/// https://developer.chrome.com/docs/capabilities/pwa-manifest-id
pub fn manifestIdFor(allocator: std.mem.Allocator, origin: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/", .{std.mem.trimEnd(u8, origin, "/")});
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

/// Names of the app directories Chromium has in this profile right now.
///
/// Chromium's app id can be computed (`appIdFromManifestId`), but that hash is a Chromium
/// internal, so installs also learn the id: the app directory Chromium creates under "Manifest
/// Resources" is the new one. Learned ids are recorded per manifest id in `aerogel-web-apps.tsv`
/// inside the profile, as a fallback in case the hash ever changes.
pub fn listAppDirs(allocator: std.mem.Allocator, io: std.Io, profile_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const path = try std.fmt.allocPrint(allocator, "{s}/Default/Web Applications/Manifest Resources", .{profile_dir});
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

pub const app_map_file = "aerogel-web-apps.tsv";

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
        return if (isAppInstalled(io, profile_dir, app_id)) app_id else null;
    }
    return null;
}
