//! Browser discovery: where Chromium-family browsers live on each OS
//! (Linux/BSD: well-known bin dirs + $PATH, macOS: /Applications bundles,
//! Windows: Program Files / LocalAppData). Pure path probing, no syscalls.

const std = @import("std");
const builtin = @import("builtin");
const findProgram = @import("process.zig").findProgram;

/// Path of an installed Chromium-family browser, or null. Allocated from
/// `allocator` except on macOS (static).
pub fn findBrowser(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    if (builtin.os.tag == .windows) return findChromeWindows(allocator, io, environ);
    if (builtin.os.tag == .macos) return findChromeMac(io);
    return findChromeLinux(allocator, io, environ);
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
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

fn findChromeMac(io: std.Io) ?[]const u8 {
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
    const usual = "/usr/bin:/usr/local/bin:/snap/bin:/var/lib/flatpak/exports/bin:/opt/google/chrome";
    for ([_]?[]const u8{ usual, environ.get("PATH") }) |path| {
        for (binaries) |name| {
            return findProgram(allocator, io, path, name) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
        }
    }
    return null;
}
