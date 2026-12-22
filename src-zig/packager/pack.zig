//! Build, inspect and unpack self-extracting Aerogel packages. Used by
//! `aerogel-tool` and `aerogel --package`.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const package_mod = @import("package.zig");
const ignore_mod = @import("../util/ignore.zig");
const mime = @import("../util/mime.zig");
const log_mod = @import("../util/log.zig");
const compress_mod = @import("../util/compress.zig");

const C_RESET = "\x1b[0m";
const C_BOLD = "\x1b[1m";
const C_DIM = "\x1b[2m";
const C_CYAN = "\x1b[36m";
const C_BRIGHT_CYAN = "\x1b[96m";
const C_GREEN = "\x1b[32m";
const C_BRIGHT_GREEN = "\x1b[92m";
const C_YELLOW = "\x1b[33m";
const C_WHITE = "\x1b[37m";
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

fn findUpx(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !?[]const u8 {
    return platform.process.findExecutable(allocator, io, environ, "upx");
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

    // Prefer a RAM-backed temp dir (Linux /dev/shm) to avoid disk temp files.
    const tmp_dir = platform.fs.memoryTempDir(io) orelse platform.process.tempDirOpt(environ_map);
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

        const cat_str = mime.fileKind(e.name).label();
        var buf_mode: [16]u8 = undefined;
        const str_mode = std.fmt.bufPrint(&buf_mode, "0o{o:0>3}", .{e.mode}) catch "0o644";

        var name_buf: [64]u8 = undefined;
        const disp_name = formatTruncatedName(&name_buf, e.name, 36);
        const file_col = mime.fileKind(e.name).color();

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

        if ((e.mode & 0o111) != 0 or std.mem.startsWith(u8, e.name, "native/") or std.mem.endsWith(u8, e.name, ".so") or std.mem.endsWith(u8, e.name, ".dll")) {
            platform.fs.setExecutable(io, out_file);
        }

        var buf_sz: [32]u8 = undefined;
        std.debug.print("  " ++ C_GREEN ++ "✓" ++ C_RESET ++ " extracted: {s:<42} " ++ C_DIM ++ "({s})" ++ C_RESET ++ "\n", .{ e.name, formatBytes(&buf_sz, e.content.len) });
    }

    std.debug.print("\n" ++ C_BOLD ++ C_BRIGHT_GREEN ++ "✓ Successfully unpacked {d} file(s) into {s}" ++ C_RESET ++ "\n\n", .{ reader.entries.len, out_dir });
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

    platform.fs.setExecutable(io, out);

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

        const cat_str = mime.fileKind(f.name).label();
        var buf_mode: [16]u8 = undefined;
        const str_mode = std.fmt.bufPrint(&buf_mode, "0o{o:0>3}", .{f.mode}) catch "0o644";

        var name_buf: [64]u8 = undefined;
        const disp_name = formatTruncatedName(&name_buf, f.name, 36);
        const file_col = mime.fileKind(f.name).color();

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
