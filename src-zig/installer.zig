const std = @import("std");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const platform = @import("util/platform.zig");
const log_mod = @import("util/log.zig");

/// Create or verify an OS application shortcut for the microapp.
pub fn installApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
    config_file_path: []const u8,
    working_dir: []const u8,
) !void {
    const app_id = cfg.appId orelse {
        log_mod.logger.err("AppId is null, cannot install shortcut without AppId", .{});
        return error.AppIdRequired;
    };

    const cwd_path = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd_path);

    const abs_working_dir = if (std.fs.path.isAbsolute(working_dir))
        try std.fs.path.resolve(allocator, &[_][]const u8{working_dir})
    else
        try std.fs.path.resolve(allocator, &[_][]const u8{ cwd_path, working_dir });
    defer allocator.free(abs_working_dir);

    const abs_config_path = if (std.fs.path.isAbsolute(config_file_path))
        try std.fs.path.resolve(allocator, &[_][]const u8{config_file_path})
    else
        try std.fs.path.resolve(allocator, &[_][]const u8{ cwd_path, config_file_path });
    defer allocator.free(abs_config_path);

    const app_name = blk: {
        if (cfg.appName) |an| {
            if (an.len > 0) break :blk try allocator.dupe(u8, an);
        }
        if (cfg.appDirectory) |app_dir| {
            const manifest_path = try std.fs.path.resolve(allocator, &[_][]const u8{ abs_working_dir, app_dir, "manifest.json" });
            defer allocator.free(manifest_path);
            if (std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .limited(64 * 1024))) |m_content| {
                defer allocator.free(m_content);
                if (std.json.parseFromSlice(std.json.Value, allocator, m_content, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("name")) |n_val| {
                            if (n_val == .string and n_val.string.len > 0) {
                                break :blk try allocator.dupe(u8, n_val.string);
                            }
                        }
                    }
                } else |_| {}
            } else |_| {}
        }
        const base_name = std.fs.path.basename(abs_working_dir);
        if (base_name.len > 0 and !std.mem.eql(u8, base_name, ".")) {
            break :blk try std.fmt.allocPrint(allocator, "Aerogel - {s}", .{base_name});
        }
        break :blk try allocator.dupe(u8, app_id);
    };
    defer allocator.free(app_name);

    const self_path = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_path);

    const q_self = if (std.mem.indexOfScalar(u8, self_path, ' ') != null) try std.fmt.allocPrint(allocator, "\"{s}\"", .{self_path}) else try allocator.dupe(u8, self_path);
    defer allocator.free(q_self);
    const q_cfg = if (std.mem.indexOfScalar(u8, abs_config_path, ' ') != null) try std.fmt.allocPrint(allocator, "\"{s}\"", .{abs_config_path}) else try allocator.dupe(u8, abs_config_path);
    defer allocator.free(q_cfg);
    const q_wd = if (std.mem.indexOfScalar(u8, abs_working_dir, ' ') != null) try std.fmt.allocPrint(allocator, "\"{s}\"", .{abs_working_dir}) else try allocator.dupe(u8, abs_working_dir);
    defer allocator.free(q_wd);

    const exec_cmd = try std.fmt.allocPrint(allocator, "{s} --config {s} --workingDir {s}", .{
        q_self,
        q_cfg,
        q_wd,
    });
    defer allocator.free(exec_cmd);

    // Look for icon in app directory or working directory
    var icon_path_opt: ?[]const u8 = null;
    defer if (icon_path_opt) |ip| allocator.free(ip);

    const candidate_icons = [_][]const u8{ "icon.svg", "icon.png", "icon.ico", "favicon.ico", "favicon.png", "favicon.svg" };

    if (cfg.appDirectory) |app_dir| {
        for (candidate_icons) |icon_name| {
            if (icon_path_opt != null) break;
            const full_icon = try std.fs.path.resolve(allocator, &[_][]const u8{ abs_working_dir, app_dir, icon_name });
            if (std.Io.Dir.accessAbsolute(io, full_icon, .{})) {
                icon_path_opt = full_icon;
                break;
            } else |_| {
                allocator.free(full_icon);
            }
        }
    }

    if (icon_path_opt == null) {
        for (candidate_icons) |icon_name| {
            const full_icon = try std.fs.path.resolve(allocator, &[_][]const u8{ abs_working_dir, icon_name });
            if (std.Io.Dir.accessAbsolute(io, full_icon, .{})) {
                icon_path_opt = full_icon;
                break;
            } else |_| {
                allocator.free(full_icon);
            }
        }
    }

    try platform.createShortcut(allocator, io, environ, .{
        .appId = app_id,
        .name = app_name,
        .exec_cmd = exec_cmd,
        .icon_path = icon_path_opt,
        .working_dir = abs_working_dir,
        .comment = "Aerogel Microapp",
    });

    log_mod.logger.info("Application installed and shortcut registered successfully for {s}", .{app_name});
}

pub fn isInstalled(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
) bool {
    const app_id = cfg.appId orelse return false;
    return platform.shortcutExists(allocator, io, environ, app_id, app_id);
}

pub fn uninstallApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
) !void {
    const app_id = cfg.appId orelse {
        log_mod.logger.err("AppId is null, cannot uninstall shortcut without AppId", .{});
        return error.AppIdRequired;
    };
    try platform.deleteShortcut(allocator, io, environ, app_id, app_id);
    log_mod.logger.info("Application uninstalled and shortcut removed for {s}", .{app_id});
}

test "installer: installApp, isInstalled, and uninstallApp" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    const tmp_dir = "/tmp/aerogel-test-installer-shortcuts";
    try env_map.put("XDG_DATA_HOME", tmp_dir);

    const cfg = Config{
        .appId = "aerogel-demo-installer-test1234",
        .appName = "Aerogel Demo Installer",
        .appDirectory = "hello",
        .port = 5183,
    };

    const io = std.testing.io;
    try installApp(alloc, io, &env_map, &cfg, "demos/install_demo/aerogel.cfg.json", "demos/install_demo");
    try std.testing.expect(isInstalled(alloc, io, &env_map, &cfg));

    const p = try platform.getShortcutPath(alloc, &env_map, cfg.appId.?, cfg.appName.?);
    defer alloc.free(p);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1024 * 1024));
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Name=Aerogel Demo Installer") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Icon=") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "/./") == null);

    try uninstallApp(alloc, io, &env_map, &cfg);
    try std.testing.expect(!isInstalled(alloc, io, &env_map, &cfg));
}

