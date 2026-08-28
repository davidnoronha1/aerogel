const std = @import("std");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const platform = @import("util/platform.zig");
const log_mod = @import("util/log.zig");

pub fn installShortcuts(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
    config_file_path: []const u8,
) !void {
    const app_id = cfg.appId orelse {
        log_mod.logger.err("AppId is null, cannot verify shortcuts without AppId", .{});
        return;
    };

    // Validate that the config was loaded from a file path (not embedded/in-memory)
    if (cfg.filePath == null) {
        log_mod.logger.err("InstallShortcuts requires a file-backed config (not embedded)", .{});
        return;
    }

    log_mod.logger.info("Starting shortcut verification and installation if needed!", .{});

    const shortcuts = try platform.findShortcutsByContent(allocator, io, environ, app_id);
    defer {
        for (shortcuts) |s| allocator.free(s);
        allocator.free(shortcuts);
    }

    const self_path = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_path);

    const working_dir = std.fs.path.dirname(config_file_path) orelse ".";

    for (shortcuts) |shortcut| {
        log_mod.logger.info("Found shortcut: {s}", .{shortcut});
        const pre_cmd = try std.fmt.allocPrint(allocator, "\"{s}\" --config \"{s}\" --workingDir \"{s}\"", .{
            self_path,
            config_file_path,
            working_dir,
        });
        defer allocator.free(pre_cmd);

        platform.wrapShortcutWithPreCommand(allocator, io, shortcut, pre_cmd) catch |err| {
            log_mod.logger.warn("Failed to wrap shortcut {s}: {any}", .{ shortcut, err });
        };
        break;
    }
}
