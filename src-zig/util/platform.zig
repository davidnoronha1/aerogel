const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("log.zig");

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

pub const SpawnedBrowser = struct {
    pid: if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.c.pid_t,
    read_fd: if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.fd_t,
    write_fd: if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.fd_t,

    pub fn wait(self: *SpawnedBrowser) !void {
        if (builtin.os.tag == .windows) {
            _ = std.os.windows.WaitForSingleObject(self.pid, std.os.windows.INFINITE) catch {};
        } else {
            var status: c_int = 0;
            _ = std.c.waitpid(self.pid, &status, 0);
        }
    }

    pub fn kill(self: *SpawnedBrowser) void {
        if (builtin.os.tag == .windows) {
            _ = std.os.windows.kernel32.TerminateProcess(self.pid, 1);
        } else {
            _ = std.c.kill(self.pid, @enumFromInt(15));
        }
    }
};

pub fn spawnBrowserWithPipes(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) !SpawnedBrowser {
    if (builtin.os.tag == .windows) {
        return spawnBrowserWithPipesWindows(allocator, argv);
    } else {
        return spawnBrowserWithPipesPosix(allocator, argv);
    }
}

fn spawnBrowserWithPipesPosix(allocator: std.mem.Allocator, argv: []const []const u8) !SpawnedBrowser {
    var pipe_in: [2]c_int = undefined;
    if (std.c.pipe(&pipe_in) != 0) return error.PipeFailed;
    var pipe_out: [2]c_int = undefined;
    if (std.c.pipe(&pipe_out) != 0) {
        _ = std.c.close(pipe_in[0]);
        _ = std.c.close(pipe_in[1]);
        return error.PipeFailed;
    }

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipe_in[0]);
        _ = std.c.close(pipe_in[1]);
        _ = std.c.close(pipe_out[0]);
        _ = std.c.close(pipe_out[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child: pipe_in[0] is read (FD 3), pipe_out[1] is write (FD 4)
        _ = std.c.close(pipe_in[1]);
        _ = std.c.close(pipe_out[0]);

        _ = std.c.dup2(pipe_in[0], 3);
        _ = std.c.dup2(pipe_out[1], 4);
        if (pipe_in[0] != 3 and pipe_in[0] != 4) _ = std.c.close(pipe_in[0]);
        if (pipe_out[1] != 3 and pipe_out[1] != 4) _ = std.c.close(pipe_out[1]);

        // Clear FD_CLOEXEC on 3 and 4
        _ = std.c.fcntl(3, std.c.F.SETFD, @as(c_int, 0));
        _ = std.c.fcntl(4, std.c.F.SETFD, @as(c_int, 0));

        // Prepare null-terminated argument array
        const c_argv = allocator.allocSentinel(?[*:0]const u8, argv.len, null) catch std.c.exit(127);
        for (argv, 0..) |arg, idx| {
            const z_arg = allocator.dupeSentinel(u8, arg, 0) catch std.c.exit(127);
            c_argv[idx] = z_arg.ptr;
        }

        const bin_z = allocator.dupeSentinel(u8, argv[0], 0) catch std.c.exit(127);
        _ = std.c.execve(bin_z.ptr, c_argv.ptr, std.c.environ);
        std.c.exit(127);
    }

    // Parent: pipe_out[0] is read from child, pipe_in[1] is write to child
    _ = std.c.close(pipe_in[0]);
    _ = std.c.close(pipe_out[1]);

    return SpawnedBrowser{
        .pid = pid,
        .read_fd = pipe_out[0],
        .write_fd = pipe_in[1],
    };
}

fn spawnBrowserWithPipesWindows(allocator: std.mem.Allocator, argv: []const []const u8) !SpawnedBrowser {
    _ = allocator;
    _ = argv;
    return error.UnsupportedOs;
}

