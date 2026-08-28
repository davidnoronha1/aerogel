const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const zipper = @import("zipper.zig");
const zip_reader = @import("zip_reader.zig");
const ignore_mod = @import("util/ignore.zig");
const mime = @import("util/mime.zig");
const log_mod = @import("util/log.zig");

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

fn getTempDir(environ: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (environ.get("TEMP")) |v| return v;
        if (environ.get("TMP")) |v| return v;
        if (environ.get("LOCALAPPDATA")) |v| return v;
        return "C:\\Temp";
    }
    if (environ.get("TMPDIR")) |v| return v;
    if (environ.get("XDG_RUNTIME_DIR")) |v| return v;
    return "/tmp";
}

fn tryUpxCompress(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    bin_data: []const u8,
) !?[]u8 {
    const tmp_dir = getTempDir(environ_map);
    var tmp_dir_handle = std.Io.Dir.openDirAbsolute(io, tmp_dir, .{}) catch {
        return null;
    };
    defer tmp_dir_handle.close(io);

    const now_ns = std.Io.Clock.real.now(io).toNanoseconds();
    const tmp_in_name = try std.fmt.allocPrint(allocator, "aerogel-upx-in-{x}", .{now_ns});
    defer allocator.free(tmp_in_name);
    defer tmp_dir_handle.deleteFile(io, tmp_in_name) catch {};

    const tmp_out_name = try std.fmt.allocPrint(allocator, "aerogel-upx-out-{x}", .{now_ns});
    defer allocator.free(tmp_out_name);
    defer tmp_dir_handle.deleteFile(io, tmp_out_name) catch {};

    const tmp_in_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_dir, tmp_in_name });
    defer allocator.free(tmp_in_path);

    const tmp_out_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_dir, tmp_out_name });
    defer allocator.free(tmp_out_path);

    {
        var f = tmp_dir_handle.createFile(io, tmp_in_name, .{}) catch return null;
        defer f.close(io);
        f.writeStreamingAll(io, bin_data) catch return null;
    }

    const argv = [_][]const u8{ "upx", "--best", "-q", "-o", tmp_out_path, tmp_in_path };
    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .environ_map = environ_map,
    }) catch {
        std.debug.print("[UPX] 'upx' not found in PATH — skipping UPX binary compression (install upx for even smaller single-file binaries)\n", .{});
        return null;
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term.exited != 0) {
        std.debug.print("[UPX] 'upx' exited with code {d} — skipping UPX compression\n", .{res.term.exited});
        return null;
    }

    const compressed = tmp_dir_handle.readFileAlloc(io, tmp_out_name, allocator, .unlimited) catch return null;
    std.debug.print("[UPX] Successfully compressed runtime binary with UPX ({d} -> {d} bytes)\n", .{ bin_data.len, compressed.len });
    return compressed;
}

pub fn main(init: std.process.Init) !void {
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
    var working_dir: ?[]const u8 = null;
    var build_package: ?[]const u8 = null;
    var aerogel_binary: ?[]const u8 = null;
    var inspect_path: ?[]const u8 = null;
    var unpack_path: ?[]const u8 = null;
    var unpack_out_dir: ?[]const u8 = null;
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
            log_mod.logger.err("Packaging requires --config <path>", .{});
            printUsage();
            return error.MissingConfig;
        }
        var auto_bin_buf: ?[]const u8 = null;
        defer if (auto_bin_buf) |b| allocator.free(b);

        const bin = aerogel_binary orelse blk: {
            if (findDefaultAerogelBinary(allocator, init.io)) |found| {
                auto_bin_buf = found;
                log_mod.logger.info("Using release-small runtime binary: {s}", .{found});
                break :blk found;
            }
            log_mod.logger.err("Packaging requires --aerogelBinary <path> (could not auto-find aerogel-prod)", .{});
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

        var cfg = try config_mod.Config.fromFile(allocator, init.io, resolved_config_path);
        defer cfg.deinit();

        const app_dir = cfg.appDirectory orelse {
            log_mod.logger.err("Config missing appDirectory for packaging", .{});
            return error.MissingConfig;
        };
        const cfg_text = try std.Io.Dir.cwd().readFileAlloc(init.io, resolved_config_path, allocator, .limited(4 * 1024 * 1024));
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

        try createPackage(allocator, init.io, init.environ_map, bin, resolved_lib, resolved_app_dir, cfg_text, out, ignore_files.items);
        return;
    }

    printUsage();
}

