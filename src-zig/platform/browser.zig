//! Browser discovery: where Chromium-family browsers live on each OS
//! (Linux/BSD: well-known bin dirs + $PATH, macOS: /Applications bundles,
//! Windows: Program Files / LocalAppData). Pure path probing, no syscalls.

const std = @import("std");
const builtin = @import("builtin");

pub const BrowserEngine = enum { auto, chrome };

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
        .auto, .chrome => if (try findChrome(allocator, io, environ)) |p| return .{ .path = p, .engine = .chrome } else return null,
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