/// Return the platform cache directory (e.g. $XDG_CACHE_DIR, $XDG_CACHE_HOME, ~/.cache, %LOCALAPPDATA%, ~/Library/Caches).
/// Files here will be reused across app launches or between multiple apps.
pub fn getCacheDir(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (environ.get("XDG_CACHE_DIR")) |v| {
        return try allocator.dupe(u8, v);
    }
    if (environ.get("XDG_CACHE_HOME")) |v| {
        return try allocator.dupe(u8, v);
    }
    if (builtin.os.tag == .windows) {
        if (environ.get("LOCALAPPDATA")) |appdata| {
            return try allocator.dupe(u8, appdata);
        }
        if (environ.get("APPDATA")) |appdata| {
            return try allocator.dupe(u8, appdata);
        }
        if (environ.get("USERPROFILE")) |home| {
            return try std.fs.path.join(allocator, &[_][]const u8{ home, "AppData", "Local" });
        }
        const tmp = environ.get("TEMP") orelse environ.get("TMP") orelse "C:\\Temp";
        return try allocator.dupe(u8, tmp);
    }
    if (builtin.os.tag == .macos) {
        const home = environ.get("HOME") orelse "/tmp";
        return try std.fs.path.join(allocator, &[_][]const u8{ home, "Library", "Caches" });
    }
    const home = environ.get("HOME") orelse "/tmp";
    return try std.fs.path.join(allocator, &[_][]const u8{ home, ".cache" });
}

/// Return the platform session temp directory (e.g. $TMPDIR, $XDG_RUNTIME_DIR, /tmp).
/// Files here are valid for this app session and this app session only.
pub fn getTempDir(environ: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (environ.get("TEMP")) |v| return v;
        if (environ.get("TMP")) |v| return v;
        return "C:\\Temp";
    }
    if (environ.get("TMPDIR")) |v| return v;
    if (environ.get("XDG_RUNTIME_DIR")) |v| return v;
    return "/tmp";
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

pub const ShortcutOptions = struct {
    appId: []const u8,
    name: []const u8,
    exec_cmd: []const u8,
    icon_path: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    comment: ?[]const u8 = null,
};

pub fn getShortcutPath(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    app_id: []const u8,
    name: []const u8,
) ![]const u8 {
    const folder = try getShortcutFolder(allocator, environ);
    defer allocator.free(folder);

    if (builtin.os.tag == .windows) {
        const file_name = try std.fmt.allocPrint(allocator, "{s}.bat", .{name});
        defer allocator.free(file_name);
        return try std.fs.path.join(allocator, &[_][]const u8{ folder, file_name });
    } else if (builtin.os.tag == .macos) {
        const file_name = try std.fmt.allocPrint(allocator, "{s}.app", .{name});
        defer allocator.free(file_name);
        return try std.fs.path.join(allocator, &[_][]const u8{ folder, file_name });
    } else {
        const file_name = try std.fmt.allocPrint(allocator, "{s}.desktop", .{app_id});
        defer allocator.free(file_name);
        return try std.fs.path.join(allocator, &[_][]const u8{ folder, file_name });
    }
}

pub fn shortcutExists(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    app_id: []const u8,
    name: []const u8,
) bool {
    const p = getShortcutPath(allocator, environ, app_id, name) catch return false;
    defer allocator.free(p);
    std.Io.Dir.accessAbsolute(io, p, .{}) catch return false;
    return true;
}

pub fn deleteShortcut(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    app_id: []const u8,
    name: []const u8,
) !void {
    const p = try getShortcutPath(allocator, environ, app_id, name);
    defer allocator.free(p);
    log_mod.logger.info("Removing OS application shortcut at: {s}", .{p});
    if (builtin.os.tag == .macos) {
        std.Io.Dir.deleteTreeAbsolute(io, p) catch {};
    } else {
        std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    }
}

