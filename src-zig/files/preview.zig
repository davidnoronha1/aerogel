//! Pure-Zig core for file classification, indexing, ZIP/Office extraction,
//! and previews. No aerogel runtime dependency so tests run standalone.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_text_preview: usize = 256 * 1024;
pub const max_hexdump_bytes: usize = 512;
pub const max_walk_depth: usize = 6;
pub const max_index_entries: usize = 100_000;

pub const Kind = enum(u8) {
    text = 0,
    code = 1,
    image = 2,
    video = 3,
    pdf = 4,
    office = 5,
    archive = 6,
    binary = 7,
    audio = 8,
    directory = 9,
};

pub const FileInfo = struct {
    kind: Kind,
    mime: []const u8,
    language: []const u8,
};

const ExtEntry = struct {
    ext: []const u8,
    kind: Kind,
    mime: []const u8,
    language: []const u8 = "",
};

const ext_table = [_]ExtEntry{
    // Text & docs
    .{ .ext = "txt", .kind = .text, .mime = "text/plain", .language = "plaintext" },
    .{ .ext = "md", .kind = .text, .mime = "text/markdown", .language = "markdown" },
    .{ .ext = "markdown", .kind = .text, .mime = "text/markdown", .language = "markdown" },
    .{ .ext = "mdx", .kind = .text, .mime = "text/markdown", .language = "markdown" },
    .{ .ext = "rst", .kind = .text, .mime = "text/plain", .language = "plaintext" },
    .{ .ext = "log", .kind = .text, .mime = "text/plain", .language = "plaintext" },
    .{ .ext = "csv", .kind = .text, .mime = "text/csv", .language = "plaintext" },
    .{ .ext = "tsv", .kind = .text, .mime = "text/tab-separated-values", .language = "plaintext" },
    // Code
    .{ .ext = "zig", .kind = .code, .mime = "text/plain", .language = "zig" },
    .{ .ext = "zon", .kind = .code, .mime = "text/plain", .language = "zig" },
    .{ .ext = "c", .kind = .code, .mime = "text/x-c", .language = "c" },
    .{ .ext = "h", .kind = .code, .mime = "text/x-c", .language = "c" },
    .{ .ext = "cc", .kind = .code, .mime = "text/x-c++", .language = "cpp" },
    .{ .ext = "cpp", .kind = .code, .mime = "text/x-c++", .language = "cpp" },
    .{ .ext = "hpp", .kind = .code, .mime = "text/x-c++", .language = "cpp" },
    .{ .ext = "rs", .kind = .code, .mime = "text/plain", .language = "rust" },
    .{ .ext = "go", .kind = .code, .mime = "text/plain", .language = "go" },
    .{ .ext = "py", .kind = .code, .mime = "text/x-python", .language = "python" },
    .{ .ext = "js", .kind = .code, .mime = "text/javascript", .language = "javascript" },
    .{ .ext = "mjs", .kind = .code, .mime = "text/javascript", .language = "javascript" },
    .{ .ext = "cjs", .kind = .code, .mime = "text/javascript", .language = "javascript" },
    .{ .ext = "jsx", .kind = .code, .mime = "text/javascript", .language = "javascript" },
    .{ .ext = "ts", .kind = .code, .mime = "text/typescript", .language = "typescript" },
    .{ .ext = "mts", .kind = .code, .mime = "text/typescript", .language = "typescript" },
    .{ .ext = "tsx", .kind = .code, .mime = "text/typescript", .language = "typescript" },
    .{ .ext = "json", .kind = .code, .mime = "application/json", .language = "json" },
    .{ .ext = "jsonc", .kind = .code, .mime = "application/json", .language = "json" },
    .{ .ext = "toml", .kind = .code, .mime = "application/toml", .language = "ini" },
    .{ .ext = "yaml", .kind = .code, .mime = "text/yaml", .language = "yaml" },
    .{ .ext = "yml", .kind = .code, .mime = "text/yaml", .language = "yaml" },
    .{ .ext = "xml", .kind = .code, .mime = "application/xml", .language = "xml" },
    .{ .ext = "html", .kind = .code, .mime = "text/html", .language = "xml" },
    .{ .ext = "htm", .kind = .code, .mime = "text/html", .language = "xml" },
    .{ .ext = "css", .kind = .code, .mime = "text/css", .language = "css" },
    .{ .ext = "scss", .kind = .code, .mime = "text/css", .language = "scss" },
    .{ .ext = "sh", .kind = .code, .mime = "text/x-shellscript", .language = "bash" },
    .{ .ext = "bash", .kind = .code, .mime = "text/x-shellscript", .language = "bash" },
    .{ .ext = "zsh", .kind = .code, .mime = "text/x-shellscript", .language = "bash" },
    .{ .ext = "sql", .kind = .code, .mime = "application/sql", .language = "sql" },
    .{ .ext = "java", .kind = .code, .mime = "text/x-java", .language = "java" },
    .{ .ext = "kt", .kind = .code, .mime = "text/plain", .language = "kotlin" },
    .{ .ext = "rb", .kind = .code, .mime = "text/x-ruby", .language = "ruby" },
    .{ .ext = "php", .kind = .code, .mime = "text/x-php", .language = "php" },
    .{ .ext = "lua", .kind = .code, .mime = "text/plain", .language = "lua" },
    .{ .ext = "ini", .kind = .code, .mime = "text/plain", .language = "ini" },
    .{ .ext = "conf", .kind = .code, .mime = "text/plain", .language = "ini" },
    .{ .ext = "kdl", .kind = .code, .mime = "text/plain", .language = "plaintext" },
    .{ .ext = "diff", .kind = .code, .mime = "text/x-diff", .language = "diff" },
    .{ .ext = "patch", .kind = .code, .mime = "text/x-diff", .language = "diff" },
    // Images
    .{ .ext = "png", .kind = .image, .mime = "image/png" },
    .{ .ext = "jpg", .kind = .image, .mime = "image/jpeg" },
    .{ .ext = "jpeg", .kind = .image, .mime = "image/jpeg" },
    .{ .ext = "gif", .kind = .image, .mime = "image/gif" },
    .{ .ext = "webp", .kind = .image, .mime = "image/webp" },
    .{ .ext = "svg", .kind = .image, .mime = "image/svg+xml" },
    .{ .ext = "bmp", .kind = .image, .mime = "image/bmp" },
    .{ .ext = "avif", .kind = .image, .mime = "image/avif" },
    .{ .ext = "ico", .kind = .image, .mime = "image/x-icon" },
    .{ .ext = "tif", .kind = .image, .mime = "image/tiff" },
    .{ .ext = "tiff", .kind = .image, .mime = "image/tiff" },
    // Audio
    .{ .ext = "mp3", .kind = .audio, .mime = "audio/mpeg" },
    .{ .ext = "wav", .kind = .audio, .mime = "audio/wav" },
    .{ .ext = "wave", .kind = .audio, .mime = "audio/wav" },
    .{ .ext = "flac", .kind = .audio, .mime = "audio/flac" },
    .{ .ext = "aac", .kind = .audio, .mime = "audio/aac" },
    .{ .ext = "ogg", .kind = .audio, .mime = "audio/ogg" },
    .{ .ext = "oga", .kind = .audio, .mime = "audio/ogg" },
    .{ .ext = "m4a", .kind = .audio, .mime = "audio/mp4" },
    .{ .ext = "m4b", .kind = .audio, .mime = "audio/mp4" },
    .{ .ext = "opus", .kind = .audio, .mime = "audio/ogg" },
    .{ .ext = "wma", .kind = .audio, .mime = "audio/x-ms-wma" },
    .{ .ext = "aif", .kind = .audio, .mime = "audio/aiff" },
    .{ .ext = "aiff", .kind = .audio, .mime = "audio/aiff" },
    .{ .ext = "weba", .kind = .audio, .mime = "audio/webm" },
    // Video
    .{ .ext = "mp4", .kind = .video, .mime = "video/mp4" },
    .{ .ext = "webm", .kind = .video, .mime = "video/webm" },
    .{ .ext = "mkv", .kind = .video, .mime = "video/x-matroska" },
    .{ .ext = "mov", .kind = .video, .mime = "video/quicktime" },
    .{ .ext = "avi", .kind = .video, .mime = "video/x-msvideo" },
    .{ .ext = "m4v", .kind = .video, .mime = "video/mp4" },
    .{ .ext = "ogv", .kind = .video, .mime = "video/ogg" },
    // PDF
    .{ .ext = "pdf", .kind = .pdf, .mime = "application/pdf" },
    // Office
    .{ .ext = "docx", .kind = .office, .mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
    .{ .ext = "xlsx", .kind = .office, .mime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" },
    .{ .ext = "pptx", .kind = .office, .mime = "application/vnd.openxmlformats-officedocument.presentationml.presentation" },
    .{ .ext = "odt", .kind = .office, .mime = "application/vnd.oasis.opendocument.text" },
    .{ .ext = "ods", .kind = .office, .mime = "application/vnd.oasis.opendocument.spreadsheet" },
    .{ .ext = "odp", .kind = .office, .mime = "application/vnd.oasis.opendocument.presentation" },
    // Archives
    .{ .ext = "zip", .kind = .archive, .mime = "application/zip" },
    .{ .ext = "tar", .kind = .archive, .mime = "application/x-tar" },
    .{ .ext = "gz", .kind = .archive, .mime = "application/gzip" },
    .{ .ext = "tgz", .kind = .archive, .mime = "application/gzip" },
    .{ .ext = "bz2", .kind = .archive, .mime = "application/x-bzip2" },
    .{ .ext = "xz", .kind = .archive, .mime = "application/x-xz" },
    .{ .ext = "zst", .kind = .archive, .mime = "application/zstd" },
    .{ .ext = "7z", .kind = .archive, .mime = "application/x-7z-compressed" },
    .{ .ext = "rar", .kind = .archive, .mime = "application/vnd.rar" },
};

pub fn extensionOf(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 >= base.len) return "";
    return base[dot + 1 ..];
}

pub fn classify(path: []const u8) FileInfo {
    const base = std.fs.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "Makefile") or
        std.ascii.eqlIgnoreCase(base, "Dockerfile") or
        std.ascii.eqlIgnoreCase(base, "README") or
        std.ascii.eqlIgnoreCase(base, "LICENSE"))
    {
        return .{ .kind = .text, .mime = "text/plain", .language = "plaintext" };
    }
    const ext = extensionOf(base);
    if (ext.len > 0) {
        for (ext_table) |e| {
            if (e.ext.len == ext.len and std.ascii.eqlIgnoreCase(e.ext, ext)) {
                return .{ .kind = e.kind, .mime = e.mime, .language = e.language };
            }
        }
    }
    return .{ .kind = .binary, .mime = "application/octet-stream", .language = "" };
}

