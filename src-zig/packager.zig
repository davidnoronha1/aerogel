const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const package_mod = @import("package.zig");
const ignore_mod = @import("util/ignore.zig");
const mime = @import("util/mime.zig");
const log_mod = @import("util/log.zig");
const compress_mod = @import("util/compress.zig");

const C_RESET = "\x1b[0m";
const C_BOLD = "\x1b[1m";
const C_DIM = "\x1b[2m";
const C_CYAN = "\x1b[36m";
const C_BRIGHT_CYAN = "\x1b[96m";
const C_GREEN = "\x1b[32m";
const C_BRIGHT_GREEN = "\x1b[92m";
const C_YELLOW = "\x1b[33m";
const C_BRIGHT_YELLOW = "\x1b[93m";
const C_MAGENTA = "\x1b[35m";
const C_BRIGHT_MAGENTA = "\x1b[95m";
const C_BLUE = "\x1b[34m";
const C_BRIGHT_BLUE = "\x1b[94m";
const C_WHITE = "\x1b[37m";
const C_BRIGHT_WHITE = "\x1b[97m";
const C_GRAY = "\x1b[90m";

fn comptimeRepeat(comptime str: []const u8, comptime count: usize) *const [str.len * count:0]u8 {
    comptime {
        var buf: [str.len * count:0]u8 = undefined;
        for (0..count) |i| {
            @memcpy(buf[i * str.len .. (i + 1) * str.len], str);
        }
        buf[str.len * count] = 0;
        const final = buf;
        return &final;
    }
}

const BOX_LINE_107 = comptimeRepeat("─", 107);
const BOX_LINE_38 = comptimeRepeat("─", 38);
const BOX_LINE_14 = comptimeRepeat("─", 14);
const BOX_LINE_11 = comptimeRepeat("─", 11);
const BOX_LINE_10 = comptimeRepeat("─", 10);

const BOX_FULL_TOP = "┌" ++ BOX_LINE_107 ++ "┐";
const BOX_FULL_SEP = "├" ++ BOX_LINE_38 ++ "┬" ++ BOX_LINE_14 ++ "┬" ++ BOX_LINE_14 ++ "┬" ++ BOX_LINE_11 ++ "┬" ++ BOX_LINE_14 ++ "┬" ++ BOX_LINE_10 ++ "┤";
const BOX_HEADER_SEP = "├" ++ BOX_LINE_38 ++ "┼" ++ BOX_LINE_14 ++ "┼" ++ BOX_LINE_14 ++ "┼" ++ BOX_LINE_11 ++ "┼" ++ BOX_LINE_14 ++ "┼" ++ BOX_LINE_10 ++ "┤";
const BOX_MID_SEP = "├" ++ BOX_LINE_38 ++ "┴" ++ BOX_LINE_14 ++ "┴" ++ BOX_LINE_14 ++ "┴" ++ BOX_LINE_11 ++ "┴" ++ BOX_LINE_14 ++ "┴" ++ BOX_LINE_10 ++ "┤";
const BOX_BOT = "└" ++ BOX_LINE_107 ++ "┘";

fn formatTruncatedName(buf: []u8, name: []const u8, max_len: usize) []const u8 {
    if (name.len <= max_len) return name;
    if (max_len < 6) return name[0..max_len];
    const prefix_len = max_len / 3;
    const suffix_len = max_len - prefix_len - 1;
    return std.fmt.bufPrint(buf, "{s}…{s}", .{ name[0..prefix_len], name[name.len - suffix_len ..] }) catch name[0..max_len];
}

fn printSummaryRow(label: []const u8, label_color: []const u8, value: []const u8, val_color: []const u8, extra: []const u8, extra_color: []const u8) void {
    var text_len = label.len;
    if (value.len > 0) text_len += 1 + value.len;
    if (extra.len > 0) text_len += 2 + extra.len;
    const pad_len = if (text_len < 103) 103 - text_len else 0;

    std.debug.print(C_DIM ++ "│" ++ C_RESET ++ "  {s}{s}" ++ C_RESET, .{ label_color, label });
    if (value.len > 0) {
        std.debug.print(" {s}{s}" ++ C_RESET, .{ val_color, value });
    }
    if (extra.len > 0) {
        std.debug.print("  {s}{s}" ++ C_RESET, .{ extra_color, extra });
    }
    for (0..pad_len) |_| {
        std.debug.print(" ", .{});
    }
    std.debug.print("  " ++ C_DIM ++ "│\n" ++ C_RESET, .{});
}


fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?";
    } else if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "?";
    } else if (bytes < 1024 * 1024 * 1024) {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.2} MB", .{mb}) catch "?";
    } else {
        const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.2} GB", .{gb}) catch "?";
    }
}

fn shouldDeflate(data: []const u8) bool {
    if (data.len < 1024) return false;
    return true;
}

fn getTempDir(environ: ?*const std.process.Environ.Map) []const u8 {
    if (environ) |env| {
        if (builtin.os.tag == .windows) {
            if (env.get("TEMP")) |v| return v;
            if (env.get("TMP")) |v| return v;
            if (env.get("LOCALAPPDATA")) |v| return v;
            return "C:\\Temp";
        }
        if (env.get("TMPDIR")) |v| return v;
        if (env.get("XDG_RUNTIME_DIR")) |v| return v;
    }
    return if (builtin.os.tag == .windows) "C:\\Temp" else "/tmp";
}

