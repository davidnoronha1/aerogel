const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const log_mod = @import("util/log.zig");
const platform = @import("util/platform.zig");

pub fn main(init: std.process.Init) !void {
    // Init provides a DebugAllocator-backed gpa + arena + io.
    // Never use page_allocator — we use init.gpa (DebugAllocator) throughout.
    const allocator = init.gpa;

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(allocator);
    while (args_iter.next()) |a| try args_list.append(allocator, a);
    const args = args_list.items;

    // Skip exe name
    const app_args = if (args.len > 1) args[1..] else &[_][]const u8{};

    if (app_args.len == 0) {
        printUsage();
        return;
    }

    // Simple arg parser: --config <path> --workingDir <path> --buildPackage <out> --aerogelBinary <path>
    var config_path: ?[]const u8 = null;
    var working_dir: ?[]const u8 = null;
    var build_package: ?[]const u8 = null;
    var aerogel_binary: ?[]const u8 = null;

    var i: usize = 0;
    while (i < app_args.len) : (i += 1) {
        const a = app_args[i];
        if (std.mem.eql(u8, a, "--config") and i + 1 < app_args.len) {
            config_path = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            config_path = a["--config=".len..];
        } else if (std.mem.eql(u8, a, "--workingDir") and i + 1 < app_args.len) {
            working_dir = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--workingDir=")) {
            working_dir = a["--workingDir=".len..];
        } else if (std.mem.eql(u8, a, "--buildPackage") and i + 1 < app_args.len) {
            build_package = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--buildPackage=")) {
            build_package = a["--buildPackage=".len..];
        } else if (std.mem.eql(u8, a, "--aerogelBinary") and i + 1 < app_args.len) {
            aerogel_binary = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--aerogelBinary=")) {
            aerogel_binary = a["--aerogelBinary=".len..];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            return;
        } else {
            log_mod.logger.warn("unknown arg: {s}", .{a});
        }
    }

    // workingDir handling via Io / init — do not use std.posix.chdir.
    // Instead, resolve relative paths against working_dir when we open files.
    // We keep wd for later path joins.
    if (working_dir) |wd| {
        log_mod.logger.info("working dir: {s} (Io-aware, not chdir)", .{wd});
    }

    // Check for self-extracting package (binary+zip appended) — uses Io + DebugAllocator
    if (try tryOpenSelfPackage(allocator, init.io)) |pkg| {
        var p = pkg;
        defer p.deinit();
        log_mod.logger.info("running as self-extracting package", .{});
        const cfg_json = try p.getEmbeddedConfigJson() orelse {
            log_mod.logger.err("package has no embedded config", .{});
            return error.MissingConfig;
        };
        defer allocator.free(cfg_json);
        var cfg = try config_mod.Config.fromSlice(allocator, cfg_json, "embedded:config");
        defer cfg.deinit();
        try runMicroapp(allocator, init, &cfg, &p);
        return;
    }

    if (config_path == null) {
        log_mod.logger.err("missing --config <path>", .{});
        printUsage();
        return error.MissingConfig;
    }

    // Resolve config_path against working_dir if needed (Io-aware, no chdir)
    var resolved_config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var resolved_config_path: []const u8 = config_path.?;
    if (working_dir) |wd| {
        if (!std.fs.path.isAbsolute(config_path.?)) {
            resolved_config_path = std.fmt.bufPrint(&resolved_config_path_buf, "{s}/{s}", .{ wd, config_path.? }) catch config_path.?;
        }
    }

    var cfg = try config_mod.Config.fromFile(allocator, init.io, resolved_config_path);
    defer cfg.deinit();

    if (build_package) |out| {
        const bin = aerogel_binary orelse {
            log_mod.logger.err("--buildPackage requires --aerogelBinary", .{});
            return error.MissingArg;
        };
        const app_dir = cfg.appDirectory orelse {
            log_mod.logger.err("config missing appDirectory for packaging", .{});
            return error.MissingConfig;
        };
        const cfg_text = try std.Io.Dir.cwd().readFileAlloc(init.io, resolved_config_path, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(cfg_text);
        const pkg = @import("package.zig");
        const lib = if (cfg.loadLibrary) |ll| if (ll.len > 0) ll[0] else null else null;
        if (lib == null) {
            log_mod.logger.err("config missing loadLibrary for packaging", .{});
            return error.MissingConfig;
        }
        try pkg.buildPackage(allocator, init.io, bin, lib.?, app_dir, cfg_text, out);
        log_mod.logger.info("package written to {s}", .{out});
        return;
    }

    try runMicroapp(allocator, init, &cfg, null);
}

fn printUsage() void {
    // Use debug print to avoid Io plumbing for usage — works without libc.
    std.debug.print(
        \\aerogel (zig) — microapp host
        \\
        \\Usage:
        \\  aerogel --config <path> [--workingDir <dir>] [--buildPackage <out> --aerogelBinary <path>]
        \\
        \\Config is typed JSON or ZON (.zon). Example ZON:
        \\  .{{ .appId = "demo", .port = 8080, .browser = "auto" }}
        \\
        \\Options:
        \\  --config <path>        config file (json or zon)
        \\  --workingDir <dir>     chdir before start
        \\  --buildPackage <out>   build self-extracting package (needs --aerogelBinary)
        \\  --aerogelBinary <path> host binary to prepend for --buildPackage
        \\  --help                 this help
        \\
    , .{});
}

fn tryOpenSelfPackage(allocator: std.mem.Allocator, io: std.Io) !?@import("package.zig").PackageReader {
    const pkg_mod = @import("package.zig");
    // Try to open self exe as zip-appended package — uses Io for executablePathAlloc
    const res = pkg_mod.PackageReader.openSelf(allocator, io) catch return null;
    if (res) |r| return r;
    return null;
}

fn runMicroapp(
    allocator: std.mem.Allocator,
    init: std.process.Init,
    cfg: *config_mod.Config,
    pkg: ?*@import("package.zig").PackageReader,
) !void {
    _ = pkg;
    // All env access via init.environ_map (Io-aware), all alloc via init.gpa (DebugAllocator)
    const data_dir = try cfg.browserDataDir(allocator, init.environ_map);
    defer allocator.free(data_dir);
    log_mod.logger.info("browser data dir: {s}", .{data_dir});

    // Ensure data dir exists — Io-aware (init.io + DebugAllocator)
    std.Io.Dir.cwd().createDirPath(init.io, data_dir) catch |err| {
        log_mod.logger.warn("could not create data dir {s}: {t}", .{ data_dir, err });
    };

    const shortcut_folder = try platform.getShortcutFolder(allocator, init.environ_map);
    defer allocator.free(shortcut_folder);
    log_mod.logger.info("shortcut folder: {s}", .{shortcut_folder});

    log_mod.logger.info("config: appId={s} port={d} browser={s} fileServer={}", .{
        cfg.appId orelse "(none)",
        cfg.port,
        cfg.browser,
        cfg.fileServer,
    });

    if (cfg.loadLibrary) |libs| {
        for (libs) |lib| log_mod.logger.info("loadLibrary: {s}", .{lib});
    }

    // TODO: start Http Server (std.http.Server) + Bridge WebSocket
    // For now just keep alive until SIGINT
    log_mod.logger.info("host ready (stub) — press Ctrl+C to exit", .{});
    // Stub: park forever. Real server will use init.io + std.http.Server loop (no busy alloc).
    // Minimal overhead: just yield, no heap allocation.
    while (true) {}
}

test {
    _ = @import("config.zig");
    _ = @import("util/mime.zig");
    _ = @import("util/platform.zig");
    _ = @import("package.zig");
}
