//! OS application shortcuts: XDG `.desktop` entries (Linux/BSD), `.app`
//! bundles in ~/Applications (macOS), Start Menu `.bat` launchers (Windows).

const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("../util/log.zig");

fn getShortcutFolder(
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

    const file_name = try switch (builtin.os.tag) {
        .windows => std.fmt.allocPrint(allocator, "{s}.bat", .{name}),
        .macos => std.fmt.allocPrint(allocator, "{s}.app", .{name}),
        else => std.fmt.allocPrint(allocator, "{s}.desktop", .{app_id}),
    };
    defer allocator.free(file_name);
    return try std.fs.path.join(allocator, &.{ folder, file_name });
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

    var exec_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_path = target_path;
    if (builtin.os.tag == .macos) {
        const macos_dir = try std.fmt.bufPrint(&exec_buf, "{s}/Contents/MacOS", .{target_path});
        try std.Io.Dir.cwd().createDirPath(io, macos_dir);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ macos_dir, opts.name });
    }
    var file = try std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = true });
    defer file.close(io);
    var write_buf: [1024]u8 = undefined;
    var writer = file.writerStreaming(io, &write_buf);
    const out = &writer.interface;

    if (builtin.os.tag == .windows) {
        try out.writeAll("@echo off\r\n");
        if (opts.working_dir) |wd| try out.print("cd /d \"{s}\"\r\n", .{wd});
        try out.print("start \"\" {s}\r\n", .{opts.exec_cmd});
    } else if (builtin.os.tag == .macos) {
        try out.print("#!/bin/bash\nexec {s}\n", .{opts.exec_cmd});
        // rwxr-xr-x on the open file (path-based chmod needed a NUL-terminated copy).
        file.setPermissions(io, @fromBackingInt(@intCast(0o755))) catch {};
    } else {
        // Linux standard XDG Desktop Entry
        try out.print("[Desktop Entry]\nVersion=1.0\nType=Application\nName={s}\n", .{opts.name});
        if (opts.comment) |c| try out.print("Comment={s}\n", .{c});
        try out.print("Exec={s}\n", .{opts.exec_cmd});
        if (opts.icon_path) |ip| try out.print("Icon={s}\n", .{ip});
        if (opts.working_dir) |wd| try out.print("Path={s}\n", .{wd});
        try out.writeAll("Terminal=false\nCategories=Utility;\nStartupNotify=true\n");
    }
    try out.flush();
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
