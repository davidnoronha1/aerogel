//! OS application shortcuts: XDG `.desktop` entries (Linux/BSD), `.app`
//! bundles in ~/Applications (macOS), Start Menu `.bat` launchers (Windows).

const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("../util/log.zig");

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
        std.Io.Dir.cwd().deleteTree(io, p) catch {};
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
        // rwxr-xr-x on the open file (path-based chmod needed a NUL-terminated copy).
        file.setPermissions(io, @fromBackingInt(@intCast(0o755))) catch {};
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

test "shortcuts: createShortcut and shortcutExists" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // A private temp dir for XDG_DATA_HOME: the test never writes to a fixed path in /tmp,
    // and it does not depend on what an earlier run or another user left there.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(data_home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", data_home);

    const app_id = "test-app-id-1234";
    const app_name = "Test App";

    const opts = ShortcutOptions{
        .appId = app_id,
        .name = app_name,
        .exec_cmd = "/bin/true",
        .comment = "Test comment",
        .working_dir = data_home,
    };

    try createShortcut(alloc, io, &env_map, opts);
    try std.testing.expect(shortcutExists(alloc, io, &env_map, app_id, app_name));

    const p = try getShortcutPath(alloc, &env_map, app_id, app_name);
    defer alloc.free(p);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1024 * 1024));
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Exec=/bin/true") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Name=Test App") != null);
}