pub fn shouldSkip(name: []const u8) bool {
    if (name.len == 0) return true;
    if (name[0] == '.') return true;
    if (std.mem.eql(u8, name, "node_modules")) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Index & Search
// ---------------------------------------------------------------------------

pub const IndexEntry = struct {
    path: []u8,
    name: []u8,
    size: u64,
    mtime_ms: i64,
    kind: Kind,
};

pub const Index = struct {
    allocator: Allocator,
    entries: std.ArrayList(IndexEntry) = .empty,

    pub fn init(allocator: Allocator) Index {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Index) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.path);
            self.allocator.free(e.name);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn addEntry(self: *Index, full_path: []const u8, name: []const u8, size: u64, mtime_ms: i64, kind: Kind) !void {
        if (self.entries.items.len >= max_index_entries) return;
        const path_copy = try self.allocator.dupe(u8, full_path);
        errdefer self.allocator.free(path_copy);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.entries.append(self.allocator, .{
            .path = path_copy,
            .name = name_copy,
            .size = size,
            .mtime_ms = mtime_ms,
            .kind = kind,
        });
    }

    pub fn addFile(self: *Index, full_path: []const u8, size: u64, mtime_ms: i64) !void {
        return self.addEntry(full_path, std.fs.path.basename(full_path), size, mtime_ms, classify(full_path).kind);
    }

    /// Walk `roots` depth-limited, skipping hidden files, `.git`, and `node_modules`.
    /// Unreadable directories are ignored so Landlock sandboxes still index readable paths.
    pub fn walkRoots(self: *Index, io: std.Io, roots: []const []const u8, max_depth: usize) void {
        self.walkRootsCancelable(io, roots, max_depth, null);
    }

    /// Same as `walkRoots`, stopping early if `stop` becomes true.
    pub fn walkRootsCancelable(
        self: *Index,
        io: std.Io,
        roots: []const []const u8,
        max_depth: usize,
        stop: ?*const std.atomic.Value(bool),
    ) void {
        var seen = std.StringHashMapUnmanaged(void).empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            seen.deinit(self.allocator);
        }
        for (roots) |root| {
            if (stop) |s| if (s.load(.acquire)) return;
            self.walkDir(io, root, 0, max_depth, &seen, stop);
        }
    }

    fn walkDir(
        self: *Index,
        io: std.Io,
        dir_path: []const u8,
        depth: usize,
        max_depth: usize,
        seen: *std.StringHashMapUnmanaged(void),
        stop: ?*const std.atomic.Value(bool),
    ) void {
        if (stop) |s| if (s.load(.acquire)) return;
        if (depth > max_depth or self.entries.items.len >= max_index_entries) return;
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (stop) |s| if (s.load(.acquire)) return;
            if (self.entries.items.len >= max_index_entries) return;
            if (shouldSkip(entry.name)) continue;
            const full = std.fs.path.join(self.allocator, &.{ dir_path, entry.name }) catch continue;
            defer self.allocator.free(full);

            switch (entry.kind) {
                .directory => {
                    if (!seen.contains(full)) {
                        if (self.allocator.dupe(u8, full)) |key| {
                            if (seen.put(self.allocator, key, {})) |_| {
                                var mtime_ms: i64 = 0;
                                if (dir.statFile(io, entry.name, .{})) |st| {
                                    mtime_ms = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
                                } else |_| {}
                                self.addEntry(full, entry.name, 0, mtime_ms, .directory) catch {};
                            } else |_| {
                                self.allocator.free(key);
                            }
                        } else |_| {}
                    }
                    self.walkDir(io, full, depth + 1, max_depth, seen, stop);
                },
                .file => {
                    if (seen.contains(full)) continue;
                    const key = self.allocator.dupe(u8, full) catch continue;
                    seen.put(self.allocator, key, {}) catch {
                        self.allocator.free(key);
                        continue;
                    };
                    var size: u64 = 0;
                    var mtime_ms: i64 = 0;
                    if (dir.statFile(io, entry.name, .{})) |st| {
                        size = st.size;
                        mtime_ms = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
                    } else |_| {}
                    self.addFile(full, size, mtime_ms) catch {};
                },
                else => {},
            }
        }
    }

    /// Fuzzy search favoring prefix > substring > every word in the basename > basename subsequence > path subsequence.
    pub fn search(self: *const Index, allocator: Allocator, query: []const u8, limit: usize) ![]const IndexEntry {
        const cap = if (limit == 0) 50 else @min(limit, 500);
        const Scored = struct { entry: IndexEntry, score: u16 };
        var matches: std.ArrayList(Scored) = .empty;
        defer matches.deinit(allocator);

        const q = std.mem.trim(u8, query, " \t\r\n");
        for (self.entries.items) |e| {
            if (q.len == 0) {
                try matches.append(allocator, .{ .entry = e, .score = 100 });
                if (matches.items.len >= cap) break;
                continue;
            }
            const score: u16 = fuzzyScore(e.name, e.path, q);
            if (score > 0) try matches.append(allocator, .{ .entry = e, .score = score });
        }

        std.mem.sort(Scored, matches.items, {}, struct {
            fn lessThan(_: void, a: Scored, b: Scored) bool {
                if (a.score != b.score) return a.score > b.score;
                if (a.entry.name.len != b.entry.name.len) return a.entry.name.len < b.entry.name.len;
                return std.mem.lessThan(u8, a.entry.name, b.entry.name);
            }
        }.lessThan);

        const n = @min(matches.items.len, cap);
        const out = try allocator.alloc(IndexEntry, n);
        for (matches.items[0..n], 0..) |m, i| out[i] = m.entry;
        return out;
    }
};