fn findDefaultAerogelBinary(allocator: std.mem.Allocator, io: std.Io) ?[]const u8 {
    const candidates = [_][]const u8{
        "zig-out/bin/aerogel-prod",
        "../zig-out/bin/aerogel-prod",
        "zig-out/bin/aerogel",
        "../zig-out/bin/aerogel",
        "aerogel-prod",
        "aerogel",
    };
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
        \\  # 1. Build a self-extracting package (defaults to ReleaseSmall aerogel-prod binary):
        \\  aerogel-packager --config <path> --buildPackage <out> [--aerogelBinary <bin>] [--workingDir <dir>]
        \\
        \\  # 2. Inspect a package (file tree, sizes, compression ratios):
        \\  aerogel-packager --inspect <package_path>
        \\
        \\  # 3. Unpack / extract all contents of a package:
        \\  aerogel-packager --unpack <package_path> [--outputDir <dir>]
        \\
        \\Options:
        \\  --config, -c <path>        Path to app config file (.json or .zon)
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
) !void {
    var ignore_list = ignore_mod.IgnoreList.init(allocator);
    defer ignore_list.deinit();

    try ignore_list.addContent(
        \\.git/
        \\node_modules/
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

    var files = std.array_list.Managed(zipper.File).init(allocator);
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
        const method: std.zip.CompressionMethod = if (shouldDeflate(native_data)) .deflate else .store;
        try files.append(.{ .name = name_raw, .content = native_data, .compression = method });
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
            const method: std.zip.CompressionMethod = if (shouldDeflate(data)) .deflate else .store;
            try files.append(.{ .name = name_dupe, .content = data, .compression = method });
        }
    }

    // 3. Embedded config
    {
        const name = try allocator.dupe(u8, "config");
        try owned_names.append(name);
        const data = try allocator.dupe(u8, config_json);
        try owned_buffers.append(data);
        try files.append(.{ .name = name, .content = data, .compression = .store });
    }

    var total: usize = 22;
    for (files.items) |f| total += 30 + f.name.len + f.content.len + 46 + f.name.len + 1024;
    const buf = try allocator.alloc(u8, total);
    defer allocator.free(buf);

    const store = try allocator.alloc(zipper.FileStore, files.items.len);
    defer allocator.free(store);

    var writer = std.Io.Writer.fixed(buf);
    try zipper.writeZip(&writer, files.items, store, .{});
    const zip_bytes = writer.buffer[0..writer.end];

    // Assembly & UPX Compression
    const raw_bin_data = try std.Io.Dir.cwd().readFileAlloc(io, aerogel_binary, allocator, .unlimited);
    defer allocator.free(raw_bin_data);

    var upx_compressed_bin: ?[]u8 = null;
    if (environ_map) |env| {
        upx_compressed_bin = tryUpxCompress(allocator, io, env, raw_bin_data) catch null;
    }
    defer if (upx_compressed_bin) |ub| allocator.free(ub);

    const bin_data = if (upx_compressed_bin) |ub| ub else raw_bin_data;
    const is_upx = upx_compressed_bin != null;

    var out = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer out.close(io);
    try out.writeStreamingAll(io, bin_data);
    try out.writeStreamingAll(io, zip_bytes);
    if (builtin.os.tag != .windows) {
        out.setPermissions(io, .executable_file) catch {};
    }

    // Detailed Report
    std.debug.print("\n=== Aerogel Package Report ===\n", .{});
    std.debug.print("{s:<38} {s:>12} {s:>12}  {s:<7} {s:>8}\n", .{ "File", "Original", "Packaged", "Method", "Savings" });
    std.debug.print("---------------------------------------------------------------------------------\n", .{});

    var total_uncompressed: u64 = 0;
    var total_compressed: u64 = 0;

    for (files.items, 0..) |f, idx| {
        const uncomp = store[idx].uncompressed_size;
        const comp = store[idx].compressed_size;
        total_uncompressed += uncomp;
        total_compressed += comp;

        var buf_u: [32]u8 = undefined;
        var buf_c: [32]u8 = undefined;
        const str_u = formatBytes(&buf_u, uncomp);
        const str_c = formatBytes(&buf_c, comp);

        const method_str = switch (store[idx].compression) {
            .deflate => "deflate",
            .store => "store",
            else => "other",
        };

        const savings = if (uncomp > 0 and comp < uncomp)
            (@as(f64, @floatFromInt(uncomp - comp)) / @as(f64, @floatFromInt(uncomp))) * 100.0
        else
            0.0;

        var buf_sav: [32]u8 = undefined;
        const str_sav = if (savings > 0.0)
            std.fmt.bufPrint(&buf_sav, "-{d:.1}%", .{savings}) catch "-"
        else
            "0.0%";

        std.debug.print("{s:<38} {s:>12} {s:>12}  {s:<7} {s:>8}\n", .{
            f.name, str_u, str_c, method_str, str_sav,
        });
    }

    std.debug.print("---------------------------------------------------------------------------------\n", .{});

    var buf_total_u: [32]u8 = undefined;
    var buf_total_c: [32]u8 = undefined;
    var buf_bin: [32]u8 = undefined;
    var buf_out: [32]u8 = undefined;

    const str_tot_u = formatBytes(&buf_total_u, total_uncompressed);
    const str_tot_c = formatBytes(&buf_total_c, total_compressed);
    const str_bin = formatBytes(&buf_bin, bin_data.len);
    const str_out = formatBytes(&buf_out, bin_data.len + zip_bytes.len);

    const total_savings = if (total_uncompressed > 0 and total_compressed < total_uncompressed)
        (@as(f64, @floatFromInt(total_uncompressed - total_compressed)) / @as(f64, @floatFromInt(total_uncompressed))) * 100.0
    else
        0.0;

    if (is_upx) {
        var buf_raw: [32]u8 = undefined;
        const str_raw = formatBytes(&buf_raw, raw_bin_data.len);
        std.debug.print("Host Binary (UPX compressed): {s:>12}  (from {s})\n", .{ str_bin, str_raw });
    } else {
        std.debug.print("Host Binary (aerogel):     {s:>12}  (upx not found in PATH)\n", .{str_bin});
    }
    std.debug.print("Payload (uncompressed):    {s:>12}\n", .{str_tot_u});
    std.debug.print("Payload (packaged):        {s:>12}  (-{d:.1}% compression)\n", .{ str_tot_c, total_savings });
    std.debug.print("Total Package Size:        {s:>12}\n", .{str_out});
    std.debug.print("Output Path:               {s}\n\n", .{output_path});
}

