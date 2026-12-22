//! `aerogel-tool`: the development and packaging command line.

const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("../config.zig");
const log_mod = @import("../util/log.zig");
const pack = @import("pack.zig");
const typegen = @import("typegen.zig");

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
        \\  {s}[1mAerogel Tool{s}[0m v{s} {s}[90m•{s}[0m Built with {s}[38;5;214mZig {s}{s}[0m
        \\
    , .{
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        esc,                        esc,
        AEROGEL_VERSION,            esc,
        esc,                        esc,
        builtin.zig_version_string, esc,
    });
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
        \\aerogel-tool — unified Aerogel development & packaging CLI
        \\
        \\Commands:
        \\  types     Generate TypeScript types from a compiled native library
        \\  package   Build a self-extracting single-file package
        \\  inspect   Inspect package contents tree and compression stats
        \\  unpack    Extract all files from a package
        \\
        \\Usage:
        \\  # Generate TypeScript types from a native library:
        \\  aerogel-tool types --library <path.so> --output <aerogel-types.ts>
        \\
        \\  # Build a self-extracting package with solid gzip compression:
        \\  aerogel-tool package --config <path> --buildPackage <out> [--aerogelBinary <bin>] [--workingDir <dir>]
        \\
        \\  # Inspect a package (solid tar archive tree, sizes, gzip ratio):
        \\  aerogel-tool inspect <package_path>
        \\
        \\  # Unpack / extract all contents of a package:
        \\  aerogel-tool unpack <package_path> [--outputDir <dir>]
        \\
        \\Options (types):
        \\  --library <path>     Path to compiled native library (.so/.dll/.dylib)
        \\  --output <path>      Output path for TypeScript types file
        \\  --dump-schema        Also dump JSON schema to stderr
        \\
        \\Options (package):
        \\  --config, -c <path>        Path to app config file (.json)
        \\  --variant, -v <name>       Config variant to use (defaults to "package")
        \\  --debug, -g                Use aerogel-debug and skip UPX compression
        \\  --no-upx, --skip-upx       Skip UPX compression of host binary
        \\  --workingDir, -w <dir>     Base working directory
        \\  --aerogelBinary, -b <path> Aerogel runtime executable to prepend
        \\  --buildPackage, -o <out>   Output path for the self-extracting package
        \\
        \\Options (inspect/unpack):
        \\  --inspect, -i <path>  Inspect and print package contents tree
        \\  --unpack, -u <path>   Extract all files from a package
        \\  --outputDir <dir>     Target directory for unpacking
        \\
        \\  --help, -h            Display this help text
        \\
    , .{});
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

    // Check for `types` subcommand
    if (std.mem.eql(u8, app_args[0], "types")) {
        var library_path: ?[]const u8 = null;
        var output_path: ?[]const u8 = null;
        var dump_schema: bool = false;
        var i: usize = 1;
        while (i < app_args.len) : (i += 1) {
            const a = app_args[i];
            if ((std.mem.eql(u8, a, "--library") or std.mem.eql(u8, a, "-l")) and i + 1 < app_args.len) {
                library_path = app_args[i + 1];
                i += 1;
            } else if (std.mem.startsWith(u8, a, "--library=")) {
                library_path = a["--library=".len..];
            } else if ((std.mem.eql(u8, a, "--output") or std.mem.eql(u8, a, "-o")) and i + 1 < app_args.len) {
                output_path = app_args[i + 1];
                i += 1;
            } else if (std.mem.startsWith(u8, a, "--output=")) {
                output_path = a["--output=".len..];
            } else if (std.mem.eql(u8, a, "--dump-schema")) {
                dump_schema = true;
            } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                printUsage();
                return;
            }
        }
        const lib = library_path orelse {
            log_mod.logger.err("types command requires --library <path>", .{});
            printUsage();
            return error.MissingArg;
        };
        const out = output_path orelse {
            log_mod.logger.err("types command requires --output <path>", .{});
            printUsage();
            return error.MissingArg;
        };
        try typegen.generateTypes(allocator, init.io, lib, out, dump_schema);
        return;
    }

    // Legacy / other subcommands: package, inspect, unpack (also via flags)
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

    // Determine start index (skip subcommand if given)
    var start: usize = 0;
    if (std.mem.eql(u8, app_args[0], "package") or
        std.mem.eql(u8, app_args[0], "inspect") or
        std.mem.eql(u8, app_args[0], "unpack"))
    {
        start = 1;
        // Map subcommand to expected behaviour
        if (std.mem.eql(u8, app_args[0], "inspect") and app_args.len > 1 and !std.mem.startsWith(u8, app_args[1], "-")) {
            inspect_path = app_args[1];
            start = 2;
        } else if (std.mem.eql(u8, app_args[0], "unpack") and app_args.len > 1 and !std.mem.startsWith(u8, app_args[1], "-")) {
            unpack_path = app_args[1];
            start = 2;
        }
    }

    var i: usize = start;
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
            // Positional argument shorthand for inspect
            if (inspect_path == null and unpack_path == null and build_package == null) {
                if (std.mem.endsWith(u8, a, "-package") or std.mem.endsWith(u8, a, "-app")) {
                    inspect_path = a;
                }
            }
        }
    }

    if (inspect_path) |ip| {
        try pack.inspectPackage(allocator, init.io, ip);
        return;
    }

    if (unpack_path) |up| {
        try pack.unpackPackage(allocator, init.io, up, unpack_out_dir);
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

        try pack.createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, skip_upx);
        return;
    }

    printUsage();
}
