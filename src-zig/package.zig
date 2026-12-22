const std = @import("std");
const platform = @import("platform/platform.zig");
const compress_mod = @import("util/compress.zig");

// Tar + Gzip package — solid archive compressed with gzip/deflate.
// Self-extracting: aerogel binary + appended gzip(tar) + [u64 payload_len] + ["AEROGEL\x00"].
// Decompression uses pure Zig std.compress.flate with zero external dependencies.
// All allocations via passed allocator, all FS via Io, all env via Environ.Map.

pub const MAGIC_TRAILER = "AEROGEL\x00";

pub fn getPayload(bytes: []const u8) ![]const u8 {
    // 1. Raw Gzip magic check (\x1f\x8b)
    if (bytes.len >= 2 and bytes[0] == 0x1f and bytes[1] == 0x8b) {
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
                if (slice.len >= 2 and slice[0] == 0x1f and slice[1] == 0x8b) {
                    return slice;
                }
                return slice;
            }
        }
    }

    return error.InvalidPackage;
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

pub const PackageReader = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    tar_data: []u8,
    entries: []Entry,
    _temp_native_path: ?[]const u8 = null,
    /// In-memory native module image (Linux memfd), when the OS supports it.
    _mem_image: ?platform.dynlib.MemoryImage = null,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageReader {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
        defer allocator.free(bytes);
        var r = try openBytes(allocator, bytes);
        r.io = io;
        return r;
    }

    pub fn openBytes(allocator: std.mem.Allocator, bytes: []const u8) !PackageReader {
        const payload_slice = try getPayload(bytes);
        const tar_data = try compress_mod.decompressGzip(allocator, payload_slice);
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

        const payload_slice = getPayload(bytes) catch return null;
        const tar_data = compress_mod.decompressGzip(allocator, payload_slice) catch return null;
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
        if (self._mem_image) |*img| {
            // `_temp_native_path` aliases the image's path; the image owns it.
            img.deinit(self.allocator);
            self._mem_image = null;
            self._temp_native_path = null;
        } else if (self._temp_native_path) |p| {
            {
                if (self.io) |io| {
                    if (std.fs.path.isAbsolute(p)) {
                        std.Io.Dir.deleteFileAbsolute(io, p) catch {};
                    } else {
                        std.Io.Dir.cwd().deleteFile(io, p) catch {};
                    }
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
                // Where the OS supports it (Linux memfd), load from memory to avoid touching disk.
                if (try platform.dynlib.MemoryImage.create(self.allocator, "aerogel_native", e.content)) |img| {
                    self._mem_image = img;
                    self._temp_native_path = img.path;
                    return img.path;
                }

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
        const tmp_dir = platform.process.getTempDir(environ);
        const random_mod = @import("util/random.zig");
        const out_path = try std.fmt.allocPrint(self.allocator, "{s}/aerogel-pkg-{x}{s}", .{ tmp_dir, random_mod.randomU64(), std.fs.path.extension(entry.name) });
        errdefer self.allocator.free(out_path);
        var out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        errdefer {
            out.close(io);
            std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
        }
        try out.writeStreamingAll(io, entry.content);
        platform.fs.setExecutable(io, out);
        out.close(io);
        return out_path;
    }
};