pub fn inspectPackage(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
    defer allocator.free(bytes);

    const entries_buf = try allocator.alloc(zip_reader.ZipEntry, 8192);
    defer allocator.free(entries_buf);

    const archive = zip_reader.openZip(allocator, bytes, entries_buf) catch |err| {
        log_mod.logger.err("Failed to read package '{s}': {any}", .{ path, err });
        return err;
    };
    defer for (archive.entries) |e| allocator.free(@constCast(e.name));

    std.debug.print("\n=== Inspecting Package: {s} ===\n", .{path});
    std.debug.print("{s:<40} {s:>12} {s:>12}  {s:<7} {s:>8}\n", .{ "File Entry", "Original", "Packaged", "Method", "Savings" });
    std.debug.print("-----------------------------------------------------------------------------------\n", .{});

    var total_uncompressed: u64 = 0;
    var total_compressed: u64 = 0;

    for (archive.entries) |e| {
        total_uncompressed += e.uncompressed_size;
        total_compressed += e.compressed_size;

        var buf_u: [32]u8 = undefined;
        var buf_c: [32]u8 = undefined;
        const str_u = formatBytes(&buf_u, e.uncompressed_size);
        const str_c = formatBytes(&buf_c, e.compressed_size);

        const method_str = switch (e.compression_method) {
            8 => "deflate",
            0 => "store",
            else => "other",
        };

        const savings = if (e.uncompressed_size > 0 and e.compressed_size < e.uncompressed_size)
            (@as(f64, @floatFromInt(e.uncompressed_size - e.compressed_size)) / @as(f64, @floatFromInt(e.uncompressed_size))) * 100.0
        else
            0.0;

        var buf_sav: [32]u8 = undefined;
        const str_sav = if (savings > 0.0)
            std.fmt.bufPrint(&buf_sav, "-{d:.1}%", .{savings}) catch "-"
        else
            "0.0%";

        std.debug.print("{s:<40} {s:>12} {s:>12}  {s:<7} {s:>8}\n", .{
            e.name, str_u, str_c, method_str, str_sav,
        });
    }

    std.debug.print("-----------------------------------------------------------------------------------\n", .{});

    var buf_total_u: [32]u8 = undefined;
    var buf_total_c: [32]u8 = undefined;
    var buf_file_sz: [32]u8 = undefined;

    const str_tot_u = formatBytes(&buf_total_u, total_uncompressed);
    const str_tot_c = formatBytes(&buf_total_c, total_compressed);
    const str_file_sz = formatBytes(&buf_file_sz, bytes.len);

    const total_savings = if (total_uncompressed > 0 and total_compressed < total_uncompressed)
        (@as(f64, @floatFromInt(total_uncompressed - total_compressed)) / @as(f64, @floatFromInt(total_uncompressed))) * 100.0
    else
        0.0;

    const host_bin_size = if (bytes.len > total_compressed) bytes.len - total_compressed else 0;
    var buf_host: [32]u8 = undefined;
    const str_host = formatBytes(&buf_host, host_bin_size);

    std.debug.print("Host Binary (approx):      {s:>12}\n", .{str_host});
    std.debug.print("Payload (uncompressed):    {s:>12}\n", .{str_tot_u});
    std.debug.print("Payload (packaged):        {s:>12}  (-{d:.1}% compression)\n", .{ str_tot_c, total_savings });
    std.debug.print("Total File Size:           {s:>12}\n", .{str_file_sz});
    std.debug.print("Total Entries:             {d}\n\n", .{archive.entries.len});
}

