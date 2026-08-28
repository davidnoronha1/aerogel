const std = @import("std");
const builtin = @import("builtin");
const mime = @import("util/mime.zig");
const zipper = @import("zipper.zig");
const zip_reader = @import("zip_reader.zig");
const ignore_mod = @import("util/ignore.zig");

// Zip-based package — normal zip archive, per-file store vs deflate.
// Self-extracting: aerogel binary + appended zip; runtime scans EOCD.
// All allocations via passed DebugAllocator (init.gpa), all FS via init.io,
// all env via init.environ_map — never page_allocator, never std.posix.getenv, never /tmp hardcode.

fn shouldDeflate(data: []const u8) bool {
    if (data.len < 1024) return false;
    return true;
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

fn getTempDir(environ: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (environ.get("TEMP")) |v| return v;
        if (environ.get("TMP")) |v| return v;
        if (environ.get("LOCALAPPDATA")) |v| return v; // will join \Temp later, but for now return it
        return "C:\\Temp";
    }
    // POSIX: TMPDIR, XDG_RUNTIME_DIR, then /tmp
    if (environ.get("TMPDIR")) |v| return v;
    if (environ.get("XDG_RUNTIME_DIR")) |v| return v;
    return "/tmp";
}

pub fn buildPackage(
    allocator: std.mem.Allocator,
    io: std.Io,
    aerogel_binary: []const u8,
    native_lib: []const u8,
    frontend_dir: []const u8,
    config_json: []const u8,
    output_path: []const u8,
    custom_ignore_files: []const []const u8,
) !void {
    var ignore_list = ignore_mod.IgnoreList.init(allocator);
    defer ignore_list.deinit();

    // Default base ignores for packaged binary
    try ignore_list.addContent(
        \\.git/
        \\node_modules/
    );

    // Auto-detect .gitignore in frontend_dir
    var gitignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&gitignore_buf, "{s}/.gitignore", .{frontend_dir})) |gp| {
        ignore_list.addFile(io, gp) catch {};
    } else |_| {}

    // Auto-detect .aerogelignore in frontend_dir
    var aerogelignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&aerogelignore_buf, "{s}/.aerogelignore", .{frontend_dir})) |ap| {
        ignore_list.addFile(io, ap) catch {};
    } else |_| {}

    // User-provided ignore files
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

    // native lib — use Io for file read
    {
        const native_data = try std.Io.Dir.cwd().readFileAlloc(io, native_lib, allocator, .limited(100 * 1024 * 1024));
        const name_raw = try std.fmt.allocPrint(allocator, "native/{s}", .{std.fs.path.basename(native_lib)});
        try owned_names.append(name_raw);
        try owned_buffers.append(native_data);
        const method: std.zip.CompressionMethod = if (shouldDeflate(native_data)) .deflate else .store;
        try files.append(.{ .name = name_raw, .content = native_data, .compression = method });
    }

    // frontend dir walk — Io-aware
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
            _ = mime.getMimeType(std.fs.path.extension(entry.path));
            const method: std.zip.CompressionMethod = if (shouldDeflate(data)) .deflate else .store;
            try files.append(.{ .name = name_dupe, .content = data, .compression = method });
        }
    }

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

    // self-extracting: binary + zip — Io-aware, minimal overhead (single alloc for binary)
    {
        const bin_data = try std.Io.Dir.cwd().readFileAlloc(io, aerogel_binary, allocator, .unlimited);
        defer allocator.free(bin_data);
        var out = try std.Io.Dir.cwd().createFile(io, output_path, .{});
        defer out.close(io);
        try out.writeStreamingAll(io, bin_data);
        try out.writeStreamingAll(io, zip_bytes);
        if (builtin.os.tag != .windows) {
            out.setPermissions(io, .executable_file) catch {};
        }

        // Detailed package report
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

        std.debug.print("Host Binary (aerogel):     {s:>12}\n", .{str_bin});
        std.debug.print("Payload (uncompressed):    {s:>12}\n", .{str_tot_u});
        std.debug.print("Payload (packaged):        {s:>12}  (-{d:.1}% compression)\n", .{ str_tot_c, total_savings });
        std.debug.print("Total Package Size:        {s:>12}\n", .{str_out});
        std.debug.print("Output Path:               {s}\n\n", .{output_path});
    }
}