fn findUpx(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !?[]const u8 {
    const standard_paths = if (builtin.os.tag == .windows)
        &[_][]const u8{ "C:\\Program Files\\upx\\upx.exe", "C:\\ProgramData\\chocolatey\\bin\\upx.exe", "C:\\Users\\Public\\upx.exe" }
    else
        &[_][]const u8{ "/usr/bin/upx", "/usr/local/bin/upx", "/bin/upx", "/snap/bin/upx", "/opt/homebrew/bin/upx" };

    for (standard_paths) |p| {
        if (std.Io.Dir.accessAbsolute(io, p, .{})) |_| {
            return try allocator.dupe(u8, p);
        } else |_| {}
    }

    if (environ) |env| {
        if (env.get("PATH")) |path_env| {
            const sep = if (builtin.os.tag == .windows) ';' else ':';
            var it = std.mem.splitScalar(u8, path_env, sep);
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const exe_name = if (builtin.os.tag == .windows) "upx.exe" else "upx";
                const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, exe_name }) catch continue;
                if (std.Io.Dir.accessAbsolute(io, full, .{})) |_| {
                    return try allocator.dupe(u8, full);
                } else |_| {}
            }
        }
    }

    return null;
}

fn tryUpxCompress(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    bin_path: []const u8,
    bin_data: []const u8,
) !?[]u8 {
    const upx_path = (findUpx(allocator, io, environ_map) catch null) orelse {
        log_mod.logger.warn("UPX was not detected in PATH — binary compression skipped (install UPX for smaller single-file binaries: https://upx.github.io)", .{});
        return null;
    };
    defer allocator.free(upx_path);

    log_mod.logger.info("Found UPX at \x1b[36m{s}\x1b[0m — compressing host runtime...", .{upx_path});

    // Check if /dev/shm exists for in-memory tmpfs execution to avoid disk temp files
    var is_shm = false;
    if (builtin.os.tag == .linux) {
        if (std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{})) |*d| {
            d.close(io);
            is_shm = true;
        } else |_| {}
    }

    const tmp_dir = if (is_shm) "/dev/shm" else getTempDir(environ_map);
    var tmp_dir_handle = std.Io.Dir.openDirAbsolute(io, tmp_dir, .{}) catch {
        return null;
    };
    defer tmp_dir_handle.close(io);

    const now_ns = std.Io.Clock.real.now(io).toNanoseconds();
    const tmp_out_name = try std.fmt.allocPrint(allocator, "aerogel-upx-out-{x}", .{now_ns});
    defer allocator.free(tmp_out_name);
    defer tmp_dir_handle.deleteFile(io, tmp_out_name) catch {};

    const tmp_out_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_dir, tmp_out_name });
    defer allocator.free(tmp_out_path);

    // Pass the existing host binary path directly to UPX — avoids creating a temp input file on disk!
    const argv = [_][]const u8{ upx_path, "--best", "-q", "-o", tmp_out_path, bin_path };
    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .environ_map = environ_map,
    }) catch |err| {
        log_mod.logger.warn("Failed to execute UPX at '{s}': {any}", .{ upx_path, err });
        return null;
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term.exited != 0) {
        log_mod.logger.warn("UPX at '{s}' exited with code {d} — skipping UPX compression", .{ upx_path, res.term.exited });
        return null;
    }

    const compressed = tmp_dir_handle.readFileAlloc(io, tmp_out_name, allocator, .unlimited) catch return null;
    var raw_buf: [32]u8 = undefined;
    var comp_buf: [32]u8 = undefined;
    const str_raw = formatBytes(&raw_buf, bin_data.len);
    const str_comp = formatBytes(&comp_buf, compressed.len);
    const savings = if (bin_data.len > compressed.len)
        (@as(f64, @floatFromInt(bin_data.len - compressed.len)) / @as(f64, @floatFromInt(bin_data.len))) * 100.0
    else
        0.0;
    log_mod.logger.info("UPX compressed host runtime: \x1b[90m{s}\x1b[0m -> \x1b[92m{s}\x1b[0m (\x1b[92m-{d:.1}%\x1b[0m)", .{ str_raw, str_comp, savings });
    return compressed;
}

fn compressPayload(
    allocator: std.mem.Allocator,
    tar_data: []const u8,
) ![]u8 {
    log_mod.logger.info("Compressing payload with Gzip/Deflate (level 9 / max)...", .{});
    const compressed = try compress_mod.compressGzip(allocator, tar_data);

    var raw_buf: [32]u8 = undefined;
    var comp_buf: [32]u8 = undefined;
    const str_raw = formatBytes(&raw_buf, tar_data.len);
    const str_comp = formatBytes(&comp_buf, compressed.len);
    const savings = if (tar_data.len > compressed.len)
        (@as(f64, @floatFromInt(tar_data.len - compressed.len)) / @as(f64, @floatFromInt(tar_data.len))) * 100.0
    else
        0.0;
    log_mod.logger.info("Compressed tarball: \x1b[90m{s}\x1b[0m -> \x1b[92m{s}\x1b[0m (\x1b[92m-{d:.1}%\x1b[0m)", .{ str_raw, str_comp, savings });
    return compressed;
}

pub const AEROGEL_VERSION = "0.0.1";

