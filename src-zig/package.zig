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

const packager = @import("packager.zig");
pub const buildPackage = packager.createPackage;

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