fn fuzzyScore(name: []const u8, path: []const u8, query: []const u8) u16 {
    if (startsWithIgnoreCase(name, query)) return 1000;
    if (containsIgnoreCase(name, query)) return 800;
    if (containsWords(name, query)) return 700;
    if (subsequenceScore(name, query)) |s| return 400 + s;
    if (containsIgnoreCase(path, query)) return 300;
    if (subsequenceScore(path, query)) |s| return 100 + s;
    return 0;
}

/// Returns a bounded bonus score (0..200) if every char of `needle` appears in order in `haystack`.
fn subsequenceScore(haystack: []const u8, needle: []const u8) ?u16 {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var ni: usize = 0;
    var consecutive: u16 = 0;
    var bonus: u16 = 0;
    var prev_matched = false;
    for (haystack, 0..) |ch, hi| {
        if (std.ascii.toLower(ch) == std.ascii.toLower(needle[ni])) {
            ni += 1;
            if (prev_matched) {
                consecutive += 1;
                bonus += @min(consecutive * 4, 20);
            } else {
                consecutive = 0;
            }
            if (hi == 0 or haystack[hi - 1] == '/' or haystack[hi - 1] == '_' or haystack[hi - 1] == '-' or haystack[hi - 1] == '.') {
                bonus += 10;
            }
            prev_matched = true;
            if (ni == needle.len) return @min(bonus, 200);
        } else {
            prev_matched = false;
        }
    }
    return null;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

/// Whether `query` is several words that are all in `haystack`: "my report" in "my-report.pdf".
fn containsWords(haystack: []const u8, query: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    var count: usize = 0;
    while (words.next()) |word| : (count += 1) {
        if (!containsIgnoreCase(haystack, word)) return false;
    }
    return count > 1;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Pure-Zig ZIP central-directory parser + Office text extraction
// ---------------------------------------------------------------------------

pub const ZipEntry = struct {
    name: []const u8,
    method: u16,
    comp_size: u32,
    uncomp_size: u32,
    local_header_off: u32,
    data_start: usize,
};

pub const ZipError = error{
    InvalidZip,
    UnsupportedCompression,
    DecompressFailed,
    OutOfMemory,
};

/// Parse a ZIP file's End-of-Central-Directory and central directory headers.
pub fn parseZip(allocator: Allocator, bytes: []const u8) ZipError![]ZipEntry {
    if (bytes.len < 22) return error.InvalidZip;

    // Locate EOCD signature (0x06054b50) scanning backward within max comment range.
    const min_off = if (bytes.len > 65557) bytes.len - 65557 else 0;
    var eocd_off: ?usize = null;
    var pos: usize = bytes.len - 22;
    while (true) {
        if (std.mem.readInt(u32, bytes[pos..][0..4], .little) == 0x06054b50) {
            eocd_off = pos;
            break;
        }
        if (pos == min_off) break;
        pos -= 1;
    }
    const eocd = eocd_off orelse return error.InvalidZip;
    const total_entries: usize = std.mem.readInt(u16, bytes[eocd + 10 ..][0..2], .little);
    const cd_size: usize = std.mem.readInt(u32, bytes[eocd + 12 ..][0..4], .little);
    const cd_off: usize = std.mem.readInt(u32, bytes[eocd + 16 ..][0..4], .little);
    if (cd_off + cd_size > bytes.len) return error.InvalidZip;

    var list: std.ArrayList(ZipEntry) = .empty;
    errdefer list.deinit(allocator);

    var cur = cd_off;
    for (0..total_entries) |_| {
        if (cur + 46 > bytes.len) return error.InvalidZip;
        if (std.mem.readInt(u32, bytes[cur..][0..4], .little) != 0x02014b50) return error.InvalidZip;
        const method = std.mem.readInt(u16, bytes[cur + 10 ..][0..2], .little);
        const comp_size = std.mem.readInt(u32, bytes[cur + 20 ..][0..4], .little);
        const uncomp_size = std.mem.readInt(u32, bytes[cur + 24 ..][0..4], .little);
        const name_len: usize = std.mem.readInt(u16, bytes[cur + 28 ..][0..2], .little);
        const extra_len: usize = std.mem.readInt(u16, bytes[cur + 30 ..][0..2], .little);
        const comment_len: usize = std.mem.readInt(u16, bytes[cur + 32 ..][0..2], .little);
        const lfh_off = std.mem.readInt(u32, bytes[cur + 42 ..][0..4], .little);
        if (cur + 46 + name_len + extra_len + comment_len > bytes.len) return error.InvalidZip;
        const name = bytes[cur + 46 .. cur + 46 + name_len];
        cur += 46 + name_len + extra_len + comment_len;

        if (@as(usize, lfh_off) + 30 > bytes.len) return error.InvalidZip;
        if (std.mem.readInt(u32, bytes[lfh_off..][0..4], .little) != 0x04034b50) return error.InvalidZip;
        const lf_name_len: usize = std.mem.readInt(u16, bytes[lfh_off + 26 ..][0..2], .little);
        const lf_extra_len: usize = std.mem.readInt(u16, bytes[lfh_off + 28 ..][0..2], .little);
        const data_start = @as(usize, lfh_off) + 30 + lf_name_len + lf_extra_len;
        if (data_start + comp_size > bytes.len) return error.InvalidZip;

        try list.append(allocator, .{
            .name = name,
            .method = method,
            .comp_size = comp_size,
            .uncomp_size = uncomp_size,
            .local_header_off = lfh_off,
            .data_start = data_start,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// Decompress one ZIP entry (method 0 = stored, method 8 = raw deflate).
pub fn readZipEntry(allocator: Allocator, zip_bytes: []const u8, entry: ZipEntry, max_out: usize) ZipError![]u8 {
    const raw = zip_bytes[entry.data_start .. entry.data_start + entry.comp_size];
    return switch (entry.method) {
        0 => {
            const len = @min(raw.len, max_out);
            return try allocator.dupe(u8, raw[0..len]);
        },
        8 => {
            var input: std.Io.Reader = .fixed(raw);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decomp: std.compress.flate.Decompress = .init(&input, .raw, &window);
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            _ = decomp.reader.streamRemaining(&out.writer) catch return error.DecompressFailed;
            const full = try out.toOwnedSlice();
            if (full.len <= max_out) return full;
            const trimmed = try allocator.dupe(u8, full[0..max_out]);
            allocator.free(full);
            return trimmed;
        },
        else => error.UnsupportedCompression,
    };
}

/// Extract plain text from Office XML fragments (`<w:p>`, `<a:p>`, `<t>`, `<si>`, `<c>`).
pub fn extractXmlText(allocator: Allocator, xml: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var in_tag = false;
    var last_was_space = true;
    while (i < xml.len) {
        const ch = xml[i];
        if (ch == '<') {
            in_tag = true;
            const end = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            const tag = xml[i + 1 .. end];
            if (std.mem.startsWith(u8, tag, "/w:p") or
                std.mem.startsWith(u8, tag, "/a:p") or
                std.mem.startsWith(u8, tag, "/row") or
                std.mem.startsWith(u8, tag, "/si") or
                std.mem.startsWith(u8, tag, "w:br") or
                std.mem.startsWith(u8, tag, "a:br"))
            {
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                    try out.append(allocator, '\n');
                    last_was_space = true;
                }
            } else if (std.mem.startsWith(u8, tag, "w:tab") or std.mem.startsWith(u8, tag, "/c")) {
                if (!last_was_space) {
                    try out.append(allocator, '\t');
                    last_was_space = true;
                }
            }
            i = end + 1;
            in_tag = false;
            continue;
        }
        if (!in_tag) {
            if (ch == '&') {
                if (std.mem.indexOfScalarPos(u8, xml, i + 1, ';')) |semi| {
                    const xml_entities = std.StaticStringMap(u8).initComptime(.{
                        .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' },
                    });
                    if (xml_entities.get(xml[i + 1 .. semi])) |d| {
                        try out.append(allocator, d);
                        last_was_space = false;
                        i = semi + 1;
                        continue;
                    }
                }
            }
            if (ch == '\r' or ch == '\n') {
                i += 1;
                continue;
            }
            try out.append(allocator, ch);
            last_was_space = (ch == ' ' or ch == '\t');
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn appendXmlEntry(allocator: Allocator, out: *std.ArrayList(u8), zip_bytes: []const u8, e: ZipEntry, header: ?[]const u8) !void {
    const xml = try readZipEntry(allocator, zip_bytes, e, max_text_preview);
    defer allocator.free(xml);
    const txt = try extractXmlText(allocator, xml);
    defer allocator.free(txt);
    if (header) |h| {
        if (txt.len == 0) return;
        try out.appendSlice(allocator, "--- ");
        try out.appendSlice(allocator, h);
        try out.appendSlice(allocator, " ---\n");
    }
    try out.appendSlice(allocator, txt);
    if (header != null) try out.append(allocator, '\n');
}

/// Extract readable text and embedded media names from docx/xlsx/pptx/zip bytes.
pub fn extractOfficeText(allocator: Allocator, zip_bytes: []const u8, ext: []const u8) ![]u8 {
    const entries = try parseZip(allocator, zip_bytes);
    defer allocator.free(entries);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (std.ascii.eqlIgnoreCase(ext, "docx")) {
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, "word/document.xml")) try appendXmlEntry(allocator, &out, zip_bytes, e, null);
        }
        try appendMediaList(allocator, &out, entries, "word/media/");
    } else if (std.ascii.eqlIgnoreCase(ext, "xlsx")) {
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, "xl/sharedStrings.xml")) try appendXmlEntry(allocator, &out, zip_bytes, e, "Shared Strings");
        }
        for (entries) |e| {
            if (std.mem.startsWith(u8, e.name, "xl/worksheets/") and std.mem.endsWith(u8, e.name, ".xml")) try appendXmlEntry(allocator, &out, zip_bytes, e, e.name);
        }
    } else if (std.ascii.eqlIgnoreCase(ext, "pptx")) {
        for (entries) |e| {
            if (std.mem.startsWith(u8, e.name, "ppt/slides/slide") and std.mem.endsWith(u8, e.name, ".xml")) try appendXmlEntry(allocator, &out, zip_bytes, e, e.name);
        }
        try appendMediaList(allocator, &out, entries, "ppt/media/");
    } else {
        for (entries) |e| {
            try out.appendSlice(allocator, e.name);
            try out.append(allocator, '\n');
        }
    }

    if (out.items.len > max_text_preview) out.shrinkRetainingCapacity(max_text_preview);
    return out.toOwnedSlice(allocator);
}

fn appendMediaList(allocator: Allocator, out: *std.ArrayList(u8), entries: []const ZipEntry, prefix: []const u8) !void {
    var wrote_header = false;
    for (entries) |e| {
        if (!std.mem.startsWith(u8, e.name, prefix)) continue;
        if (!wrote_header) {
            try out.appendSlice(allocator, "\n--- Embedded Media ---\n");
            wrote_header = true;
        }
        try out.appendSlice(allocator, e.name);
        try out.append(allocator, '\n');
    }
}

pub fn hexdump(allocator: Allocator, data: []const u8, max_bytes: usize) ![]u8 {
    const n = @min(data.len, max_bytes);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var off: usize = 0;
    while (off < n) : (off += 16) {
        const line = data[off..@min(off + 16, n)];
        try out.writer.print("{x:0>6}  ", .{off});
        for (0..16) |i| {
            if (i < line.len) try out.writer.print("{x:0>2} ", .{line[i]}) else try out.writer.writeAll("   ");
        }
        try out.writer.writeAll(" |");
        for (line) |b| {
            const ch: u8 = if (b >= 32 and b < 127) b else '.';
            try out.writer.writeByte(ch);
        }
        try out.writer.writeAll("|\n");
    }
    return out.toOwnedSlice();
}

pub const Preview = struct {
    kind: Kind,
    mime: []const u8,
    language: []const u8,
    text: []u8,
    size: u64,
};

pub fn previewFile(allocator: Allocator, io: std.Io, path: []const u8) !Preview {
    const info = classify(path);
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const st = try file.stat(io);
    const size = st.size;

    const text: []u8 = switch (info.kind) {
        .text, .code => blk: {
            const n = @min(@as(usize, @intCast(size)), max_text_preview);
            const buf = try allocator.alloc(u8, n);
            const got = try file.readPositionalAll(io, buf, 0);
            break :blk if (got == n) buf else try allocator.realloc(buf, got);
        },
        .office, .archive => blk: {
            const ext = extensionOf(path);
            if (std.ascii.eqlIgnoreCase(ext, "docx") or
                std.ascii.eqlIgnoreCase(ext, "xlsx") or
                std.ascii.eqlIgnoreCase(ext, "pptx") or
                std.ascii.eqlIgnoreCase(ext, "zip"))
            {
                const max_zip = 16 * 1024 * 1024;
                if (size > max_zip) break :blk try allocator.dupe(u8, "(archive too large to preview)");
                const buf = try allocator.alloc(u8, @intCast(size));
                defer allocator.free(buf);
                const got = try file.readPositionalAll(io, buf, 0);
                break :blk extractOfficeText(allocator, buf[0..got], ext) catch
                    try allocator.dupe(u8, "(could not read archive)");
            }
            break :blk try allocator.dupe(u8, "");
        },
        .binary => blk: {
            const n = @min(@as(usize, @intCast(size)), max_hexdump_bytes);
            var buf: [max_hexdump_bytes]u8 = undefined;
            const got = try file.readPositionalAll(io, buf[0..n], 0);
            break :blk try hexdump(allocator, buf[0..got], got);
        },
        .image, .video, .audio, .pdf, .directory => try allocator.dupe(u8, ""),
    };

    return .{
        .kind = info.kind,
        .mime = info.mime,
        .language = info.language,
        .text = text,
        .size = size,
    };
}