pub fn printBanner() void {
    const esc = "\x1b";
    std.debug.print(
        \\{s}[38;5;51m    ___    ______ ____   ____   ______ ______ __   {s}[0m
        \\{s}[38;5;45m   /   |  / ____// __ \ / __ \ / ____// ____// /   {s}[0m
        \\{s}[38;5;39m  / /| | / __/  / /_/ // / / // / __ / __/  / /    {s}[0m
        \\{s}[38;5;33m / ___ |/ /___ / _, _// /_/ // /_/ // /___ / /___  {s}[0m
        \\{s}[38;5;27m/_/  |_/_____//_/ |_| \____/ \____//_____//_____/  {s}[0m
        \\
        \\  {s}[1mAerogel Packager{s}[0m v{s} {s}[90m•{s}[0m Built with {s}[38;5;214mZig {s}{s}[0m
        \\
    , .{
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc,
        esc, esc, AEROGEL_VERSION, esc, esc, esc, builtin.zig_version_string, esc,
    });
}

pub fn main(init: std.process.Init) !void {
    printBanner();
    const allocator = init.gpa;

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    var args_list = std.array_list.Managed([]const u8).init(allocator);
    defer args_list.deinit();
    while (args_iter.next()) |a| try args_list.append(a);
    const args = args_list.items;

    const app_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    if (app_args.len == 0) {
        printUsage();
        return;
    }

    var config_path: ?[]const u8 = null;
    var variant: ?[]const u8 = null;
    var working_dir: ?[]const u8 = null;
    var build_package: ?[]const u8 = null;
    var aerogel_binary: ?[]const u8 = null;
    var inspect_path: ?[]const u8 = null;
    var unpack_path: ?[]const u8 = null;
    var unpack_out_dir: ?[]const u8 = null;
    var is_debug: bool = false;
    var skip_upx: bool = false;
    var ignore_files = std.array_list.Managed([]const u8).init(allocator);
    defer ignore_files.deinit();

    var i: usize = 0;
    while (i < app_args.len) : (i += 1) {
        const a = app_args[i];
        if ((std.mem.eql(u8, a, "--config") or std.mem.eql(u8, a, "-c")) and i + 1 < app_args.len) {
            config_path = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            config_path = a["--config=".len..];
        } else if ((std.mem.eql(u8, a, "--variant") or std.mem.eql(u8, a, "-v")) and i + 1 < app_args.len) {
            variant = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--variant=")) {
            variant = a["--variant=".len..];
        } else if ((std.mem.eql(u8, a, "--debug") or std.mem.eql(u8, a, "-g"))) {
            is_debug = true;
            skip_upx = true;
        } else if (std.mem.eql(u8, a, "--no-upx") or std.mem.eql(u8, a, "--skip-upx")) {
            skip_upx = true;
        } else if ((std.mem.eql(u8, a, "--workingDir") or std.mem.eql(u8, a, "--workingDirectory") or std.mem.eql(u8, a, "-w")) and i + 1 < app_args.len) {
            working_dir = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--workingDir=")) {
            working_dir = a["--workingDir=".len..];
        } else if (std.mem.startsWith(u8, a, "--workingDirectory=")) {
            working_dir = a["--workingDirectory=".len..];
        } else if ((std.mem.eql(u8, a, "--buildPackage") or std.mem.eql(u8, a, "--build") or std.mem.eql(u8, a, "-o")) and i + 1 < app_args.len) {
            build_package = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--buildPackage=")) {
            build_package = a["--buildPackage=".len..];
        } else if (std.mem.startsWith(u8, a, "--build=")) {
            build_package = a["--build=".len..];
        } else if ((std.mem.eql(u8, a, "--aerogelBinary") or std.mem.eql(u8, a, "--binary") or std.mem.eql(u8, a, "-b")) and i + 1 < app_args.len) {
            aerogel_binary = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--aerogelBinary=")) {
            aerogel_binary = a["--aerogelBinary=".len..];
        } else if (std.mem.startsWith(u8, a, "--binary=")) {
            aerogel_binary = a["--binary=".len..];
        } else if ((std.mem.eql(u8, a, "--inspect") or std.mem.eql(u8, a, "-i") or std.mem.eql(u8, a, "inspect")) and i + 1 < app_args.len) {
            inspect_path = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--inspect=")) {
            inspect_path = a["--inspect=".len..];
        } else if ((std.mem.eql(u8, a, "--unpack") or std.mem.eql(u8, a, "-u") or std.mem.eql(u8, a, "unpack")) and i + 1 < app_args.len) {
            unpack_path = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--unpack=")) {
            unpack_path = a["--unpack=".len..];
        } else if ((std.mem.eql(u8, a, "--outputDir") or std.mem.eql(u8, a, "--outDir")) and i + 1 < app_args.len) {
            unpack_out_dir = app_args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--outputDir=")) {
            unpack_out_dir = a["--outputDir=".len..];
        } else if ((std.mem.eql(u8, a, "--ignoreFile") or std.mem.eql(u8, a, "--ignore")) and i + 1 < app_args.len) {
            try ignore_files.append(app_args[i + 1]);
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--ignoreFile=")) {
            try ignore_files.append(a["--ignoreFile=".len..]);
        } else if (std.mem.startsWith(u8, a, "--ignore=")) {
            try ignore_files.append(a["--ignore=".len..]);
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "help")) {
            printUsage();
            return;
        } else {
            // Positional argument shorthand
            if (inspect_path == null and unpack_path == null and build_package == null) {
                if (std.mem.endsWith(u8, a, "-package") or std.mem.endsWith(u8, a, "-app")) {
                    inspect_path = a;
                }
            }
        }
    }

    if (inspect_path) |ip| {
        try inspectPackage(allocator, init.io, ip);
        return;
    }

    if (unpack_path) |up| {
        try unpackPackage(allocator, init.io, up, unpack_out_dir);
        return;
    }

    if (build_package) |out| {
        if (config_path == null) {
            const candidates = [_][]const u8{
                "aerogel.cfg.json",
                "config.json",
            };
            for (candidates) |cand| {
                var check_buf: [std.fs.max_path_bytes]u8 = undefined;
                const target_path = if (working_dir) |wd|
                    std.fmt.bufPrint(&check_buf, "{s}/{s}", .{ wd, cand }) catch cand
                else
                    cand;
                if (std.Io.Dir.cwd().access(init.io, target_path, .{})) |_| {
                    config_path = cand;
                    break;
                } else |_| {}
            }
        }

        if (config_path == null) {
            log_mod.logger.err("Packaging requires --config <path> (could not find aerogel.cfg.json)", .{});
            printUsage();
            return error.MissingConfig;
        }
        var auto_bin_buf: ?[]const u8 = null;
        defer if (auto_bin_buf) |b| allocator.free(b);

        const bin = aerogel_binary orelse blk: {
            if (findDefaultAerogelBinary(allocator, init.io, is_debug)) |found| {
                auto_bin_buf = found;
                log_mod.logger.info("Using {s} runtime binary: {s}", .{ if (is_debug) "debug" else "release-small", found });
                break :blk found;
            }
            log_mod.logger.err("Packaging requires --aerogelBinary <path> (could not auto-find aerogel binary)", .{});
            printUsage();
            return error.MissingArg;
        };

        var resolved_config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var resolved_config_path = config_path.?;
        if (working_dir) |wd| {
            if (!std.fs.path.isAbsolute(config_path.?)) {
                const exists_direct = if (std.Io.Dir.cwd().access(init.io, config_path.?, .{})) |_| true else |_| false;
                if (!exists_direct) {
                    resolved_config_path = std.fmt.bufPrint(&resolved_config_path_buf, "{s}/{s}", .{ wd, config_path.? }) catch config_path.?;
                }
            }
        }

        const var_name = variant orelse "package";
        var cfg = try config_mod.Config.fromFile(allocator, init.io, resolved_config_path, var_name);
        defer cfg.deinit();

        const app_dir = cfg.appDirectory orelse {
            log_mod.logger.err("Config missing appDirectory for packaging", .{});
            return error.MissingConfig;
        };
        const cfg_text = try cfg.toJson(allocator);
        defer allocator.free(cfg_text);

        const lib = if (cfg.loadLibrary) |ll| if (ll.len > 0) ll[0] else null else null;
        if (lib == null) {
            log_mod.logger.err("Config missing loadLibrary for packaging", .{});
            return error.MissingConfig;
        }

        const resolved_lib = if (working_dir) |wd|
            (if (!std.fs.path.isAbsolute(lib.?)) try std.fs.path.join(allocator, &[_][]const u8{ wd, lib.? }) else try allocator.dupe(u8, lib.?))
        else
            try allocator.dupe(u8, lib.?);
        defer allocator.free(resolved_lib);

        const resolved_app_dir = if (working_dir) |wd|
            (if (!std.fs.path.isAbsolute(app_dir)) try std.fs.path.join(allocator, &[_][]const u8{ wd, app_dir }) else try allocator.dupe(u8, app_dir))
        else
            try allocator.dupe(u8, app_dir);
        defer allocator.free(resolved_app_dir);

        try createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, skip_upx);
        return;
    }

    printUsage();
}

fn findDefaultAerogelBinary(allocator: std.mem.Allocator, io: std.Io, is_debug: bool) ?[]const u8 {
    const debug_candidates = [_][]const u8{
        "zig-out/bin/aerogel-debug",
        "../zig-out/bin/aerogel-debug",
        "aerogel-debug",
        "zig-out/bin/aerogel",
        "../zig-out/bin/aerogel",
        "aerogel",
    };
    const prod_candidates = [_][]const u8{
        "zig-out/bin/aerogel-prod",
        "../zig-out/bin/aerogel-prod",
        "aerogel-prod",
        "zig-out/bin/aerogel",
        "../zig-out/bin/aerogel",
        "aerogel",
    };
    const candidates = if (is_debug) &debug_candidates else &prod_candidates;
    for (candidates) |c| {
        if (std.Io.Dir.cwd().access(io, c, .{})) |_| {
            return allocator.dupe(u8, c) catch null;
        } else |_| {}
    }
    return null;
}

fn printUsage() void {
    std.debug.print(
        \\aerogel-packager — standalone self-extracting packaging tool (no libc)
        \\
        \\Commands & Usage:
        \\  # 1. Build a self-extracting package with solid gzip/deflate compression:
        \\  aerogel-packager --config <path> --buildPackage <out> [--aerogelBinary <bin>] [--workingDir <dir>]
        \\
        \\  # 2. Inspect a package (solid tar archive tree, sizes, gzip ratio):
        \\  aerogel-packager --inspect <package_path>
        \\
        \\  # 3. Unpack / extract all contents of a package:
        \\  aerogel-packager --unpack <package_path> [--outputDir <dir>]
        \\
        \\Options:
        \\  --config, -c <path>        Path to app config file (.json)
        \\  --variant, -v <name>       Config variant to use (defaults to "package")
        \\  --debug, -g                Use aerogel-debug and skip UPX compression
        \\  --no-upx, --skip-upx       Skip UPX compression of host binary
        \\  --workingDir, -w <dir>     Base working directory
        \\  --aerogelBinary, -b <path> Aerogel runtime executable to prepend (defaults to aerogel-prod)
        \\  --buildPackage, -o <out>   Output path for the self-extracting package
        \\  --inspect, -i <path>       Inspect and print package contents tree
        \\  --unpack, -u <path>        Extract all files from a package
        \\  --outputDir <dir>          Target directory for unpacking (defaults to ./<name>-unpacked)
        \\  --ignoreFile <path>        Additional .gitignore-style ignore file
        \\  --help, -h                 Display this help text
        \\
    , .{});
}

pub fn createPackage(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    aerogel_binary: []const u8,
    native_lib: []const u8,
    frontend_dir: []const u8,
    config_json: []const u8,
    output_path: []const u8,
    custom_ignore_files: []const []const u8,
    skip_upx: bool,
) !void {
    var ignore_list = ignore_mod.IgnoreList.init(allocator);
    defer ignore_list.deinit();

    try ignore_list.addContent(
        \\.git/
        \\.github/
        \\node_modules/
        \\native/
        \\.zig-cache/
        \\zig-out/
        \\builddir/
        \\dist-native/
        \\*.map
        \\*.o
        \\*.a
        \\*.so
        \\*.dylib
        \\*.dll
        \\*.ninja
        \\.ninja_*
        \\meson-*
        \\compile_commands.json
        \\.gitignore
        \\.aerogelignore
    );

    var gitignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&gitignore_buf, "{s}/.gitignore", .{frontend_dir})) |gp| {
        ignore_list.addFile(io, gp) catch {};
    } else |_| {}

    var aerogelignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&aerogelignore_buf, "{s}/.aerogelignore", .{frontend_dir})) |ap| {
        ignore_list.addFile(io, ap) catch {};
    } else |_| {}

    for (custom_ignore_files) |cif| {
        ignore_list.addFile(io, cif) catch {};
    }

    const FileEntry = struct {
        name: []const u8,
        content: []const u8,
        mode: u32 = 0o644,
    };
    var files = std.array_list.Managed(FileEntry).init(allocator);
    defer files.deinit();

    var owned_buffers = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (owned_buffers.items) |b| allocator.free(b);
        owned_buffers.deinit();
    }
    var owned_names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (owned_names.items) |n| allocator.free(n);
        owned_names.deinit();
    }

    // 1. Native library
    {
        const native_data = try std.Io.Dir.cwd().readFileAlloc(io, native_lib, allocator, .limited(100 * 1024 * 1024));
        const name_raw = try std.fmt.allocPrint(allocator, "native/{s}", .{std.fs.path.basename(native_lib)});
        try owned_names.append(name_raw);
        try owned_buffers.append(native_data);
        try files.append(.{ .name = name_raw, .content = native_data, .mode = 0o755 });
    }

    // 2. Frontend assets
    {
        var dir = try std.Io.Dir.cwd().openDir(io, frontend_dir, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (ignore_list.isIgnored(entry.path, false)) continue;
            const data = dir.readFileAlloc(io, entry.path, allocator, .limited(100 * 1024 * 1024)) catch continue;
            try owned_buffers.append(data);
            const name_dupe = try allocator.dupe(u8, entry.path);
            for (name_dupe) |*c| {
                if (c.* == '\\') c.* = '/';
            }
            try owned_names.append(name_dupe);
            try files.append(.{ .name = name_dupe, .content = data, .mode = 0o644 });
        }
    }

    // 3. Embedded config
    {
        const name = try allocator.dupe(u8, "config");
        try owned_names.append(name);
        const data = try allocator.dupe(u8, config_json);
        try owned_buffers.append(data);
        try files.append(.{ .name = name, .content = data, .mode = 0o644 });
    }

    // Build tar stream with std.tar.Writer
    var tar_out: std.Io.Writer.Allocating = .init(allocator);
    defer tar_out.deinit();

    var tar_writer: std.tar.Writer = .{ .underlying_writer = &tar_out.writer };
    for (files.items) |f| {
        try tar_writer.writeFileBytes(f.name, f.content, .{ .mode = f.mode });
    }
    try tar_writer.finishPedantically();
    const tar_data = try tar_out.toOwnedSlice();
    defer allocator.free(tar_data);

    // Compress solid tar stream with Gzip/Deflate
    const compressed_payload = try compressPayload(allocator, tar_data);
    defer allocator.free(compressed_payload);

    // Assembly & UPX Compression
    const raw_bin_data = try std.Io.Dir.cwd().readFileAlloc(io, aerogel_binary, allocator, .unlimited);
    defer allocator.free(raw_bin_data);

    var upx_compressed_bin: ?[]u8 = null;
    if (!skip_upx) {
        upx_compressed_bin = tryUpxCompress(allocator, io, environ_map, aerogel_binary, raw_bin_data) catch null;
    } else {
        log_mod.logger.info("Skipping UPX compression (--debug or --no-upx enabled)", .{});
    }
    defer if (upx_compressed_bin) |ub| allocator.free(ub);

    const bin_data = if (upx_compressed_bin) |ub| ub else raw_bin_data;
    const is_upx = upx_compressed_bin != null;

    var out = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer out.close(io);
    try out.writeStreamingAll(io, bin_data);
    try out.writeStreamingAll(io, compressed_payload);

    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, compressed_payload.len, .little);
    try out.writeStreamingAll(io, &len_buf);
    try out.writeStreamingAll(io, package_mod.MAGIC_TRAILER);

    if (builtin.os.tag != .windows) {
        out.setPermissions(io, .executable_file) catch {};
    }

    // Detailed Report with Unicode Box Drawing & File Type Colors
    std.debug.print("\n" ++ C_DIM ++ BOX_FULL_TOP ++ "\n" ++ C_RESET, .{});
    std.debug.print(C_DIM ++ "│" ++ C_RESET ++ "{s:>42}" ++ C_BOLD ++ C_BRIGHT_CYAN ++ "{s}" ++ C_RESET ++ "{s:>43}" ++ C_DIM ++ "│\n" ++ C_RESET, .{ "", "AEROGEL PACKAGE REPORT", "" });
    std.debug.print(C_DIM ++ BOX_FULL_SEP ++ "\n" ++ C_RESET, .{});
    std.debug.print(C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<36} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>9} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<8} " ++ C_DIM ++ "│\n" ++ C_RESET, .{ "File", "Original", "Compressed", "Saved", "Type", "Mode" });
    std.debug.print(C_DIM ++ BOX_HEADER_SEP ++ "\n" ++ C_RESET, .{});

    var total_uncompressed: u64 = 0;
    for (files.items) |f| {
        total_uncompressed += f.content.len;
    }

    for (files.items) |f| {
        var buf_u: [32]u8 = undefined;
        const str_u = formatBytes(&buf_u, f.content.len);

        const comp_bytes = compress_mod.tryCompressGzip(allocator, f.content);
        const comp_len = if (comp_bytes) |cb| cb.len else f.content.len;
        defer if (comp_bytes) |cb| allocator.free(cb);

        var buf_c: [32]u8 = undefined;
        const str_c = formatBytes(&buf_c, comp_len);

        const f_savings = if (f.content.len > comp_len)
            (@as(f64, @floatFromInt(f.content.len - comp_len)) / @as(f64, @floatFromInt(f.content.len))) * 100.0
        else
            0.0;

        var buf_sav: [32]u8 = undefined;
        const str_sav = if (f_savings > 0.0)
            std.fmt.bufPrint(&buf_sav, "-{d:.1}%", .{f_savings}) catch "-"
        else
            "0.0%";

        const cat_str = mime.getFileCategory(f.name);
        var buf_mode: [16]u8 = undefined;
        const str_mode = std.fmt.bufPrint(&buf_mode, "0o{o:0>3}", .{f.mode}) catch "0o644";

        var name_buf: [64]u8 = undefined;
        const disp_name = formatTruncatedName(&name_buf, f.name, 36);
        const file_col = mime.getFileColor(f.name);

        std.debug.print(
            C_DIM ++ "│" ++ C_RESET ++ " {s}{s:<36}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " {s:>12} " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_WHITE ++ "{s:>12}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_BRIGHT_GREEN ++ "{s:>9}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_CYAN ++ "{s:<12}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_GRAY ++ "{s:<8}" ++ C_RESET ++ " " ++
                C_DIM ++ "│\n" ++ C_RESET,
            .{ file_col, disp_name, str_u, str_c, str_sav, cat_str, str_mode },
        );
    }

    std.debug.print(C_DIM ++ BOX_MID_SEP ++ "\n" ++ C_RESET, .{});

    var buf_total_u: [32]u8 = undefined;
    var buf_total_comp: [32]u8 = undefined;
    var buf_bin: [32]u8 = undefined;
    var buf_out: [32]u8 = undefined;

    const str_tot_u = formatBytes(&buf_total_u, total_uncompressed);
    const str_tot_comp = formatBytes(&buf_total_comp, compressed_payload.len);
    const str_bin = formatBytes(&buf_bin, bin_data.len);
    const total_pkg_len = bin_data.len + compressed_payload.len + 16;
    const str_out = formatBytes(&buf_out, total_pkg_len);

    const total_savings = if (total_uncompressed > 0 and compressed_payload.len < total_uncompressed)
        (@as(f64, @floatFromInt(total_uncompressed - compressed_payload.len)) / @as(f64, @floatFromInt(total_uncompressed))) * 100.0
    else
        0.0;

    const total_orig_all = total_uncompressed + raw_bin_data.len;
    const overall_savings = if (total_orig_all > total_pkg_len)
        (@as(f64, @floatFromInt(total_orig_all - total_pkg_len)) / @as(f64, @floatFromInt(total_orig_all))) * 100.0
    else
        0.0;

    var buf_tot_orig: [32]u8 = undefined;
    const str_tot_orig = formatBytes(&buf_tot_orig, total_orig_all);
    var buf_overall_sav: [64]u8 = undefined;
    const str_overall_sav = std.fmt.bufPrint(&buf_overall_sav, "(-{d:.1}% total footprint reduction)", .{overall_savings}) catch "";

    var buf_entries_extra: [64]u8 = undefined;
    const str_entries_extra = std.fmt.bufPrint(&buf_entries_extra, "({d} files uncompressed)", .{files.items.len}) catch "";
    printSummaryRow("Payload (Original Size):", C_BOLD, str_tot_u, C_WHITE, str_entries_extra, C_GRAY);

    var buf_sav_extra: [64]u8 = undefined;
    const str_sav_extra = std.fmt.bufPrint(&buf_sav_extra, "(-{d:.1}% solid gzip level 9 compression)", .{total_savings}) catch "";
    printSummaryRow("Payload (Compressed Size):", C_BOLD, str_tot_comp, C_WHITE, str_sav_extra, C_BRIGHT_GREEN);

    if (is_upx) {
        var buf_raw: [32]u8 = undefined;
        var buf_extra: [64]u8 = undefined;
        const str_raw = formatBytes(&buf_raw, raw_bin_data.len);
        const upx_sav = if (raw_bin_data.len > bin_data.len)
            (@as(f64, @floatFromInt(raw_bin_data.len - bin_data.len)) / @as(f64, @floatFromInt(raw_bin_data.len))) * 100.0
        else
            0.0;
        const str_extra = std.fmt.bufPrint(&buf_extra, "(from {s} original, -{d:.1}%)", .{ str_raw, upx_sav }) catch "";
        printSummaryRow("Host Binary (UPX compressed):", C_BOLD, str_bin, C_BRIGHT_GREEN, str_extra, C_GRAY);
    } else {
        printSummaryRow("Host Binary (Original):", C_BOLD, str_bin, C_WHITE, "(UPX not used)", C_YELLOW);
    }

    printSummaryRow("Total Original Size:", C_BOLD, str_tot_orig, C_WHITE, "(Uncompressed Payload + Host Binary)", C_GRAY);
    printSummaryRow("Total Package Size:", C_BOLD ++ C_BRIGHT_CYAN, str_out, C_BOLD ++ C_BRIGHT_GREEN, str_overall_sav, C_BRIGHT_GREEN);
    printSummaryRow("Output Path:", C_BOLD, output_path, C_CYAN, "", "");
    std.debug.print(C_DIM ++ BOX_BOT ++ "\n\n" ++ C_RESET, .{});
}

pub fn inspectPackage(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
    defer allocator.free(bytes);

    var reader = package_mod.PackageReader.openBytes(allocator, bytes) catch |err| {
        log_mod.logger.err("Failed to open package '{s}': {any}", .{ path, err });
        return err;
    };
    defer reader.deinit();

    std.debug.print("\n" ++ C_DIM ++ BOX_FULL_TOP ++ "\n" ++ C_RESET, .{});
    std.debug.print(C_DIM ++ "│" ++ C_RESET ++ "{s:>40}" ++ C_BOLD ++ C_BRIGHT_CYAN ++ "{s}" ++ C_RESET ++ "{s:>41}" ++ C_DIM ++ "│\n" ++ C_RESET, .{ "", "AEROGEL PACKAGE INSPECT", "" });
    std.debug.print(C_DIM ++ BOX_FULL_SEP ++ "\n" ++ C_RESET, .{});
    std.debug.print(C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<36} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:>9} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<12} " ++ C_DIM ++ "│" ++ C_RESET ++ C_BOLD ++ " {s:<8} " ++ C_DIM ++ "│\n" ++ C_RESET, .{ "File Entry", "Original", "Compressed", "Saved", "Type", "Mode" });
    std.debug.print(C_DIM ++ BOX_HEADER_SEP ++ "\n" ++ C_RESET, .{});

    var total_uncompressed: u64 = 0;
    for (reader.entries) |e| {
        total_uncompressed += e.content.len;
    }

    for (reader.entries) |e| {
        var buf_u: [32]u8 = undefined;
        const str_u = formatBytes(&buf_u, e.content.len);

        const comp_bytes = compress_mod.tryCompressGzip(allocator, e.content);
        const comp_len = if (comp_bytes) |cb| cb.len else e.content.len;
        defer if (comp_bytes) |cb| allocator.free(cb);

        var buf_c: [32]u8 = undefined;
        const str_c = formatBytes(&buf_c, comp_len);

        const f_savings = if (e.content.len > comp_len)
            (@as(f64, @floatFromInt(e.content.len - comp_len)) / @as(f64, @floatFromInt(e.content.len))) * 100.0
        else
            0.0;

        var buf_sav: [32]u8 = undefined;
        const str_sav = if (f_savings > 0.0)
            std.fmt.bufPrint(&buf_sav, "-{d:.1}%", .{f_savings}) catch "-"
        else
            "0.0%";

        const cat_str = mime.getFileCategory(e.name);
        var buf_mode: [16]u8 = undefined;
        const str_mode = std.fmt.bufPrint(&buf_mode, "0o{o:0>3}", .{e.mode}) catch "0o644";

        var name_buf: [64]u8 = undefined;
        const disp_name = formatTruncatedName(&name_buf, e.name, 36);
        const file_col = mime.getFileColor(e.name);

        std.debug.print(
            C_DIM ++ "│" ++ C_RESET ++ " {s}{s:<36}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " {s:>12} " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_WHITE ++ "{s:>12}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_BRIGHT_GREEN ++ "{s:>9}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_CYAN ++ "{s:<12}" ++ C_RESET ++ " " ++
                C_DIM ++ "│" ++ C_RESET ++ " " ++ C_GRAY ++ "{s:<8}" ++ C_RESET ++ " " ++
                C_DIM ++ "│\n" ++ C_RESET,
            .{ file_col, disp_name, str_u, str_c, str_sav, cat_str, str_mode },
        );
    }

    std.debug.print(C_DIM ++ BOX_MID_SEP ++ "\n" ++ C_RESET, .{});

    const payload_slice = package_mod.getPayload(bytes) catch bytes;
    const host_bin_size = if (bytes.len > payload_slice.len + 16) bytes.len - payload_slice.len - 16 else 0;

    var buf_total_u: [32]u8 = undefined;
    var buf_total_comp: [32]u8 = undefined;
    var buf_file_sz: [32]u8 = undefined;
    var buf_host: [32]u8 = undefined;

    const str_tot_u = formatBytes(&buf_total_u, total_uncompressed);
    const str_tot_comp = formatBytes(&buf_total_comp, payload_slice.len);
    const str_file_sz = formatBytes(&buf_file_sz, bytes.len);
    const str_host = formatBytes(&buf_host, host_bin_size);

    const total_savings = if (total_uncompressed > 0 and payload_slice.len < total_uncompressed)
        (@as(f64, @floatFromInt(total_uncompressed - payload_slice.len)) / @as(f64, @floatFromInt(total_uncompressed))) * 100.0
    else
        0.0;

    printSummaryRow("Host Binary (approx):", C_BOLD, str_host, C_WHITE, "", "");

    var buf_entries_extra: [64]u8 = undefined;
    const str_entries_extra = std.fmt.bufPrint(&buf_entries_extra, "({d} files uncompressed)", .{reader.entries.len}) catch "";
    printSummaryRow("Payload (Original Size):", C_BOLD, str_tot_u, C_WHITE, str_entries_extra, C_GRAY);

    var buf_sav_extra: [64]u8 = undefined;
    const str_sav_extra = std.fmt.bufPrint(&buf_sav_extra, "(-{d:.1}% solid gzip compression)", .{total_savings}) catch "";
    printSummaryRow("Payload (Compressed Size):", C_BOLD, str_tot_comp, C_WHITE, str_sav_extra, C_BRIGHT_GREEN);

    printSummaryRow("Total Package Size:", C_BOLD ++ C_BRIGHT_CYAN, str_file_sz, C_BOLD ++ C_BRIGHT_GREEN, "", "");

    var buf_entries: [32]u8 = undefined;
    const str_entries = std.fmt.bufPrint(&buf_entries, "{d}", .{reader.entries.len}) catch "?";
    printSummaryRow("Total Entries:", C_BOLD, str_entries, C_CYAN, "", "");
    std.debug.print(C_DIM ++ BOX_BOT ++ "\n\n" ++ C_RESET, .{});
}