pub fn createShortcut(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    opts: ShortcutOptions,
) !void {
    const folder = try getShortcutFolder(allocator, environ);
    defer allocator.free(folder);
    std.Io.Dir.cwd().createDirPath(io, folder) catch {};

    const target_path = try getShortcutPath(allocator, environ, opts.appId, opts.name);
    defer allocator.free(target_path);

    log_mod.logger.info("Creating OS application shortcut at: {s}", .{target_path});

    if (builtin.os.tag == .windows) {
        var file = try std.Io.Dir.cwd().createFile(io, target_path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "@echo off\r\n");
        if (opts.working_dir) |wd| {
            const cd_line = try std.fmt.allocPrint(allocator, "cd /d \"{s}\"\r\n", .{wd});
            defer allocator.free(cd_line);
            try file.writeStreamingAll(io, cd_line);
        }
        try file.writeStreamingAll(io, "start \"\" ");
        try file.writeStreamingAll(io, opts.exec_cmd);
        try file.writeStreamingAll(io, "\r\n");
    } else if (builtin.os.tag == .macos) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const macos_dir = try std.fmt.bufPrint(&buf, "{s}/Contents/MacOS", .{target_path});
        try std.Io.Dir.cwd().createDirPath(io, macos_dir);

        var exec_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exec_file_path = try std.fmt.bufPrint(&exec_buf, "{s}/{s}", .{ macos_dir, opts.name });
        var file = try std.Io.Dir.cwd().createFile(io, exec_file_path, .{ .truncate = true });
        defer file.close(io);

        try file.writeStreamingAll(io, "#!/bin/bash\nexec ");
        try file.writeStreamingAll(io, opts.exec_cmd);
        try file.writeStreamingAll(io, "\n");
        _ = std.c.chmod(exec_file_path.ptr, 0o755);
    } else {
        // Linux standard XDG Desktop Entry
        var file = try std.Io.Dir.cwd().createFile(io, target_path, .{ .truncate = true });
        defer file.close(io);

        try file.writeStreamingAll(io, "[Desktop Entry]\n");
        try file.writeStreamingAll(io, "Version=1.0\n");
        try file.writeStreamingAll(io, "Type=Application\n");
        const name_line = try std.fmt.allocPrint(allocator, "Name={s}\n", .{opts.name});
        defer allocator.free(name_line);
        try file.writeStreamingAll(io, name_line);

        if (opts.comment) |c| {
            const comment_line = try std.fmt.allocPrint(allocator, "Comment={s}\n", .{c});
            defer allocator.free(comment_line);
            try file.writeStreamingAll(io, comment_line);
        }

        const exec_line = try std.fmt.allocPrint(allocator, "Exec={s}\n", .{opts.exec_cmd});
        defer allocator.free(exec_line);
        try file.writeStreamingAll(io, exec_line);

        if (opts.icon_path) |ip| {
            const icon_line = try std.fmt.allocPrint(allocator, "Icon={s}\n", .{ip});
            defer allocator.free(icon_line);
            try file.writeStreamingAll(io, icon_line);
        }

        if (opts.working_dir) |wd| {
            const path_line = try std.fmt.allocPrint(allocator, "Path={s}\n", .{wd});
            defer allocator.free(path_line);
            try file.writeStreamingAll(io, path_line);
        }

        try file.writeStreamingAll(io, "Terminal=false\n");
        try file.writeStreamingAll(io, "Categories=Utility;\n");
        try file.writeStreamingAll(io, "StartupNotify=true\n");
    }
}

test "platform: createShortcut and shortcutExists" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    const tmp_dir = "/tmp/aerogel-test-shortcuts";
    try env_map.put("XDG_DATA_HOME", tmp_dir);

    const app_id = "test-app-id-1234";
    const app_name = "Test App";

    const opts = ShortcutOptions{
        .appId = app_id,
        .name = app_name,
        .exec_cmd = "/bin/true",
        .comment = "Test comment",
        .working_dir = "/tmp",
    };

    const io = std.testing.io;
    try createShortcut(alloc, io, &env_map, opts);
    try std.testing.expect(shortcutExists(alloc, io, &env_map, app_id, app_name));

    const p = try getShortcutPath(alloc, &env_map, app_id, app_name);
    defer alloc.free(p);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1024 * 1024));
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Exec=/bin/true") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Name=Test App") != null);
}

test "platform: getCacheDir and getTempDir" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    try env_map.put("XDG_CACHE_DIR", "/custom/cache");
    try env_map.put("TMPDIR", "/custom/tmp");

    const cache_dir = try getCacheDir(alloc, &env_map);
    defer alloc.free(cache_dir);
    try std.testing.expectEqualStrings("/custom/cache", cache_dir);

    const tmp_dir = getTempDir(&env_map);
    try std.testing.expectEqualStrings("/custom/tmp", tmp_dir);
}
