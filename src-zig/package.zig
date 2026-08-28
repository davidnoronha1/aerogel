const std = @import("std");
const builtin = @import("builtin");
const zstd = @import("zstd");
const mime = @import("util/mime.zig");
const ignore_mod = @import("util/ignore.zig");

// Tar + Zstandard package — solid archive compressed with zstd.
// Self-extracting: aerogel binary + appended zstd(tar) + [u64 payload_len] + ["AEROGEL\x00"].
// Decompression uses pure Zig zstd.zig with zero external dependencies.
// All allocations via passed allocator, all FS via Io, all env via Environ.Map.

pub const MAGIC_TRAILER = "AEROGEL\x00";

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
        if (environ.get("LOCALAPPDATA")) |v| return v;
        return "C:\\Temp";
    }
    if (environ.get("TMPDIR")) |v| return v;
    if (environ.get("XDG_RUNTIME_DIR")) |v| return v;
    return "/tmp";
}

pub fn getZstdPayload(bytes: []const u8) ![]const u8 {
    // 1. Raw Zstandard frame magic check (\x28\xb5\x2f\xfd)
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x28\xb5\x2f\xfd")) {
        return bytes;
    }

    // 2. Trailer check: [u64 little-endian payload_len][8-byte "AEROGEL\x00"]
    if (bytes.len >= 16) {
        const trailer_magic = bytes[bytes.len - 8 ..];
        if (std.mem.eql(u8, trailer_magic, MAGIC_TRAILER)) {
            const payload_len = std.mem.readInt(u64, bytes[bytes.len - 16 .. bytes.len - 8][0..8], .little);
            if (bytes.len >= 16 + payload_len) {
                const start = bytes.len - 16 - payload_len;
                const slice = bytes[start .. bytes.len - 16];
                if (slice.len >= 4 and std.mem.eql(u8, slice[0..4], "\x28\xb5\x2f\xfd")) {
                    return slice;
                }
            }
        }
    }

    return error.InvalidPackage;
}

pub fn decompressZstd(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var decompressor = zstd.StreamingDecompressor.init(allocator);
    defer decompressor.deinit();

    var out_list = std.array_list.Managed(u8).init(allocator);
    errdefer out_list.deinit();

    var chunk_buf: [128 * 1024]u8 = undefined;
    var in_pos: usize = 0;
    while (in_pos < compressed.len) {
        const in_chunk = compressed[in_pos..@min(compressed.len, in_pos + 64 * 1024)];
        in_pos += in_chunk.len;

        var res = try decompressor.decompressStream(&chunk_buf, in_chunk);
        if (res.out_produced > 0) {
            try out_list.appendSlice(chunk_buf[0..res.out_produced]);
        }
        while (res.needs_more and res.out_produced == chunk_buf.len) {
            res = try decompressor.decompressStream(&chunk_buf, &.{});
            if (res.out_produced > 0) {
                try out_list.appendSlice(chunk_buf[0..res.out_produced]);
            }
            if (res.out_produced == 0) break;
        }
    }
    while (true) {
        const res = try decompressor.decompressStream(&chunk_buf, &.{});
        if (res.out_produced > 0) {
            try out_list.appendSlice(chunk_buf[0..res.out_produced]);
        }
        if (!res.needs_more or res.out_produced == 0) break;
    }
    return out_list.toOwnedSlice();
}

pub const Entry = struct {
    name: []const u8,
    content: []const u8,
    mode: u32 = 0o644,
};

pub fn readTarEntries(allocator: std.mem.Allocator, tar_data: []const u8) ![]Entry {
    var list = std.array_list.Managed(Entry).init(allocator);
    errdefer {
        for (list.items) |e| allocator.free(e.name);
        list.deinit();
    }

    var tar_reader: std.Io.Reader = .fixed(tar_data);
    var file_name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(&tar_reader, .{
        .file_name_buffer = &file_name_buf,
        .link_name_buffer = &link_name_buf,
    });

    while (try it.next()) |file| {
        if (file.kind != .file) continue;
        const name = try allocator.dupe(u8, file.name);
        errdefer allocator.free(name);

        const content_start = tar_reader.seek;
        const content_len: usize = @intCast(file.size);
        if (content_start + content_len > tar_data.len) return error.UnexpectedEndOfStream;
        const content = tar_data[content_start .. content_start + content_len];

        try list.append(.{
            .name = name,
            .content = content,
            .mode = file.mode,
        });
    }

    return list.toOwnedSlice();
}