pub fn unpackPackage(allocator: std.mem.Allocator, io: std.Io, package_path: []const u8, output_dir_opt: ?[]const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, package_path, allocator, .limited(500 * 1024 * 1024));
    defer allocator.free(bytes);

    var reader = package_mod.PackageReader.openBytes(allocator, bytes) catch |err| {
        log_mod.logger.err("Failed to open package '{s}': {any}", .{ package_path, err });
        return err;
    };
    defer reader.deinit();

    var default_out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_name = std.fs.path.basename(package_path);
    const out_dir = if (output_dir_opt) |od|
        od
    else
        (std.fmt.bufPrint(&default_out_buf, "./{s}-unpacked", .{base_name}) catch "./unpacked");

    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    var target_dir = try std.Io.Dir.cwd().openDir(io, out_dir, .{});
    defer target_dir.close(io);

    std.debug.print("\n" ++ C_BOLD ++ C_BRIGHT_CYAN ++ "=== Unpacking {s} -> {s} ===" ++ C_RESET ++ "\n", .{ package_path, out_dir });

    for (reader.entries) |e| {
        // Ensure parent directory exists
        if (std.fs.path.dirname(e.name)) |dir_part| {
            if (dir_part.len > 0) {
                target_dir.createDirPath(io, dir_part) catch {};
            }
        }

        var out_file = try target_dir.createFile(io, e.name, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, e.content);

        if (builtin.os.tag != .windows) {
            if ((e.mode & 0o111) != 0 or std.mem.startsWith(u8, e.name, "native/") or std.mem.endsWith(u8, e.name, ".so") or std.mem.endsWith(u8, e.name, ".dll")) {
                out_file.setPermissions(io, .executable_file) catch {};
            }
        }

        var buf_sz: [32]u8 = undefined;
        std.debug.print("  " ++ C_GREEN ++ "✓" ++ C_RESET ++ " extracted: {s:<42} " ++ C_DIM ++ "({s})" ++ C_RESET ++ "\n", .{ e.name, formatBytes(&buf_sz, e.content.len) });
    }

    std.debug.print("\n" ++ C_BOLD ++ C_BRIGHT_GREEN ++ "✓ Successfully unpacked {d} file(s) into {s}" ++ C_RESET ++ "\n\n", .{ reader.entries.len, out_dir });
}
