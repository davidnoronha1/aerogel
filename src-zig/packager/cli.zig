//! `aerogel-tool`: the development and packaging command line.

const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("../config.zig");
const log_mod = @import("../util/log.zig");
const pack = @import("pack.zig");
const typegen = @import("typegen.zig");
const banner = @import("../banner.zig");
const cli_args = @import("../cli_args.zig");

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
    banner.print("Aerogel Tool");
    const allocator = init.gpa;

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    _ = args_iter.next(); // skip argv[0]
    const command = args_iter.next() orelse {
        printUsage();
        return;
    };

    // Check for `types` subcommand
    if (std.mem.eql(u8, command, "types")) {
        var library_path: ?[]const u8 = null;
        var output_path: ?[]const u8 = null;
        var dump_schema: bool = false;
        while (args_iter.next()) |a| {
            if (cli_args.value(&args_iter, a, &.{ "--library", "-l" })) |v| {
                library_path = v orelse library_path;
            } else if (cli_args.value(&args_iter, a, &.{ "--output", "-o" })) |v| {
                output_path = v orelse output_path;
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

    // The first argument is a subcommand or already an option.
    var pending: ?[]const u8 = command;
    if (std.mem.eql(u8, command, "package")) {
        pending = null;
    } else if (std.mem.eql(u8, command, "inspect") or std.mem.eql(u8, command, "unpack")) {
        pending = null;
        if (args_iter.next()) |second| {
            if (std.mem.startsWith(u8, second, "-")) {
                pending = second;
            } else if (std.mem.eql(u8, command, "inspect")) {
                inspect_path = second;
            } else {
                unpack_path = second;
            }
        }
    }

    while (pending orelse args_iter.next()) |a| {
        pending = null;
        if (cli_args.value(&args_iter, a, &.{ "--config", "-c" })) |v| {
            config_path = v orelse config_path;
        } else if (cli_args.value(&args_iter, a, &.{ "--variant", "-v" })) |v| {
            variant = v orelse variant;
        } else if (std.mem.eql(u8, a, "--debug") or std.mem.eql(u8, a, "-g")) {
            is_debug = true;
            skip_upx = true;
        } else if (std.mem.eql(u8, a, "--no-upx") or std.mem.eql(u8, a, "--skip-upx")) {
            skip_upx = true;
        } else if (cli_args.value(&args_iter, a, &.{ "--workingDir", "--workingDirectory", "-w" })) |v| {
            working_dir = v orelse working_dir;
        } else if (cli_args.value(&args_iter, a, &.{ "--buildPackage", "--build", "-o" })) |v| {
            build_package = v orelse build_package;
        } else if (cli_args.value(&args_iter, a, &.{ "--aerogelBinary", "--binary", "-b" })) |v| {
            aerogel_binary = v orelse aerogel_binary;
        } else if (cli_args.value(&args_iter, a, &.{ "--inspect", "-i", "inspect" })) |v| {
            inspect_path = v orelse inspect_path;
        } else if (cli_args.value(&args_iter, a, &.{ "--unpack", "-u", "unpack" })) |v| {
            unpack_path = v orelse unpack_path;
        } else if (cli_args.value(&args_iter, a, &.{ "--outputDir", "--outDir" })) |v| {
            unpack_out_dir = v orelse unpack_out_dir;
        } else if (cli_args.value(&args_iter, a, &.{ "--ignoreFile", "--ignore" })) |v| {
            if (v) |path| try ignore_files.append(path);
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
        if (config_path == null) config_path = config_mod.findDefaultName(init.io, working_dir);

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

        var path_arena = std.heap.ArenaAllocator.init(allocator);
        defer path_arena.deinit();
        const resolved_lib = try config_mod.pathIn(path_arena.allocator(), working_dir, lib.?);
        const resolved_app_dir = try config_mod.pathIn(path_arena.allocator(), working_dir, app_dir);

        try pack.createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items, skip_upx);
        return;
    }

    printUsage();
}