const packager = @import("packager.zig");
pub const buildPackage = packager.createPackage;

pub const PackageReader = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    tar_data: []u8,
    entries: []Entry,
    _temp_native_path: ?[]const u8 = null,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageReader {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
        defer allocator.free(bytes);
        var r = try openBytes(allocator, bytes);
        r.io = io;
        return r;
    }

    pub fn openBytes(allocator: std.mem.Allocator, bytes: []const u8) !PackageReader {
        const zstd_slice = try getZstdPayload(bytes);
        const tar_data = try decompressZstd(allocator, zstd_slice);
        errdefer allocator.free(tar_data);

        const entries = try readTarEntries(allocator, tar_data);
        return .{
            .allocator = allocator,
            .tar_data = tar_data,
            .entries = entries,
        };
    }

    /// Opens self executable as a self-extracting single binary archive.
    pub fn openSelf(allocator: std.mem.Allocator, io: std.Io) !?PackageReader {
        const self_path = std.process.executablePathAlloc(io, allocator) catch return null;
        defer allocator.free(self_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self_path, allocator, .limited(500 * 1024 * 1024)) catch return null;
        defer allocator.free(bytes);

        const zstd_slice = getZstdPayload(bytes) catch return null;
        const tar_data = decompressZstd(allocator, zstd_slice) catch return null;
        errdefer allocator.free(tar_data);

        const entries = readTarEntries(allocator, tar_data) catch {
            allocator.free(tar_data);
            return null;
        };

        return PackageReader{
            .allocator = allocator,
            .io = io,
            .tar_data = tar_data,
            .entries = entries,
        };
    }

    pub fn deinit(self: *PackageReader) void {
        for (self.entries) |e| {
            self.allocator.free(e.name);
        }
        self.allocator.free(self.entries);
        self.allocator.free(self.tar_data);
        if (self._temp_native_path) |p| {
            if (self.io) |io| {
                if (std.fs.path.isAbsolute(p)) {
                    std.Io.Dir.deleteFileAbsolute(io, p) catch {};
                } else {
                    std.Io.Dir.cwd().deleteFile(io, p) catch {};
                }
            }
            self.allocator.free(p);
            self._temp_native_path = null;
        }
    }

    pub fn find(self: *const PackageReader, name: []const u8) ?Entry {
        const clean = std.mem.trimStart(u8, name, "/");
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, clean)) return e;
        }
        return null;
    }

    pub fn tryGetAsset(self: *PackageReader, rel_path: []const u8) !?[]u8 {
        const entry = self.find(rel_path) orelse return null;
        return try self.allocator.dupe(u8, entry.content);
    }

    pub fn getContentType(self: *PackageReader, rel_path: []const u8) ?[]const u8 {
        _ = self;
        return mime.getMimeType(std.fs.path.extension(rel_path));
    }

    pub fn getEmbeddedConfigJson(self: *PackageReader) !?[]u8 {
        const entry = self.find("config") orelse return null;
        return try self.allocator.dupe(u8, entry.content);
    }

    pub fn extractNativeLibToTempFile(
        self: *PackageReader,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        for (self.entries) |e| {
            if (std.mem.startsWith(u8, e.name, "native/") and !std.mem.endsWith(u8, e.name, "/") and e.content.len > 0) {
                const path = try self.extractToTemp(e, io, environ);
                self._temp_native_path = path;
                return path;
            }
        }
        return error.NativeNotFound;
    }

    fn extractToTemp(
        self: *PackageReader,
        entry: Entry,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        const tmp_dir = getTempDir(environ);
        const random_mod = @import("util/random.zig");
        const out_path = try std.fmt.allocPrint(self.allocator, "{s}/aerogel-pkg-{x}{s}", .{ tmp_dir, random_mod.randomU64(), std.fs.path.extension(entry.name) });
        var out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer out.close(io);
        try out.writeStreamingAll(io, entry.content);
        if (builtin.os.tag != .windows) {
            out.setPermissions(io, .executable_file) catch {};
        }
        return out_path;
    }
};