pub const PackageReader = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    bytes: []u8,
    archive: zip_reader.ZipArchive,
    entries_buf: []zip_reader.ZipEntry,
    _temp_native_path: ?[]const u8 = null,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageReader {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
        errdefer allocator.free(bytes);
        var r = try openBytes(allocator, bytes);
        r.io = io;
        return r;
    }

    pub fn openBytes(allocator: std.mem.Allocator, bytes: []u8) !PackageReader {
        const entries_buf = try allocator.alloc(zip_reader.ZipEntry, 8192);
        errdefer allocator.free(entries_buf);
        const archive = try zip_reader.openZip(allocator, bytes, entries_buf);
        return .{ .allocator = allocator, .bytes = bytes, .archive = archive, .entries_buf = entries_buf };
    }

    /// Opens self exe as self-extracting — Io + DebugAllocator only.
    pub fn openSelf(allocator: std.mem.Allocator, io: std.Io) !?PackageReader {
        const self_path = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(self_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self_path, allocator, .limited(500 * 1024 * 1024)) catch return null;
        const entries_buf = allocator.alloc(zip_reader.ZipEntry, 8192) catch {
            allocator.free(bytes);
            return null;
        };
        const archive = zip_reader.openZip(allocator, bytes, entries_buf) catch {
            allocator.free(entries_buf);
            allocator.free(bytes);
            return null;
        };
        return PackageReader{ .allocator = allocator, .io = io, .bytes = bytes, .archive = archive, .entries_buf = entries_buf };
    }

    pub fn deinit(self: *PackageReader) void {
        for (self.archive.entries) |e| self.allocator.free(@constCast(e.name));
        self.allocator.free(self.entries_buf);
        if (self._temp_native_path) |p| {
            if (self.io) |io| {
                std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            }
            // path string is owned by the caller via extractNativeLibToTempFile return value
        }
        self.allocator.free(self.bytes);
    }

    pub fn tryGetAsset(self: *PackageReader, rel_path: []const u8) !?[]u8 {
        const key = std.mem.trimStart(u8, rel_path, "/");
        const entry = self.archive.find(key) orelse return null;
        return try self.archive.extract(self.allocator, entry);
    }

    pub fn getContentType(self: *PackageReader, rel_path: []const u8) ?[]const u8 {
        _ = self;
        return mime.getMimeType(std.fs.path.extension(rel_path));
    }

    pub fn getEmbeddedConfigJson(self: *PackageReader) !?[]u8 {
        const entry = self.archive.find("config") orelse return null;
        return try self.archive.extract(self.allocator, entry);
    }

    pub fn extractNativeLibToTempFile(
        self: *PackageReader,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        for (self.archive.entries) |e| {
            if (std.mem.startsWith(u8, e.name, "native/") and !std.mem.endsWith(u8, e.name, "/") and e.uncompressed_size > 0) {
                const path = try self.extractToTemp(e, io, environ);
                self._temp_native_path = path;
                return path;
            }
        }
        return error.NativeNotFound;
    }

    fn extractToTemp(
        self: *PackageReader,
        entry: zip_reader.ZipEntry,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        const data = try self.archive.extract(self.allocator, entry);
        defer self.allocator.free(data);
        const tmp_dir = getTempDir(environ);
        const random_mod = @import("util/random.zig");
        const out_path = try std.fmt.allocPrint(self.allocator, "{s}/aerogel-pkg-{x}{s}", .{ tmp_dir, random_mod.randomU64(), std.fs.path.extension(entry.name) });
        var out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer out.close(io);
        try out.writeStreamingAll(io, data);
        // if (builtin.os.tag != .windows) try out.chmod(io, 0o755);
        return out_path;
    }
};
