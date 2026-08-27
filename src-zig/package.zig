const std = @import("std");
const builtin = @import("builtin");
const mime = @import("util/mime.zig");
const zipper = @import("zipper.zig");
const zip_reader = @import("zip_reader.zig");

// Zip-based package — normal zip archive, per-file store vs deflate.
// Self-extracting: aerogel binary + appended zip; runtime scans EOCD.
// All allocations via passed DebugAllocator (init.gpa), all FS via init.io,
// all env via init.environ_map — never page_allocator, never std.posix.getenv, never /tmp hardcode.

fn shouldDeflate(data: []const u8) bool {
    if (data.len < 1024) return false;
    return true;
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
) !void {
    var files: std.ArrayList(zipper.File) = .empty;
    defer files.deinit(allocator);

    var owned_buffers: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_buffers.items) |b| allocator.free(b);
        owned_buffers.deinit(allocator);
    }
    var owned_names: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_names.items) |n| allocator.free(n);
        owned_names.deinit(allocator);
    }

    // native lib — use Io for file read
    {
        const native_data = try std.Io.Dir.cwd().readFileAlloc(io, native_lib, allocator, .limited(100 * 1024 * 1024));
        const name_raw = try std.fmt.allocPrint(allocator, "native/{s}", .{std.fs.path.basename(native_lib)});
        try owned_names.append(allocator, name_raw);
        try owned_buffers.append(allocator, native_data);
        const method: std.zip.CompressionMethod = if (shouldDeflate(native_data)) .deflate else .store;
        try files.append(allocator, .{ .name = name_raw, .content = native_data, .compression = method });
    }

    // frontend dir walk — Io-aware
    {
        var dir = try std.Io.Dir.cwd().openDir(io, frontend_dir, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const full_path = try std.fs.path.join(allocator, &[_][]const u8{ frontend_dir, entry.path });
            defer allocator.free(full_path);
            const data = try std.Io.Dir.cwd().readFileAlloc(io, full_path, allocator, .limited(100 * 1024 * 1024));
            try owned_buffers.append(allocator, data);
            const name_dupe = try allocator.dupe(u8, entry.path);
            for (name_dupe) |*c| {
                if (c.* == '\\') c.* = '/';
            }
            try owned_names.append(allocator, name_dupe);
            _ = mime.getMimeType(std.fs.path.extension(entry.path));
            const method: std.zip.CompressionMethod = if (shouldDeflate(data)) .deflate else .store;
            try files.append(allocator, .{ .name = name_dupe, .content = data, .compression = method });
        }
    }

    {
        const name = try allocator.dupe(u8, "config");
        try owned_names.append(allocator, name);
        const data = try allocator.dupe(u8, config_json);
        try owned_buffers.append(allocator, data);
        try files.append(allocator, .{ .name = name, .content = data, .compression = .store });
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
        const bin_data = try std.Io.Dir.cwd().readFileAlloc(io, aerogel_binary, allocator, .limited(20 * 1024 * 1024));
        defer allocator.free(bin_data);
        var out = try std.Io.Dir.cwd().createFile(io, output_path, .{});
        defer out.close(io);
        try out.writeStreamingAll(io, bin_data);
        try out.writeStreamingAll(io, zip_bytes);
    }
    if (builtin.os.tag != .windows) {
        var out_file = try std.Io.Dir.cwd().openFile(io, output_path, .{});
        defer out_file.close(io);
        // try out_file.chmod(io, 0o755);
    }
}

pub const PackageReader = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    archive: zip_reader.ZipArchive,
    entries_buf: []zip_reader.ZipEntry,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageReader {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
        errdefer allocator.free(bytes);
        return openBytes(allocator, bytes);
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
        return PackageReader{ .allocator = allocator, .bytes = bytes, .archive = archive, .entries_buf = entries_buf };
    }

    pub fn deinit(self: *PackageReader) void {
        for (self.archive.entries) |e| self.allocator.free(@constCast(e.name));
        self.allocator.free(self.entries_buf);
        self.allocator.free(self.bytes);
    }

    pub fn tryGetAsset(self: *PackageReader, rel_path: []const u8) !?[]u8 {
        const key = std.mem.trimLeft(u8, rel_path, "/");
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
        const entry = self.archive.findSuffix("native/") orelse self.archive.find("native") orelse {
            for (self.archive.entries) |e| if (std.mem.startsWith(u8, e.name, "native/")) return try self.extractToTemp(e, io, environ);
            return error.NativeNotFound;
        };
        return try self.extractToTemp(entry, io, environ);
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
        const out_path = try std.fmt.allocPrint(self.allocator, "{s}/aerogel-pkg-{x}{s}", .{ tmp_dir, std.crypto.random.int(u64), std.fs.path.extension(entry.name) });
        var out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer out.close(io);
        try out.writeStreamingAll(io, data);
        // if (builtin.os.tag != .windows) try out.chmod(io, 0o755);
        return out_path;
    }
};
