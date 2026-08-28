const std = @import("std");
const builtin = @import("builtin");

pub const BrowserEngine = enum { auto, chrome, firefox };
pub const ShortcutWrappedSentinel = "# aerogel-wrapped";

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

pub fn killBrowsersUsingDir(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    if (builtin.os.tag == .linux) {
        return killBrowsersLinux(allocator, io, dir);
    } else if (builtin.os.tag == .windows) {
        return killBrowsersWindows(allocator, io, dir);
    } else if (builtin.os.tag == .macos) {
        return killBrowsersMacos(allocator, io, dir);
    }
}

fn killBrowsersLinux(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    var dir_handle = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return;
    defer dir_handle.close(io);
    var it = dir_handle.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var is_num = true;
        for (entry.name) |c| if (c < '0' or c > '9') { is_num = false; break; };
        if (!is_num) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cmdline_path = std.fmt.bufPrint(&buf, "/proc/{s}/cmdline", .{entry.name}) catch continue;
        const data = std.Io.Dir.cwd().readFileAlloc(io, cmdline_path, allocator, .limited(64 * 1024)) catch continue;
        defer allocator.free(data);
        if (std.mem.find(u8, data, dir) != null) {
            _ = std.process.run(allocator, io, .{ .argv = &[_][]const u8{ "kill", "-9", entry.name } }) catch {};
        }
    }
}

fn killBrowsersWindows(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "wmic", "process", "get", "ProcessId,CommandLine", "/format:csv" },
    }) catch return;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, dir) == null) continue;
        if (std.mem.lastIndexOfScalar(u8, line, ',')) |idx| {
            const pid_str = std.mem.trim(u8, line[idx + 1 ..], " \r\t");
            if (pid_str.len > 0) {
                _ = std.process.run(allocator, io, .{ .argv = &[_][]const u8{ "taskkill", "/F", "/PID", pid_str } }) catch {};
            }
        }
    }
}

fn killBrowsersMacos(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "ps", "-A", "-o", "pid=,args=" },
    }) catch return;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, dir) == null) continue;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        var it = std.mem.splitScalar(u8, trimmed, ' ');
        const pid_str = it.first();
        if (pid_str.len > 0) {
            _ = std.process.run(allocator, io, .{ .argv = &[_][]const u8{ "kill", "-9", pid_str } }) catch {};
        }
    }
}

pub fn getShortcutFolder(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (builtin.os.tag == .windows) {
        if (environ.get("APPDATA")) |appdata| {
            return try std.fs.path.join(allocator, &[_][]const u8{ appdata, "Microsoft", "Windows", "Start Menu", "Programs" });
        }
        if (environ.get("USERPROFILE")) |home| {
            return try std.fs.path.join(allocator, &[_][]const u8{ home, "AppData", "Roaming", "Microsoft", "Windows", "Start Menu", "Programs" });
        }
        return try allocator.dupe(u8, ".");
    }
    if (builtin.os.tag == .macos) {
        const home = environ.get("HOME") orelse "/tmp";
        return try std.fs.path.join(allocator, &[_][]const u8{ home, "Applications" });
    }
    if (environ.get("XDG_DATA_HOME")) |v| {
        return try std.fs.path.join(allocator, &[_][]const u8{ v, "applications" });
    }
    const home = environ.get("HOME") orelse "/tmp";
    return try std.fs.path.join(allocator, &[_][]const u8{ home, ".local", "share", "applications" });
}

pub fn findShortcutsByContent(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    substring: []const u8,
) ![][]const u8 {
    const folder = try getShortcutFolder(allocator, environ);
    defer allocator.free(folder);
    const pattern = if (builtin.os.tag == .windows) ".lnk" else if (builtin.os.tag == .macos) ".app" else ".desktop";
    var result = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (result.items) |p| allocator.free(p);
        result.deinit();
    }
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return try result.toOwnedSlice();
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (!std.mem.endsWith(u8, entry.path, pattern)) continue;
        const full = try std.fs.path.join(allocator, &[_][]const u8{ folder, entry.path });
        defer allocator.free(full);
        const content = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(2 * 1024 * 1024)) catch continue;
        defer allocator.free(content);
        if (indexOfIgnoreCase(content, substring) != null) {
            try result.append(try allocator.dupe(u8, full));
        }
    }
    return result.toOwnedSlice();
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

pub fn wrapShortcutWithPreCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    shortcut_path: []const u8,
    pre_command: []const u8,
) !void {
    if (builtin.os.tag == .linux) return wrapDesktopFile(allocator, io, shortcut_path, pre_command);
    if (builtin.os.tag == .windows) return wrapLnkFile(allocator, io, shortcut_path, pre_command);
    if (builtin.os.tag == .macos) return wrapAppBundle(allocator, io, shortcut_path, pre_command);
    return error.UnsupportedOs;
}

fn wrapDesktopFile(allocator: std.mem.Allocator, io: std.Io, shortcut_path: []const u8, pre_command: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, shortcut_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(data);
    if (std.mem.indexOf(u8, data, ShortcutWrappedSentinel) != null) return;
    var lines = std.array_list.Managed([]const u8).init(allocator);
    defer lines.deinit();
    var it = std.mem.splitScalar(u8, data, '\n');
    var exec_idx: ?usize = null;
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "Exec=") and exec_idx == null) exec_idx = lines.items.len;
        try lines.append(line);
    }
    const idx = exec_idx orelse return error.NoExecLine;
    const original = std.mem.trimStart(u8, lines.items[idx], "Exec=");
    const new_exec = try std.fmt.allocPrint(allocator, "Exec={s} --browserPrefix \"{s}\"", .{ pre_command, original });
    defer allocator.free(new_exec);
    lines.items[idx] = new_exec;
    var out = try std.Io.Dir.cwd().createFile(io, shortcut_path, .{ .truncate = true });
    defer out.close(io);
    try out.writeStreamingAll(io, ShortcutWrappedSentinel);
    try out.writeStreamingAll(io, "\n");
    for (lines.items) |l| {
        try out.writeStreamingAll(io, l);
        try out.writeStreamingAll(io, "\n");
    }
}

fn wrapLnkFile(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) !void {
    return error.NotImplemented;
}

fn wrapAppBundle(allocator: std.mem.Allocator, io: std.Io, shortcut_path: []const u8, pre_command: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const macos_dir = std.fmt.bufPrint(&buf, "{s}/Contents/MacOS", .{shortcut_path}) catch return error.PathTooLong;
    var dir = try std.Io.Dir.openDirAbsolute(io, macos_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var exec_path: ?[]const u8 = null;
    var exec_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const full = std.fmt.bufPrint(&exec_buf, "{s}/{s}", .{ macos_dir, entry.name }) catch continue;
        exec_path = try allocator.dupe(u8, full);
        break;
    }
    const ep = exec_path orelse return error.NoExecutable;
    defer allocator.free(ep);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, ep, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    if (std.mem.indexOf(u8, content, ShortcutWrappedSentinel) != null) return;
    var out = try std.Io.Dir.cwd().createFile(io, ep, .{ .truncate = true });
    defer out.close(io);
    try out.writeStreamingAll(io, "#!/bin/bash\n");
    try out.writeStreamingAll(io, ShortcutWrappedSentinel);
    try out.writeStreamingAll(io, "\n");
    try out.writeStreamingAll(io, "exec ");
    try out.writeStreamingAll(io, pre_command);
    try out.writeStreamingAll(io, " --browserPrefix \"");
    try out.writeStreamingAll(io, std.mem.trim(u8, content, " \r\n"));
    try out.writeStreamingAll(io, "\"\n");
}
