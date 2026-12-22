//! Browser discovery: where Chromium-family browsers and Firefox live on each
//! OS (Linux/BSD: well-known bin dirs + $PATH, macOS: /Applications bundles,
//! Windows: Program Files / LocalAppData). Pure path probing, no syscalls.

const std = @import("std");
const builtin = @import("builtin");

pub const BrowserEngine = enum { auto, chrome, firefox };

pub const BrowserInfo = struct {
    path: []const u8,
    engine: BrowserEngine,
};

pub fn findBrowser(
    allocator: std.mem.Allocator,
    io: std.Io,
    pref: BrowserEngine,
    environ: *const std.process.Environ.Map,
) !?BrowserInfo {
    switch (pref) {
        .chrome => if (try findChrome(allocator, io, environ)) |p| return .{ .path = p, .engine = .chrome } else return null,
        .firefox => if (try findFirefox(allocator, io, environ)) |p| return .{ .path = p, .engine = .firefox } else return null,
        .auto => {
            if (try findChrome(allocator, io, environ)) |p| return .{ .path = p, .engine = .chrome };
            if (try findFirefox(allocator, io, environ)) |p| return .{ .path = p, .engine = .firefox };
            return null;
        },
    }
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn findChrome(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    if (builtin.os.tag == .windows) return findChromeWindows(allocator, io, environ);
    if (builtin.os.tag == .macos) return findChromeMac(allocator, io);
    return findChromeLinux(allocator, io, environ);
}

fn findFirefox(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    if (builtin.os.tag == .windows) return findFirefoxWindows(allocator, io, environ);
    if (builtin.os.tag == .macos) return findFirefoxMac(allocator, io);
    return findFirefoxLinux(allocator, io, environ);
}

fn findChromeWindows(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    const rel_paths = [_][]const u8{
        "Google\\Chrome\\Application\\chrome.exe",
        "Microsoft\\Edge\\Application\\msedge.exe",
        "BraveSoftware\\Brave-Browser\\Application\\brave.exe",
    };
    const roots = [_]?[]const u8{
        environ.get("ProgramFiles"),
        environ.get("ProgramFiles(x86)"),
        environ.get("LocalAppData"),
        environ.get("APPDATA"),
    };
    for (roots) |maybe_root| {
        const root = maybe_root orelse continue;
        for (rel_paths) |rel| {
            const full = try std.fs.path.join(allocator, &[_][]const u8{ root, rel });
            defer allocator.free(full);
            if (exists(io, full)) return try allocator.dupe(u8, full);
        }
    }
    return null;
}

fn findFirefoxWindows(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    const rel_paths = [_][]const u8{"Mozilla Firefox\\firefox.exe"};
    const roots = [_]?[]const u8{
        environ.get("ProgramFiles"),
        environ.get("ProgramFiles(x86)"),
        environ.get("LocalAppData"),
    };
    for (roots) |maybe_root| {
        const root = maybe_root orelse continue;
        for (rel_paths) |rel| {
            const full = try std.fs.path.join(allocator, &[_][]const u8{ root, rel });
            defer allocator.free(full);
            if (exists(io, full)) return try allocator.dupe(u8, full);
        }
    }
    return null;
}

fn findChromeMac(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    _ = allocator;
    const paths = [_][]const u8{
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    };
    for (paths) |p| if (exists(io, p)) return p;
    return null;
}

fn findFirefoxMac(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    _ = allocator;
    const paths = [_][]const u8{
        "/Applications/Firefox.app/Contents/MacOS/firefox",
        "/Applications/Firefox ESR.app/Contents/MacOS/firefox",
    };
    for (paths) |p| if (exists(io, p)) return p;
    return null;
}

fn findChromeLinux(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    const binaries = [_][]const u8{ "google-chrome", "microsoft-edge", "brave-browser", "chromium", "chromium-browser", "google-chrome-stable" };
    const search_paths = [_][]const u8{ "/usr/bin/", "/usr/local/bin/", "/snap/bin/", "/var/lib/flatpak/exports/bin/", "/opt/google/chrome/" };
    for (binaries) |b| {
        for (search_paths) |p| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}{s}", .{ p, b }) catch continue;
            if (exists(io, full)) return try allocator.dupe(u8, full);
        }
    }
    if (environ.get("PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            for (binaries) |bin| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, bin }) catch continue;
                if (exists(io, full)) return try allocator.dupe(u8, full);
            }
        }
    }
    return null;
}

fn findFirefoxLinux(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    const binaries = [_][]const u8{ "firefox", "firefox-esr" };
    const search_paths = [_][]const u8{ "/usr/bin/", "/usr/local/bin/", "/snap/bin/" };
    for (binaries) |b| {
        for (search_paths) |p| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}{s}", .{ p, b }) catch continue;
            if (exists(io, full)) return try allocator.dupe(u8, full);
        }
    }
    if (environ.get("PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            for (binaries) |bin| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, bin }) catch continue;
                if (exists(io, full)) return try allocator.dupe(u8, full);
            }
        }
    }
    return null;
}

pub fn resolveFirefoxProfileDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    user_data_dir: []const u8,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (builtin.os.tag != .linux) return try allocator.dupe(u8, user_data_dir);
    const home = environ.get("HOME") orelse return try allocator.dupe(u8, user_data_dir);
    var snap_buf: [std.fs.max_path_bytes]u8 = undefined;
    const snap_root = std.fmt.bufPrint(&snap_buf, "{s}/snap/firefox", .{home}) catch return try allocator.dupe(u8, user_data_dir);
    std.Io.Dir.accessAbsolute(io, snap_root, .{}) catch return try allocator.dupe(u8, user_data_dir);
    const base = std.fs.path.basename(std.mem.trimEnd(u8, user_data_dir, "/\\"));
    return try std.fmt.allocPrint(allocator, "{s}/common/.mozilla/firefox/aerogel-{s}", .{ snap_root, base });
}