pub fn unpackPackage(allocator: std.mem.Allocator, io: std.Io, package_path: []const u8, output_dir_opt: ?[]const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, package_path, allocator, .limited(500 * 1024 * 1024));
    defer allocator.free(bytes);

    const entries_buf = try allocator.alloc(zip_reader.ZipEntry, 8192);
    defer allocator.free(entries_buf);

    const archive = zip_reader.openZip(allocator, bytes, entries_buf) catch |err| {
        log_mod.logger.err("Failed to open package '{s}': {any}", .{ package_path, err });
        return err;
    };
    defer for (archive.entries) |e| allocator.free(@constCast(e.name));

    var default_out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_name = std.fs.path.basename(package_path);
    const out_dir = if (output_dir_opt) |od|
        od
    else
        (std.fmt.bufPrint(&default_out_buf, "./{s}-unpacked", .{base_name}) catch "./unpacked");

    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    var target_dir = try std.Io.Dir.cwd().openDir(io, out_dir, .{});
    defer target_dir.close(io);

    std.debug.print("\n=== Unpacking {s} -> {s} ===\n", .{ package_path, out_dir });

    for (archive.entries) |e| {
        const data = archive.extract(allocator, e) catch |err| {
            std.debug.print("  [ERROR] Failed to extract {s}: {any}\n", .{ e.name, err });
            continue;
        };
        defer allocator.free(data);

        // Ensure parent directory exists
        if (std.fs.path.dirname(e.name)) |dir_part| {
            if (dir_part.len > 0) {
                target_dir.createDirPath(io, dir_part) catch {};
            }
        }

        var out_file = try target_dir.createFile(io, e.name, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, data);

        if (std.mem.startsWith(u8, e.name, "native/") or std.mem.endsWith(u8, e.name, ".so") or std.mem.endsWith(u8, e.name, ".dll")) {
            if (builtin.os.tag != .windows) {
                out_file.setPermissions(io, .executable_file) catch {};
            }
        }

        var buf_sz: [32]u8 = undefined;
        std.debug.print("  extracted: {s:<40} ({s})\n", .{ e.name, formatBytes(&buf_sz, e.uncompressed_size) });
    }

    std.debug.print("\nSuccessfully unpacked {d} file(s) into {s}\n\n", .{ archive.entries.len, out_dir });
}
