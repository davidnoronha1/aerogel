const std = @import("std");
const platform = @import("../platform/platform.zig");
const compress_mod = @import("../util/compress.zig");

// A tar archive, optionally compressed with gzip/deflate.
// Self-extracting: aerogel binary + appended payload + [u64 payload_len] + ["AEROGEL\x00"].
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
            if (payload_len <= bytes.len - 16) {
                return bytes[bytes.len - 16 - payload_len .. bytes.len - 16];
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

/// One extracted native library: an in-memory image where the OS supports it,
/// otherwise a temp file to delete on `deinit`.
const Extracted = union(enum) {
    image: platform.dynlib.MemoryImage,
    temp_file: []const u8,
};

pub const PackageReader = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    tar_data: []const u8,
    mapping: ?std.Io.File.MemoryMap = null,
    entries: []Entry,
    /// Every native library extracted from this package, in entry order.
    extracted: std.array_list.Managed(Extracted),

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageReader {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(500 * 1024 * 1024));
        defer allocator.free(bytes);
        var r = try openBytes(allocator, bytes);
        r.io = io;
        return r;
    }

    pub fn openBytes(allocator: std.mem.Allocator, bytes: []const u8) !PackageReader {
        const payload_slice = try getPayload(bytes);
        const tar_data = if (isTar(payload_slice))
            try allocator.dupe(u8, payload_slice)
        else
            try compress_mod.decompressGzip(allocator, payload_slice);
        errdefer allocator.free(tar_data);

        return fromTar(allocator, tar_data);
    }

    fn isTar(data: []const u8) bool {
        return data.len >= 512 and std.mem.eql(u8, data[257..262], "ustar") and
            !std.mem.startsWith(u8, data, "\x1f\x8b");
    }

    fn fromTar(allocator: std.mem.Allocator, tar_data: []const u8) !PackageReader {
        const entries = try readTarEntries(allocator, tar_data);
        return .{
            .allocator = allocator,
            .tar_data = tar_data,
            .entries = entries,
            .extracted = std.array_list.Managed(Extracted).init(allocator),
        };
    }

    /// Opens self executable as a self-extracting single binary archive.
    pub fn openSelf(allocator: std.mem.Allocator, io: std.Io) ?PackageReader {
        const self_path = std.process.executablePathAlloc(io, allocator) catch return null;
        defer allocator.free(self_path);
        return openMapped(allocator, io, self_path) catch return open(allocator, io, self_path) catch null;
    }

    // The executable is immutable while running. Keep plain tar entries backed by
    // its pages so unused frontend chunks never need to be copied or inflated.
    fn openMapped(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?PackageReader {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const len = try file.length(io);
        if (len < 16 or len > 500 * 1024 * 1024) return null;
        var map = try file.createMemoryMap(io, .{
            .len = @intCast(len),
            .protection = .{ .read = true },
            .populate = false,
        });
        errdefer map.destroy(io);
        const payload = getPayload(map.memory) catch {
            map.destroy(io);
            return null;
        };
        if (!isTar(payload)) {
            defer map.destroy(io);
            var reader = openBytes(allocator, map.memory) catch return null;
            reader.io = io;
            return reader;
        }
        var reader = try fromTar(allocator, payload);
        reader.io = io;
        reader.mapping = map;
        return reader;
    }

    pub fn deinit(self: *PackageReader) void {
        for (self.entries) |e| {
            self.allocator.free(e.name);
        }
        self.allocator.free(self.entries);
        if (self.mapping) |*map| map.destroy(self.io.?) else self.allocator.free(self.tar_data);
        for (self.extracted.items) |*x| switch (x.*) {
            .image => |*img| img.deinit(self.allocator),
            .temp_file => |p| {
                if (self.io) |io| std.Io.Dir.cwd().deleteFile(io, p) catch {};
                self.allocator.free(p);
            },
        };
        self.extracted.deinit();
    }

    pub fn find(self: *const PackageReader, name: []const u8) ?Entry {
        const clean = std.mem.trimStart(u8, name, "/");
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, clean)) return e;
        }
        return null;
    }

    /// Make every `native/` entry loadable and return their paths, in entry
    /// order. The paths stay valid until `deinit`; the caller frees the slice.
    pub fn extractNativeLibs(
        self: *PackageReader,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![][]const u8 {
        var paths = std.array_list.Managed([]const u8).init(self.allocator);
        errdefer paths.deinit();

        for (self.entries) |e| {
            if (!std.mem.startsWith(u8, e.name, "native/") or std.mem.endsWith(u8, e.name, "/") or e.content.len == 0) continue;

            // Where the OS supports it (Linux memfd), load from memory to avoid touching disk.
            if (try platform.dynlib.MemoryImage.create(self.allocator, io, "aerogel_native", e.content)) |img| {
                try self.extracted.append(.{ .image = img });
                try paths.append(img.path);
                continue;
            }

            const path = try self.extractToTemp(e, io, environ);
            self.extracted.append(.{ .temp_file = path }) catch |err| {
                std.Io.Dir.cwd().deleteFile(io, path) catch {};
                self.allocator.free(path);
                return err;
            };
            try paths.append(path);
        }

        if (paths.items.len == 0) return error.NativeNotFound;
        return paths.toOwnedSlice();
    }

    fn extractToTemp(
        self: *PackageReader,
        entry: Entry,
        io: std.Io,
        environ: *const std.process.Environ.Map,
    ) ![]const u8 {
        const tmp_dir = platform.process.getTempDir(environ);
        const out_path = try std.fmt.allocPrint(self.allocator, "{s}/aerogel-pkg-{x}{s}", .{ tmp_dir, platform.random.int(u64), std.fs.path.extension(entry.name) });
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
