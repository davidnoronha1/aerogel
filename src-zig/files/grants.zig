//! Host-side file capability grants served at `/_aerogel/file/<token>`.
//!
//! Each grant maps a random 128-bit CSPRNG token (32 lowercase hex chars) to a
//! single canonical regular file plus explicit `read`/`write` rights and its
//! expected `(dev, ino, size, mtime)` identity. URLs never carry paths; unknown,
//! malformed, or revoked tokens return 404.
//!
//! GET/HEAD support byte-range streaming (`206`, `416`, `If-Range`,
//! `If-None-Match`) with bounded 256 KiB `pread` chunks and never compress.
//! PUT (write grants only) streams the request body directly into a same-dir
//! temp file (`O_EXCL`), preserves POSIX permissions, `fsync`s, atomically
//! `rename`s, and `fsync`s the parent directory. Append-style incremental PUTs
//! verify `X-Aerogel-Base-Length` + `X-Aerogel-Base-Sha256` and reuse the
//! verified prefix via `copy_file_range(2)`.
//!
//! In daemon mode the response is driven by a non-blocking event loop
//! (`daemon/http_conn.zig`). When the response object allows it
//! (`res.can_defer`), GET hands the open file and range back to the loop
//! (`res.deferred = .file`), which sends it in 256 KiB slices, and PUT hands
//! back an `UploadJob`: the loop feeds it the body as it arrives and the slow
//! steps (base hash and copy, fsync, atomic replace) run on the save worker.
//! Standalone mode keeps the blocking, thread-per-connection path below.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const pfs = platform.fs;
const mime = @import("../util/mime.zig");
const sync = @import("../util/sync.zig");
const log_mod = @import("../util/log.zig");

pub const FilePathPrefix = "/_aerogel/file/";
pub const TokenLen: usize = 32;
pub const Token = [TokenLen]u8;
pub const ChunkSize: usize = 256 * 1024;
const PATH_MAX: usize = pfs.max_path_bytes;

pub const AG_FILE_READ: c_int = 1;
pub const AG_FILE_WRITE: c_int = 2;

pub const GrantFlags = struct {
    read: bool = true,
    write: bool = false,

    pub fn fromC(flags: c_int) GrantFlags {
        return .{
            .read = (flags & AG_FILE_READ) != 0,
            .write = (flags & AG_FILE_WRITE) != 0,
        };
    }
};

pub const FileIdentity = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,

    pub fn mtimeMs(self: FileIdentity) i64 {
        return self.mtime_sec * 1000 + @divTrunc(@as(i64, self.mtime_nsec), 1_000_000);
    }

    pub fn eql(self: FileIdentity, other: FileIdentity) bool {
        return self.dev == other.dev and
            self.ino == other.ino and
            self.size == other.size and
            self.mtime_sec == other.mtime_sec and
            self.mtime_nsec == other.mtime_nsec;
    }

    /// Strong ETag derived from (dev, ino, size, mtime_sec, mtime_nsec).
    /// Output is the unquoted hex tag; callers quote it for HTTP headers.
    pub fn formatTag(self: FileIdentity, buf: *[96]u8) []const u8 {
        return std.fmt.bufPrint(
            buf,
            "{x}-{x}-{x}-{x}-{x}",
            .{ self.dev, self.ino, self.size, self.mtime_sec, self.mtime_nsec },
        ) catch unreachable;
    }

    pub fn formatQuoted(self: FileIdentity, buf: *[98]u8) []const u8 {
        var raw: [96]u8 = undefined;
        const tag = self.formatTag(&raw);
        return std.fmt.bufPrint(buf, "\"{s}\"", .{tag}) catch unreachable;
    }
};

pub const GrantInfo = struct {
    token: Token,
    path: []u8,
    identity: FileIdentity,
    mode: u32,
    content_type: []const u8,
};

const GrantEntry = struct {
    path: [:0]u8,
    dir_path: [:0]u8,
    basename: []const u8,
    content_type: []const u8,
    can_read: bool,
    can_write: bool,
    identity: FileIdentity,
    mode: u32,
    /// Owner scope. `0` means the registry's default (app-wide) scope, used by
    /// standalone mode and by native-module `grant_file` calls. Daemon mode
    /// assigns a fresh non-zero scope per window so `revokeScope` can drop a
    /// window's launcher grants when its target closes.
    scope: u64 = 0,
};

const GrantSnapshot = struct {
    path: [:0]u8,
    dir_path: [:0]u8,
    basename: []u8,
    content_type: []const u8,
    can_read: bool,
    can_write: bool,
    identity: FileIdentity,
    mode: u32,

    fn deinit(self: *GrantSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        alloc.free(self.dir_path);
        alloc.free(self.basename);
    }
};

pub const RangeResult = union(enum) {
    full,
    partial: struct { start: u64, end: u64 },
    unsatisfiable,
};

/// Parse a single HTTP `Range` header (`bytes=a-b`, `bytes=a-`, `bytes=-n`).
/// Multi-range headers return the first satisfiable range.
pub fn parseRangeHeader(header: []const u8, file_size: u64) RangeResult {
    const trimmed = std.mem.trim(u8, header, " \t");
    if (trimmed.len < 6 or !std.ascii.eqlIgnoreCase(trimmed[0..6], "bytes=")) {
        return .full;
    }
    const spec_all = trimmed[6..];
    var parts = std.mem.splitScalar(u8, spec_all, ',');
    var saw_any = false;
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        saw_any = true;
        const dash = std.mem.indexOfScalar(u8, part, '-') orelse return .unsatisfiable;
        const start_s = std.mem.trim(u8, part[0..dash], " \t");
        const end_s = std.mem.trim(u8, part[dash + 1 ..], " \t");

        if (start_s.len == 0 and end_s.len == 0) return .unsatisfiable;

        if (file_size == 0) return .unsatisfiable;

        if (start_s.len == 0) {
            // Suffix range: bytes=-n
            const suffix = std.fmt.parseInt(u64, end_s, 10) catch return .unsatisfiable;
            if (suffix == 0) return .unsatisfiable;
            const take = @min(suffix, file_size);
            return .{ .partial = .{ .start = file_size - take, .end = file_size - 1 } };
        }

        const start = std.fmt.parseInt(u64, start_s, 10) catch return .unsatisfiable;
        if (start >= file_size) continue;

        if (end_s.len == 0) {
            return .{ .partial = .{ .start = start, .end = file_size - 1 } };
        }

        const end = std.fmt.parseInt(u64, end_s, 10) catch return .unsatisfiable;
        if (end < start) return .unsatisfiable;
        return .{ .partial = .{ .start = start, .end = @min(end, file_size - 1) } };
    }
    return if (saw_any) .unsatisfiable else .full;
}

/// Strip optional quotes and `W/` weak indicator around an ETag token.
fn stripEtagQuotes(raw: []const u8) struct { weak: bool, value: []const u8 } {
    var s = std.mem.trim(u8, raw, " \t");
    var weak = false;
    if (s.len >= 2 and s[0] == 'W' and s[1] == '/') {
        weak = true;
        s = s[2..];
    }
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        s = s[1 .. s.len - 1];
    }
    return .{ .weak = weak, .value = s };
}

/// Match an `If-Match` (strong) or `If-None-Match` (weak) header value against an unquoted ETag.
pub fn etagMatches(header_val: []const u8, etag_raw: []const u8, strong: bool) bool {
    var it = std.mem.splitScalar(u8, header_val, ',');
    while (it.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " \t");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, "*")) return true;
        const parsed = stripEtagQuotes(trimmed);
        if (strong and parsed.weak) continue;
        if (std.mem.eql(u8, parsed.value, etag_raw)) return true;
    }
    return false;
}

/// RFC 9110 §13.1.5 `If-Range` check (strong ETag comparison only).
pub fn ifRangeMatches(header_val: []const u8, etag_raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, header_val, " \t");
    if (trimmed.len == 0) return true;
    const parsed = stripEtagQuotes(trimmed);
    if (parsed.weak) return false;
    return std.mem.eql(u8, parsed.value, etag_raw);
}

pub fn isValidToken(token: []const u8) bool {
    if (token.len != TokenLen) return false;
    for (token) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    }
    return true;
}

fn generateCsprngToken(io: std.Io) !Token {
    _ = io;
    var raw: [16]u8 = undefined;
    platform.random.fill(&raw) catch return error.RandomFailed;
    return std.fmt.bytesToHex(raw, .lower);
}

const StatResult = struct { id: FileIdentity, mode: u32, is_reg: bool };

fn statFd(fd: pfs.Fd) !StatResult {
    const st = pfs.fstat(fd) catch return error.StatFailed;
    return .{
        .id = .{
            .dev = st.id.dev,
            .ino = st.id.ino,
            .size = st.id.size,
            .mtime_sec = st.id.mtime_sec,
            .mtime_nsec = st.id.mtime_nsec,
        },
        .mode = st.mode,
        .is_reg = st.kind == .file,
    };
}

fn openNoFollowRead(path_z: [*:0]const u8) !pfs.Fd {
    return pfs.openReadNoFollow(path_z) catch |err| switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.SymlinkRefused => error.SymlinkRefused,
        error.AccessDenied => error.AccessDenied,
        else => error.OpenFailed,
    };
}

pub const LaunchFileProbe = struct {
    /// Canonical absolute path (symlinks resolved), owned by the caller.
    path: []u8,
    /// Whether the probing process may also write the file.
    can_write: bool,
};

/// Resolve and open `path` **as the calling process** (a launcher resolving a
/// CLI argument against its own cwd/credentials) and confirm it is a readable
/// regular file. The daemon re-resolves and re-opens the canonical path itself
/// in `grantWithInfoScoped`, so this is a client-side pre-check, not a trust
/// boundary.
pub fn probeLaunchPath(allocator: std.mem.Allocator, path: []const u8) !LaunchFileProbe {
    if (path.len == 0 or path.len >= PATH_MAX) return error.InvalidPath;

    var in_buf: [PATH_MAX]u8 = undefined;
    @memcpy(in_buf[0..path.len], path);
    in_buf[path.len] = 0;
    const in_z: [*:0]const u8 = @ptrCast(&in_buf);

    var real_buf: pfs.PathBuf = undefined;
    const real_slice = pfs.canonicalize(in_z, &real_buf) catch return error.FileNotFound;

    const fd = try openNoFollowRead(real_slice.ptr);
    defer pfs.close(fd);
    const st = try statFd(fd);
    if (!st.is_reg) return error.NotRegularFile;

    const can_write = pfs.isWritable(real_slice.ptr);
    return .{
        .path = try allocator.dupe(u8, real_slice),
        .can_write = can_write,
    };
}

fn preadAll(fd: pfs.Fd, buf: []u8, offset: u64) !usize {
    return pfs.preadAll(fd, buf, offset) catch error.ReadFailed;
}

fn writeAllFd(fd: pfs.Fd, buf: []const u8) !void {
    return pfs.writeAll(fd, buf) catch error.WriteFailed;
}

fn copyPrefixToFd(src_fd: pfs.Fd, dst_fd: pfs.Fd, count: u64, scratch: []u8) !void {
    return pfs.copyRange(src_fd, 0, dst_fd, count, scratch) catch |err| switch (err) {
        error.UnexpectedEof => error.UnexpectedEof,
        error.ReadFailed => error.ReadFailed,
        error.WriteFailed => error.WriteFailed,
        else => error.CopyFailed,
    };
}

fn hashPrefixSha256(fd: pfs.Fd, length: u64, scratch: []u8) ![64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: u64 = 0;
    while (offset < length) {
        const to_read: usize = @intCast(@min(length - offset, scratch.len));
        const n = try preadAll(fd, scratch[0..to_read], offset);
        if (n == 0) return error.UnexpectedEof;
        hasher.update(scratch[0..n]);
        offset += n;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn fsyncDir(dir_z: [*:0]const u8) void {
    pfs.syncDir(dir_z);
}

fn originMatches(expected_origin: []const u8, origin_val: []const u8) bool {
    const localhost = "http://localhost:";
    const loopback = "http://127.0.0.1:";
    return std.ascii.eqlIgnoreCase(origin_val, expected_origin) or
        (std.mem.startsWith(u8, expected_origin, localhost) and std.mem.startsWith(u8, origin_val, loopback) and
            std.mem.eql(u8, expected_origin[localhost.len..], origin_val[loopback.len..])) or
        (std.mem.startsWith(u8, expected_origin, loopback) and std.mem.startsWith(u8, origin_val, localhost) and
            std.mem.eql(u8, expected_origin[loopback.len..], origin_val[localhost.len..]));
}

fn writeRawHeadResponse(
    res: anytype,
    status: u16,
    reason: []const u8,
    content_length: u64,
    headers: []const std.http.Header,
) !void {
    if (res.sent) return error.ResponseAlreadySent;
    res.sent = true;
    const out = res.http.server.out;
    try out.print("HTTP/1.1 {d} {s}\r\n", .{ status, reason });
    if (!res.keep_alive) try out.writeAll("connection: close\r\n");
    try out.print("content-length: {d}\r\n", .{content_length});
    for (headers) |h| {
        try out.writeAll(h.name);
        try out.writeAll(": ");
        try out.writeAll(h.value);
        try out.writeAll("\r\n");
    }
    try out.writeAll("\r\n");
    try out.flush();
}

fn canDefer(res: anytype) bool {
    const T = @TypeOf(res.*);
    return @hasField(T, "can_defer") and res.can_defer;
}

/// Minimal response writer for replies produced outside the middleware stack
/// (the deferred PUT completes on a later loop iteration). Same wire format as
/// `std.http.Server.Request.respond`.
pub const RawResponse = struct {
    out: *std.Io.Writer,
    sent: bool = false,
    keep_alive: bool = false,

    pub fn sendWithHeaderSlice(self: *RawResponse, status: u16, body: []const u8, headers: []const std.http.Header) !void {
        if (self.sent) return error.ResponseAlreadySent;
        self.sent = true;
        const st: std.http.Status = @fromBackingInt(@intCast(status));
        const close = if (self.keep_alive and status < 400) "" else "connection: close\r\n";
        try self.out.print("HTTP/1.1 {d} {s}\r\n{s}content-length: {d}\r\n", .{ status, st.phrase() orelse "", close, body.len });
        for (headers) |h| {
            try self.out.writeAll(h.name);
            try self.out.writeAll(": ");
            try self.out.writeAll(h.value);
            try self.out.writeAll("\r\n");
        }
        try self.out.writeAll("\r\n");
        try self.out.writeAll(body);
    }

    pub fn send(self: *RawResponse, status: u16, content_type: []const u8, body: []const u8) !void {
        const hdrs = [_]std.http.Header{.{ .name = "Content-Type", .value = content_type }};
        try self.sendWithHeaderSlice(status, body, &hdrs);
    }
};

pub const FileGrants = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: sync.Mutex = .{},
    grants: std.StringHashMap(GrantEntry),
    temp_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*FileGrants {
        const self = try allocator.create(FileGrants);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .grants = std.StringHashMap(GrantEntry).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *FileGrants) void {
        self.revokeAll();
        self.grants.deinit();
        self.allocator.destroy(self);
    }

    pub fn grant(self: *FileGrants, path: []const u8, flags: GrantFlags) !Token {
        const info = try self.grantWithInfo(path, flags);
        self.allocator.free(info.path);
        return info.token;
    }

    pub fn grantWithInfo(self: *FileGrants, path: []const u8, flags: GrantFlags) !GrantInfo {
        return self.grantWithInfoScoped(path, flags, 0);
    }

    /// Like `grantWithInfo`, but tags the grant with an owner scope. Revoke the
    /// whole scope with `revokeScope` (daemon mode uses one scope per window).
    pub fn grantWithInfoScoped(self: *FileGrants, path: []const u8, flags: GrantFlags, scope: u64) !GrantInfo {
        if (path.len == 0 or path.len >= PATH_MAX) return error.InvalidPath;
        if (!flags.read and !flags.write) return error.InvalidFlags;

        var in_buf: [PATH_MAX]u8 = undefined;
        @memcpy(in_buf[0..path.len], path);
        in_buf[path.len] = 0;
        const in_z: [*:0]const u8 = @ptrCast(&in_buf);

        var real_buf: pfs.PathBuf = undefined;
        const real_slice = pfs.canonicalize(in_z, &real_buf) catch return error.FileNotFound;

        const fd = try openNoFollowRead(real_slice.ptr);
        defer pfs.close(fd);
        const st = try statFd(fd);
        if (!st.is_reg) return error.NotRegularFile;

        const dir_slice = std.fs.path.dirname(real_slice) orelse "/";
        const base_slice = std.fs.path.basename(real_slice);
        const ct = mime.getMimeType(std.fs.path.extension(base_slice));

        const token = try generateCsprngToken(self.io);
        const key_owned = try self.allocator.dupe(u8, &token);
        errdefer self.allocator.free(key_owned);
        const path_owned = try self.allocator.dupeSentinel(u8, real_slice, 0);
        errdefer self.allocator.free(path_owned);
        const dir_owned = try self.allocator.dupeSentinel(u8, dir_slice, 0);
        errdefer self.allocator.free(dir_owned);
        const info_path = try self.allocator.dupe(u8, real_slice);
        errdefer self.allocator.free(info_path);

        self.lock.lock();
        defer self.lock.unlock();
        try self.grants.put(key_owned, .{
            .path = path_owned,
            .dir_path = dir_owned,
            .basename = std.fs.path.basename(path_owned),
            .content_type = ct,
            .can_read = flags.read,
            .can_write = flags.write,
            .identity = st.id,
            .mode = st.mode,
            .scope = scope,
        });

        return .{
            .token = token,
            .path = info_path,
            .identity = st.id,
            .mode = st.mode,
            .content_type = ct,
        };
    }

    pub fn revoke(self: *FileGrants, token: []const u8) bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.grants.fetchRemove(token)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.path);
            self.allocator.free(kv.value.dir_path);
            return true;
        }
        return false;
    }

    /// Revoke every grant tagged with `scope`; returns how many were dropped.
    /// Scopes are small (one window's launcher files), so the repeated scan is
    /// cheaper than allocating a temporary key list under the registry lock.
    pub fn revokeScope(self: *FileGrants, scope: u64) usize {
        self.lock.lock();
        defer self.lock.unlock();
        var removed: usize = 0;
        while (true) {
            var found: ?[]const u8 = null;
            var it = self.grants.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.scope == scope) {
                    found = kv.key_ptr.*;
                    break;
                }
            }
            const key = found orelse break;
            if (self.grants.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value.path);
                self.allocator.free(kv.value.dir_path);
                removed += 1;
            } else break;
        }
        return removed;
    }

    /// Number of live grants (diagnostics/tests).
    pub fn count(self: *FileGrants) usize {
        self.lock.lock();
        defer self.lock.unlock();
        return self.grants.count();
    }

    pub fn revokeAll(self: *FileGrants) void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.grants.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.path);
            self.allocator.free(kv.value_ptr.dir_path);
        }
        self.grants.clearRetainingCapacity();
    }

    fn snapshot(self: *FileGrants, token: []const u8) ?GrantSnapshot {
        if (!isValidToken(token)) return null;
        self.lock.lock();
        defer self.lock.unlock();
        const entry = self.grants.get(token) orelse return null;
        const p = self.allocator.dupeSentinel(u8, entry.path, 0) catch return null;
        const d = self.allocator.dupeSentinel(u8, entry.dir_path, 0) catch {
            self.allocator.free(p);
            return null;
        };
        const b = self.allocator.dupe(u8, entry.basename) catch {
            self.allocator.free(p);
            self.allocator.free(d);
            return null;
        };
        return .{
            .path = p,
            .dir_path = d,
            .basename = b,
            .content_type = entry.content_type,
            .can_read = entry.can_read,
            .can_write = entry.can_write,
            .identity = entry.identity,
            .mode = entry.mode,
        };
    }

    fn updateIdentity(self: *FileGrants, token: []const u8, new_id: FileIdentity, new_mode: u32) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.grants.getPtr(token)) |entry| {
            entry.identity = new_id;
            entry.mode = new_mode;
        }
    }

    /// Handle `GET`, `HEAD`, `PUT`, and `OPTIONS` for `/_aerogel/file/<token>`.
    pub fn handleRequest(
        self: *FileGrants,
        req: anytype,
        res: anytype,
        token: []const u8,
        expected_origin: []const u8,
        strict_origin: bool,
    ) !void {
        const origin_hdr = req.header("Origin");
        var cors_origin: ?[]const u8 = null;
        if (origin_hdr) |orig| {
            if (strict_origin and !originMatches(expected_origin, orig)) {
                log_mod.logger.warn("[FILE] Rejected origin '{s}' (expected '{s}')", .{ orig, expected_origin });
                try res.send(403, "text/plain; charset=utf-8", "Forbidden");
                return;
            }
            if (!strict_origin and !std.mem.eql(u8, orig, "null") and !originMatches(expected_origin, orig)) {
                try res.send(403, "text/plain; charset=utf-8", "Forbidden");
                return;
            }
            if (originMatches(expected_origin, orig)) {
                cors_origin = orig;
            }
        }

        if (std.mem.eql(u8, req.method, "OPTIONS")) {
            var hdrs: [6]std.http.Header = undefined;
            var n: usize = 0;
            if (cors_origin) |co| {
                hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
                n += 1;
                hdrs[n] = .{ .name = "Vary", .value = "Origin" };
                n += 1;
            }
            hdrs[n] = .{ .name = "Access-Control-Allow-Methods", .value = "GET, HEAD, PUT, OPTIONS" };
            n += 1;
            hdrs[n] = .{ .name = "Access-Control-Allow-Headers", .value = "Range, If-Range, If-Match, If-None-Match, Content-Type, X-Aerogel-Base-Length, X-Aerogel-Base-Sha256, X-Aerogel-Force" };
            n += 1;
            hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "ETag, Content-Range, Content-Length, Accept-Ranges, X-Aerogel-Size, X-Aerogel-Mtime-Ms" };
            n += 1;
            hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
            n += 1;
            try res.sendWithHeaderSlice(204, "", hdrs[0..n]);
            return;
        }

        var snap = self.snapshot(token) orelse {
            try res.send(404, "text/plain; charset=utf-8", "Not Found");
            return;
        };
        defer snap.deinit(self.allocator);

        if (std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "HEAD")) {
            const is_head = std.mem.eql(u8, req.method, "HEAD");
            return self.serveGetOrHead(req, res, &snap, is_head, cors_origin);
        }
        if (std.mem.eql(u8, req.method, "PUT")) {
            return self.servePut(req, res, token, &snap, cors_origin);
        }
        try res.send(405, "text/plain; charset=utf-8", "Method Not Allowed");
    }

    fn sendConflict(
        self: *FileGrants,
        res: anytype,
        status: u16,
        err_code: []const u8,
        current_id: FileIdentity,
        cors_origin: ?[]const u8,
    ) !void {
        _ = self;
        return sendConflictResponse(res, status, err_code, current_id, cors_origin);
    }

    fn serveGetOrHead(
        self: *FileGrants,
        req: anytype,
        res: anytype,
        snap: *const GrantSnapshot,
        is_head: bool,
        cors_origin: ?[]const u8,
    ) !void {
        if (!snap.can_read) {
            try res.send(403, "text/plain; charset=utf-8", "Forbidden");
            return;
        }

        const fd = openNoFollowRead(snap.path.ptr) catch |err| {
            return switch (err) {
                error.FileNotFound => res.send(404, "text/plain; charset=utf-8", "Not Found"),
                error.SymlinkRefused => res.send(412, "text/plain; charset=utf-8", "File replaced by symlink"),
                error.AccessDenied => res.send(403, "text/plain; charset=utf-8", "Forbidden"),
                else => res.send(500, "text/plain; charset=utf-8", "Open Failed"),
            };
        };
        var fd_owned = true;
        defer if (fd_owned) pfs.close(fd);

        const st = statFd(fd) catch {
            try res.send(500, "text/plain; charset=utf-8", "Stat Failed");
            return;
        };
        if (!st.is_reg) {
            try res.send(412, "text/plain; charset=utf-8", "File is no longer a regular file");
            return;
        }

        // Refuse mixed bytes if the file was modified or replaced externally since grant/save.
        if (!st.id.eql(snap.identity)) {
            return self.sendConflict(res, 412, "file_changed", st.id, cors_origin);
        }

        var raw_tag: [96]u8 = undefined;
        var quoted_tag: [98]u8 = undefined;
        const etag_raw = st.id.formatTag(&raw_tag);
        const etag_q = st.id.formatQuoted(&quoted_tag);

        if (req.header("If-Match")) |im| {
            if (!etagMatches(im, etag_raw, true)) {
                return self.sendConflict(res, 412, "etag_mismatch", st.id, cors_origin);
            }
        }

        if (req.header("If-None-Match")) |inm| {
            if (etagMatches(inm, etag_raw, false)) {
                var hdrs: [5]std.http.Header = undefined;
                var n: usize = 0;
                hdrs[n] = .{ .name = "ETag", .value = etag_q };
                n += 1;
                hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
                n += 1;
                if (cors_origin) |co| {
                    hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
                    n += 1;
                    hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "ETag" };
                    n += 1;
                    hdrs[n] = .{ .name = "Vary", .value = "Origin" };
                    n += 1;
                }
                try res.sendWithHeaderSlice(304, "", hdrs[0..n]);
                return;
            }
        }

        var range_res: RangeResult = .full;
        if (req.header("Range")) |range_hdr| {
            const use_range = if (req.header("If-Range")) |ir| ifRangeMatches(ir, etag_raw) else true;
            if (use_range) {
                range_res = parseRangeHeader(range_hdr, st.id.size);
            }
        }

        if (range_res == .unsatisfiable) {
            var cr_buf: [64]u8 = undefined;
            const cr = std.fmt.bufPrint(&cr_buf, "bytes */{d}", .{st.id.size}) catch "bytes */*";
            var hdrs: [6]std.http.Header = undefined;
            var n: usize = 0;
            hdrs[n] = .{ .name = "Content-Range", .value = cr };
            n += 1;
            hdrs[n] = .{ .name = "ETag", .value = etag_q };
            n += 1;
            hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
            n += 1;
            if (cors_origin) |co| {
                hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
                n += 1;
                hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "Content-Range, ETag" };
                n += 1;
                hdrs[n] = .{ .name = "Vary", .value = "Origin" };
                n += 1;
            }
            try res.sendWithHeaderSlice(416, "", hdrs[0..n]);
            return;
        }

        var start: u64 = 0;
        var length: u64 = st.id.size;
        var status: u16 = 200;
        var cr_buf: [96]u8 = undefined;
        var content_range: ?[]const u8 = null;

        switch (range_res) {
            .partial => |r| {
                start = r.start;
                length = r.end - r.start + 1;
                status = 206;
                content_range = std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ r.start, r.end, st.id.size }) catch null;
            },
            else => {},
        }

        var hdrs: [10]std.http.Header = undefined;
        var n: usize = 0;
        hdrs[n] = .{ .name = "Content-Type", .value = snap.content_type };
        n += 1;
        hdrs[n] = .{ .name = "Accept-Ranges", .value = "bytes" };
        n += 1;
        hdrs[n] = .{ .name = "ETag", .value = etag_q };
        n += 1;
        hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
        n += 1;
        hdrs[n] = .{ .name = "X-Content-Type-Options", .value = "nosniff" };
        n += 1;
        if (content_range) |cr| {
            hdrs[n] = .{ .name = "Content-Range", .value = cr };
            n += 1;
        }
        if (cors_origin) |co| {
            hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
            n += 1;
            hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "ETag, Content-Range, Content-Length, Accept-Ranges" };
            n += 1;
            hdrs[n] = .{ .name = "Vary", .value = "Origin" };
            n += 1;
        }

        if (is_head) {
            const phrase = if (status == 206) "Partial Content" else "OK";
            try writeRawHeadResponse(res, status, phrase, length, hdrs[0..n]);
            return;
        }

        if (canDefer(res)) {
            // Event loop: write the head now, hand the open file and range to
            // the loop, which sends it in slices between other connections.
            const phrase = if (status == 206) "Partial Content" else "OK";
            try writeRawHeadResponse(res, status, phrase, length, hdrs[0..n]);
            res.deferred = .{ .file = .{ .handle = fd, .offset = start, .length = length } };
            fd_owned = false;
            return;
        }

        if (res.sent) return error.ResponseAlreadySent;
        res.sent = true;

        var body_buf: [16 * 1024]u8 = undefined;
        var body = try res.http.respondStreaming(&body_buf, .{
            .content_length = length,
            .respond_options = .{
                .status = if (status == 206) .partial_content else .ok,
                .keep_alive = res.keep_alive,
                .extra_headers = hdrs[0..n],
            },
        });

        const chunk = try self.allocator.alloc(u8, ChunkSize);
        defer self.allocator.free(chunk);

        var offset: u64 = start;
        var remaining: u64 = length;
        while (remaining > 0) {
            const to_read: usize = @intCast(@min(remaining, chunk.len));
            const nread = try preadAll(fd, chunk[0..to_read], offset);
            if (nread == 0) break;
            try body.writer.writeAll(chunk[0..nread]);
            offset += nread;
            remaining -= nread;
        }
        if (remaining != 0) return error.UnexpectedEof;
        try body.end();
    }

    fn servePut(
        self: *FileGrants,
        req: anytype,
        res: anytype,
        token: []const u8,
        snap: *const GrantSnapshot,
        cors_origin: ?[]const u8,
    ) !void {
        if (!snap.can_write) {
            try res.send(403, "text/plain; charset=utf-8", "Write not granted");
            return;
        }

        const force_hdr = req.header("X-Aerogel-Force");
        const force = if (force_hdr) |v|
            std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")
        else
            false;
        const if_match = req.header("If-Match");
        const base_len_hdr = req.header("X-Aerogel-Base-Length");
        const base_sha_hdr = req.header("X-Aerogel-Base-Sha256");

        if ((base_len_hdr != null) != (base_sha_hdr != null)) {
            try res.send(400, "text/plain; charset=utf-8", "Both X-Aerogel-Base-Length and X-Aerogel-Base-Sha256 are required");
            return;
        }

        const orig_fd = openNoFollowRead(snap.path.ptr) catch |err| {
            return switch (err) {
                error.FileNotFound => res.send(404, "text/plain; charset=utf-8", "Not Found"),
                error.SymlinkRefused => res.send(412, "text/plain; charset=utf-8", "File replaced by symlink"),
                error.AccessDenied => res.send(403, "text/plain; charset=utf-8", "Forbidden"),
                else => res.send(500, "text/plain; charset=utf-8", "Open Failed"),
            };
        };
        var orig_owned = true;
        defer if (orig_owned) pfs.close(orig_fd);

        const st = statFd(orig_fd) catch {
            try res.send(500, "text/plain; charset=utf-8", "Stat Failed");
            return;
        };
        if (!st.is_reg) {
            try res.send(412, "text/plain; charset=utf-8", "Target is not a regular file");
            return;
        }

        var raw_tag: [96]u8 = undefined;
        const current_etag_raw = st.id.formatTag(&raw_tag);

        if (!force) {
            const im = if_match orelse {
                return self.sendConflict(res, 412, "if_match_required", st.id, cors_origin);
            };
            if (!etagMatches(im, current_etag_raw, true)) {
                return self.sendConflict(res, 412, "etag_mismatch", st.id, cors_origin);
            }
        }

        var append_base_len: ?u64 = null;
        var want_sha: [64]u8 = undefined;
        if (base_len_hdr) |bl_s| {
            const base_len = std.fmt.parseInt(u64, std.mem.trim(u8, bl_s, " \t"), 10) catch {
                try res.send(400, "text/plain; charset=utf-8", "Invalid X-Aerogel-Base-Length");
                return;
            };
            const sha_trimmed = std.mem.trim(u8, base_sha_hdr.?, " \t");
            if (sha_trimmed.len != 64) {
                try res.send(400, "text/plain; charset=utf-8", "Invalid X-Aerogel-Base-Sha256");
                return;
            }
            if (base_len > st.id.size) {
                return self.sendConflict(res, 409, "base_length_exceeds_size", st.id, cors_origin);
            }
            @memcpy(&want_sha, sha_trimmed);
            append_base_len = base_len;
        }

        if (canDefer(res)) {
            // Event loop: create the temp file now; the base check and copy,
            // the body and the commit continue in `UploadJob`.
            const job = UploadJob.create(self, token, snap, orig_fd, st, append_base_len, want_sha, cors_origin) catch |err| {
                return res.send(500, "text/plain; charset=utf-8", tempErrorText(err));
            };
            orig_owned = false;
            res.deferred = .{ .upload = job };
            return;
        }

        const scratch = try self.allocator.alloc(u8, ChunkSize);
        defer self.allocator.free(scratch);

        if (append_base_len) |base_len| {
            const got_sha = hashPrefixSha256(orig_fd, base_len, scratch) catch {
                try res.send(500, "text/plain; charset=utf-8", "Failed to hash base file");
                return;
            };
            if (!std.ascii.eqlIgnoreCase(&got_sha, &want_sha)) {
                return self.sendConflict(res, 409, "base_hash_mismatch", st.id, cors_origin);
            }
        }

        // Create temp file in same directory so rename(2) is atomic.
        var tmp_buf: [PATH_MAX]u8 = undefined;
        const tmp = self.createTemp(snap, st.mode, &tmp_buf) catch |err| {
            try res.send(500, "text/plain; charset=utf-8", tempErrorText(err));
            return;
        };
        const tmp_fd = tmp.fd;
        const tmp_path_z = tmp.path;

        var renamed = false;
        defer {
            if (!renamed) pfs.unlink(tmp_path_z.ptr);
        }
        var tmp_open = true;
        defer {
            if (tmp_open) pfs.close(tmp_fd);
        }

        if (append_base_len) |base_len| {
            try copyPrefixToFd(orig_fd, tmp_fd, base_len, scratch);
        }

        // Stream request body directly to tmp_fd in bounded 256 KiB chunks.
        const has_body = req.http.head.transfer_encoding != .none or (req.http.head.content_length orelse 0) > 0;
        if (has_body) {
            var body_transfer_buf: [16 * 1024]u8 = undefined;
            const body_reader = req.http.readerExpectContinue(&body_transfer_buf) catch |err| switch (err) {
                error.HttpExpectationFailed => {
                    try res.send(417, "text/plain; charset=utf-8", "Expectation Failed");
                    return;
                },
                error.WriteFailed => return error.WriteFailed,
            };
            while (true) {
                const n = try body_reader.readSliceShort(scratch);
                if (n == 0) break;
                try writeAllFd(tmp_fd, scratch[0..n]);
            }
        }

        pfs.syncFile(tmp_fd) catch {
            try res.send(500, "text/plain; charset=utf-8", "fsync failed");
            return;
        };

        const new_st = statFd(tmp_fd) catch {
            try res.send(500, "text/plain; charset=utf-8", "fstat failed");
            return;
        };

        pfs.close(tmp_fd);
        tmp_open = false;

        pfs.atomicReplace(tmp_path_z.ptr, snap.path.ptr) catch {
            try res.send(500, "text/plain; charset=utf-8", "rename failed");
            return;
        };
        renamed = true;
        fsyncDir(snap.dir_path.ptr);

        try self.sendSaved(res, token, new_st, cors_origin);
    }

    const TempFile = struct { fd: pfs.Fd, path: [:0]const u8 };
    const TempError = error{ TempPathTooLong, TempCreateFailed, TempExhausted };

    fn tempErrorText(err: anyerror) []const u8 {
        return switch (err) {
            error.TempPathTooLong => "Temp path too long",
            error.TempCreateFailed => "Failed to create temp file",
            error.TempExhausted => "Failed to allocate temp file",
            else => "Failed to create temp file",
        };
    }

    /// Create `.{basename}.ag.{pid}.{seq}.tmp` next to the target (same
    /// directory, so the final rename is atomic), exclusively, with `mode`.
    fn createTemp(self: *FileGrants, snap: *const GrantSnapshot, mode: u32, buf: *[PATH_MAX]u8) TempError!TempFile {
        const pid = platform.process.currentPid();
        const sep: []const u8 = if (std.mem.eql(u8, snap.dir_path, "/")) "" else "/";
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            const seq = self.temp_seq.fetchAdd(1, .monotonic);
            const candidate = std.fmt.bufPrint(
                buf,
                "{s}{s}.{s}.ag.{d}.{d}.tmp\x00",
                .{ snap.dir_path, sep, snap.basename, pid, seq },
            ) catch std.fmt.bufPrint(
                buf,
                "{s}{s}.ag.{d}.{d}.tmp\x00",
                .{ snap.dir_path, sep, pid, seq },
            ) catch return error.TempPathTooLong;
            const path_z = candidate[0 .. candidate.len - 1 :0];
            if (pfs.createExclusive(path_z.ptr, mode)) |fd| {
                pfs.fchmod(fd, mode) catch {};
                return .{ .fd = fd, .path = path_z };
            } else |err| {
                if (err != error.PathAlreadyExists) return error.TempCreateFailed;
            }
        }
        return error.TempExhausted;
    }

    /// Record the saved file's identity and reply 200 with its new ETag.
    fn sendSaved(self: *FileGrants, res: anytype, token: []const u8, new_st: StatResult, cors_origin: ?[]const u8) !void {
        self.updateIdentity(token, new_st.id, new_st.mode);
        return sendSavedResponse(res, new_st, cors_origin);
    }
};

fn sendSavedResponse(res: anytype, new_st: StatResult, cors_origin: ?[]const u8) !void {
    {
        var new_raw_tag: [96]u8 = undefined;
        var new_quoted_tag: [98]u8 = undefined;
        const new_etag_raw = new_st.id.formatTag(&new_raw_tag);
        const new_etag_q = new_st.id.formatQuoted(&new_quoted_tag);
        var size_buf: [32]u8 = undefined;
        var mtime_buf: [32]u8 = undefined;
        const size_s = std.fmt.bufPrint(&size_buf, "{d}", .{new_st.id.size}) catch "0";
        const mtime_s = std.fmt.bufPrint(&mtime_buf, "{d}", .{new_st.id.mtimeMs()}) catch "0";
        var resp_buf: [256]u8 = undefined;
        const resp_body = std.fmt.bufPrint(
            &resp_buf,
            "{{\"ok\":true,\"etag\":\"{s}\",\"size\":{d},\"mtimeMs\":{d},\"mode\":{d}}}",
            .{ new_etag_raw, new_st.id.size, new_st.id.mtimeMs(), new_st.mode },
        ) catch "{\"ok\":true}";

        var hdrs: [8]std.http.Header = undefined;
        var n: usize = 0;
        hdrs[n] = .{ .name = "Content-Type", .value = "application/json" };
        n += 1;
        hdrs[n] = .{ .name = "ETag", .value = new_etag_q };
        n += 1;
        hdrs[n] = .{ .name = "X-Aerogel-Size", .value = size_s };
        n += 1;
        hdrs[n] = .{ .name = "X-Aerogel-Mtime-Ms", .value = mtime_s };
        n += 1;
        hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
        n += 1;
        if (cors_origin) |co| {
            hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
            n += 1;
            hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "ETag, X-Aerogel-Size, X-Aerogel-Mtime-Ms" };
            n += 1;
            hdrs[n] = .{ .name = "Vary", .value = "Origin" };
            n += 1;
        }
        try res.sendWithHeaderSlice(200, resp_body, hdrs[0..n]);
    }
}

fn sendConflictResponse(
    res: anytype,
    status: u16,
    err_code: []const u8,
    current_id: FileIdentity,
    cors_origin: ?[]const u8,
) !void {
    var raw_tag: [96]u8 = undefined;
    var quoted_tag: [98]u8 = undefined;
    const etag_raw = current_id.formatTag(&raw_tag);
    const etag_q = current_id.formatQuoted(&quoted_tag);
    var size_buf: [32]u8 = undefined;
    var mtime_buf: [32]u8 = undefined;
    const size_s = std.fmt.bufPrint(&size_buf, "{d}", .{current_id.size}) catch "0";
    const mtime_s = std.fmt.bufPrint(&mtime_buf, "{d}", .{current_id.mtimeMs()}) catch "0";
    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"ok\":false,\"error\":\"{s}\",\"etag\":\"{s}\",\"size\":{d},\"mtimeMs\":{d}}}",
        .{ err_code, etag_raw, current_id.size, current_id.mtimeMs() },
    ) catch "{\"ok\":false,\"error\":\"conflict\"}";

    var hdrs: [8]std.http.Header = undefined;
    var n: usize = 0;
    hdrs[n] = .{ .name = "Content-Type", .value = "application/json" };
    n += 1;
    hdrs[n] = .{ .name = "ETag", .value = etag_q };
    n += 1;
    hdrs[n] = .{ .name = "X-Aerogel-Size", .value = size_s };
    n += 1;
    hdrs[n] = .{ .name = "X-Aerogel-Mtime-Ms", .value = mtime_s };
    n += 1;
    hdrs[n] = .{ .name = "Cache-Control", .value = "no-store" };
    n += 1;
    if (cors_origin) |co| {
        hdrs[n] = .{ .name = "Access-Control-Allow-Origin", .value = co };
        n += 1;
        hdrs[n] = .{ .name = "Access-Control-Expose-Headers", .value = "ETag, X-Aerogel-Size, X-Aerogel-Mtime-Ms" };
        n += 1;
        hdrs[n] = .{ .name = "Vary", .value = "Origin" };
        n += 1;
    }
    try res.sendWithHeaderSlice(status, body, hdrs[0..n]);
}

/// A file-grant PUT in progress on the daemon's event loop.
///
/// Created by `servePut` (all checks that need only headers and a stat are
/// already done, and the temp file exists). Then:
/// 1. `.prepare` (append saves only, on the save worker): verify the base
///    prefix hash and copy it into the temp file.
/// 2. `.receive` (loop): `writeBody` with each chunk as it arrives.
/// 3. `.commit` (save worker): fsync, atomic replace, sync the directory.
/// 4. `.finished` (loop): `writeResponse`, then `destroy`.
/// A failure at any step sets `outcome` and jumps to `.finished`.
pub const UploadJob = struct {
    allocator: std.mem.Allocator,
    /// Null once the owning app unloaded (`daemon/http_conn.zig` forgetGrants):
    /// the save still completes, the registry is just not updated.
    grants: ?*FileGrants,
    token: Token,
    target_path: [:0]u8,
    dir_path: [:0]u8,
    tmp_path: [:0]u8,
    orig_fd: pfs.Fd,
    tmp_fd: pfs.Fd,
    tmp_open: bool = true,
    renamed: bool = false,
    orig_id: FileIdentity,
    append_base_len: ?u64,
    want_sha: [64]u8,
    cors_origin: ?[]u8,
    stage: Stage,
    outcome: Outcome = .pending,
    new_st: StatResult = undefined,

    pub const Stage = enum { prepare, receive, commit, finished };
    pub const Outcome = union(enum) {
        pending,
        ok,
        conflict: struct { status: u16, code: []const u8 },
        failed: struct { status: u16, msg: []const u8 },
    };

    fn create(
        fg: *FileGrants,
        token: []const u8,
        snap: *const GrantSnapshot,
        orig_fd: pfs.Fd,
        st: StatResult,
        append_base_len: ?u64,
        want_sha: [64]u8,
        cors_origin: ?[]const u8,
    ) !*UploadJob {
        const a = fg.allocator;
        var tmp_buf: [PATH_MAX]u8 = undefined;
        const tmp = try fg.createTemp(snap, st.mode, &tmp_buf);
        errdefer {
            pfs.close(tmp.fd);
            pfs.unlink(tmp.path.ptr);
        }
        const job = try a.create(UploadJob);
        errdefer a.destroy(job);
        const tmp_path = try a.dupeSentinel(u8, tmp.path, 0);
        errdefer a.free(tmp_path);
        const target_path = try a.dupeSentinel(u8, snap.path, 0);
        errdefer a.free(target_path);
        const dir_path = try a.dupeSentinel(u8, snap.dir_path, 0);
        errdefer a.free(dir_path);
        const cors = if (cors_origin) |co| try a.dupe(u8, co) else null;

        var tok: Token = undefined;
        @memcpy(&tok, token[0..TokenLen]);
        job.* = .{
            .allocator = a,
            .grants = fg,
            .token = tok,
            .target_path = target_path,
            .dir_path = dir_path,
            .tmp_path = tmp_path,
            .orig_fd = orig_fd,
            .tmp_fd = tmp.fd,
            .orig_id = st.id,
            .append_base_len = append_base_len,
            .want_sha = want_sha,
            .cors_origin = cors,
            .stage = if (append_base_len != null) .prepare else .receive,
        };
        return job;
    }

    /// Whether the job is waiting for the save worker (`.prepare`/`.commit`).
    pub fn needsWorker(self: *const UploadJob) bool {
        return self.stage == .prepare or self.stage == .commit;
    }

    /// Append one chunk of the request body (loop thread, `.receive`).
    pub fn writeBody(self: *UploadJob, bytes: []const u8) void {
        if (self.stage != .receive) return;
        pfs.writeAll(self.tmp_fd, bytes) catch self.fail(500, "Write failed");
    }

    /// The whole body has arrived: queue the commit for the save worker.
    pub fn finishBody(self: *UploadJob) void {
        if (self.stage == .receive) self.stage = .commit;
    }

    /// Abort with a response (e.g. the body was malformed).
    pub fn fail(self: *UploadJob, status: u16, msg: []const u8) void {
        self.outcome = .{ .failed = .{ .status = status, .msg = msg } };
        self.stage = .finished;
    }

    /// The blocking step for the current stage. Runs on the save worker.
    pub fn runBlocking(self: *UploadJob, scratch: []u8) void {
        switch (self.stage) {
            .prepare => {
                const base_len = self.append_base_len.?;
                const got_sha = hashPrefixSha256(self.orig_fd, base_len, scratch) catch {
                    return self.fail(500, "Failed to hash base file");
                };
                if (!std.ascii.eqlIgnoreCase(&got_sha, &self.want_sha)) {
                    self.outcome = .{ .conflict = .{ .status = 409, .code = "base_hash_mismatch" } };
                    self.stage = .finished;
                    return;
                }
                copyPrefixToFd(self.orig_fd, self.tmp_fd, base_len, scratch) catch {
                    return self.fail(500, "Failed to copy base file");
                };
                self.stage = .receive;
            },
            .commit => {
                pfs.syncFile(self.tmp_fd) catch return self.fail(500, "fsync failed");
                self.new_st = statFd(self.tmp_fd) catch return self.fail(500, "fstat failed");
                pfs.close(self.tmp_fd);
                self.tmp_open = false;
                pfs.atomicReplace(self.tmp_path.ptr, self.target_path.ptr) catch return self.fail(500, "rename failed");
                self.renamed = true;
                fsyncDir(self.dir_path.ptr);
                self.outcome = .ok;
                self.stage = .finished;
            },
            .receive, .finished => {},
        }
    }

    /// Write the final response (loop thread, `.finished`).
    pub fn writeResponse(self: *UploadJob, out: *std.Io.Writer, keep_alive: bool) !void {
        var res: RawResponse = .{ .out = out, .keep_alive = keep_alive };
        switch (self.outcome) {
            .ok => {
                if (self.grants) |g| g.updateIdentity(&self.token, self.new_st.id, self.new_st.mode);
                try sendSavedResponse(&res, self.new_st, self.cors_origin);
            },
            .conflict => |c| try sendConflictResponse(&res, c.status, c.code, self.orig_id, self.cors_origin),
            .failed => |f| try res.send(f.status, "text/plain; charset=utf-8", f.msg),
            .pending => try res.send(500, "text/plain; charset=utf-8", "Save interrupted"),
        }
    }

    /// Close files, remove the temp file unless it replaced the target, free.
    pub fn destroy(self: *UploadJob) void {
        const a = self.allocator;
        if (self.tmp_open) pfs.close(self.tmp_fd);
        if (!self.renamed) pfs.unlink(self.tmp_path.ptr);
        pfs.close(self.orig_fd);
        a.free(self.tmp_path);
        a.free(self.target_path);
        a.free(self.dir_path);
        if (self.cors_origin) |co| a.free(co);
        a.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "files: parseRangeHeader covers standard, suffix, multi, and unsatisfiable" {
    try std.testing.expectEqual(RangeResult.full, parseRangeHeader("", 100));
    try std.testing.expectEqual(RangeResult.full, parseRangeHeader("items=0-5", 100));

    const r1 = parseRangeHeader("bytes=0-9", 100);
    try std.testing.expectEqual(@as(u64, 0), r1.partial.start);
    try std.testing.expectEqual(@as(u64, 9), r1.partial.end);

    const r2 = parseRangeHeader("bytes=50-", 100);
    try std.testing.expectEqual(@as(u64, 50), r2.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r2.partial.end);

    const r3 = parseRangeHeader("bytes=-16", 100);
    try std.testing.expectEqual(@as(u64, 84), r3.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r3.partial.end);

    const r4 = parseRangeHeader("bytes=-500", 100);
    try std.testing.expectEqual(@as(u64, 0), r4.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r4.partial.end);

    // Clamps end past EOF
    const r5 = parseRangeHeader("bytes=90-999", 100);
    try std.testing.expectEqual(@as(u64, 90), r5.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r5.partial.end);

    // Multi-range picks first satisfiable range
    const r6 = parseRangeHeader("bytes=200-210, 5-8, 20-25", 100);
    try std.testing.expectEqual(@as(u64, 5), r6.partial.start);
    try std.testing.expectEqual(@as(u64, 8), r6.partial.end);

    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=100-110", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=50-40", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=-0", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=0-0", 0));
}

test "files: etagMatches and ifRangeMatches" {
    const tag = "1-2-a-100-500";
    try std.testing.expect(etagMatches("\"1-2-a-100-500\"", tag, true));
    try std.testing.expect(!etagMatches("W/\"1-2-a-100-500\"", tag, true));
    try std.testing.expect(etagMatches("W/\"1-2-a-100-500\"", tag, false));
    try std.testing.expect(etagMatches("\"other\", \"1-2-a-100-500\"", tag, true));
    try std.testing.expect(etagMatches("*", tag, true));
    try std.testing.expect(!etagMatches("\"other\"", tag, false));

    try std.testing.expect(ifRangeMatches("\"1-2-a-100-500\"", tag));
    try std.testing.expect(!ifRangeMatches("W/\"1-2-a-100-500\"", tag));
    try std.testing.expect(!ifRangeMatches("\"different\"", tag));
}

test "files: grant registry issues CSPRNG hex tokens, rejects symlinks, and revokes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.pdf", .data = "%PDF-1.4\nhello world\n" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.pdf" });
    defer alloc.free(file_abs);

    const reg = try FileGrants.init(alloc, io);
    defer reg.deinit();

    const t1 = try reg.grant(file_abs, .{ .read = true, .write = true });
    const t2 = try reg.grant(file_abs, .{ .read = true, .write = false });
    try std.testing.expect(isValidToken(&t1));
    try std.testing.expect(isValidToken(&t2));
    try std.testing.expect(!std.mem.eql(u8, &t1, &t2));
    try std.testing.expect(!isValidToken("../etc/passwd"));

    var snap = reg.snapshot(&t1).?;
    defer snap.deinit(alloc);
    try std.testing.expect(snap.can_read and snap.can_write);
    try std.testing.expectEqualStrings("application/pdf", snap.content_type);

    try std.testing.expect(reg.revoke(&t1));
    try std.testing.expect(reg.snapshot(&t1) == null);
    try std.testing.expect(!reg.revoke(&t1));
    var snap2 = reg.snapshot(&t2).?;
    defer snap2.deinit(alloc);

    // Replace file with a symlink -> openNoFollowRead must refuse it.
    const link_target = try std.fs.path.joinZ(alloc, &.{ dir_abs, "other.pdf" });
    defer alloc.free(link_target);
    try tmp.dir.writeFile(io, .{ .sub_path = "other.pdf", .data = "secret" });
    const file_z = try alloc.dupeSentinel(u8, file_abs, 0);
    defer alloc.free(file_z);
    pfs.unlink(file_z.ptr);
    try pfs.symlink(link_target.ptr, file_z.ptr);
    try std.testing.expectError(error.SymlinkRefused, openNoFollowRead(file_z.ptr));
}

test "files: scoped grants revoke per scope and revokeAll clears everything" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.pdf", .data = "scoped" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.pdf" });
    defer alloc.free(file_abs);

    const reg = try FileGrants.init(alloc, io);
    defer reg.deinit();

    const app_tok = try reg.grant(file_abs, .{ .read = true });
    const win1 = try reg.grantWithInfoScoped(file_abs, .{ .read = true }, 7);
    defer alloc.free(win1.path);
    const win2 = try reg.grantWithInfoScoped(file_abs, .{ .read = true }, 8);
    defer alloc.free(win2.path);
    try std.testing.expectEqual(@as(usize, 3), reg.count());

    try std.testing.expectEqual(@as(usize, 1), reg.revokeScope(7));
    try std.testing.expect(reg.snapshot(&win1.token) == null);
    {
        var s = reg.snapshot(&win2.token) orelse return error.TestUnexpectedResult;
        defer s.deinit(alloc);
    }
    {
        var s = reg.snapshot(&app_tok) orelse return error.TestUnexpectedResult;
        defer s.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), reg.count());

    // Scope 0 is the app-wide/default scope; revoking it is explicit.
    try std.testing.expectEqual(@as(usize, 0), reg.revokeScope(99));
    reg.revokeAll();
    try std.testing.expectEqual(@as(usize, 0), reg.count());
}

test "files: probeLaunchPath resolves and validates client-readable files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);

    // Relative path (resolved against the process cwd via realpath).
    const rel = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(rel);
    const probe = try probeLaunchPath(alloc, rel);
    defer alloc.free(probe.path);
    try std.testing.expect(std.fs.path.isAbsolute(probe.path));
    try std.testing.expect(std.mem.endsWith(u8, probe.path, "doc.pdf"));
    try std.testing.expect(probe.can_write);

    try std.testing.expectError(error.NotRegularFile, probeLaunchPath(alloc, dir_abs));
    const missing = try std.fs.path.join(alloc, &.{ dir_abs, "missing.pdf" });
    defer alloc.free(missing);
    try std.testing.expectError(error.FileNotFound, probeLaunchPath(alloc, missing));

    // A symlink is resolved to its canonical target by realpath.
    const link_abs = try std.fs.path.join(alloc, &.{ dir_abs, "link.pdf" });
    defer alloc.free(link_abs);
    const target_z = try alloc.dupeSentinel(u8, rel, 0);
    defer alloc.free(target_z);
    const link_z = try alloc.dupeSentinel(u8, link_abs, 0);
    defer alloc.free(link_z);
    try pfs.symlink(target_z.ptr, link_z.ptr);
    const link_probe = try probeLaunchPath(alloc, link_abs);
    defer alloc.free(link_probe.path);
    try std.testing.expectEqualStrings(probe.path, link_probe.path);
}

test "files: prefix sha256 verification and copyPrefixToFd" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "0123456789abcdefTAIL";
    try tmp.dir.writeFile(io, .{ .sub_path = "src.bin", .data = content });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const src_path = try std.fs.path.joinZ(alloc, &.{ dir_abs, "src.bin" });
    defer alloc.free(src_path);
    const dst_path = try std.fs.path.joinZ(alloc, &.{ dir_abs, "dst.bin" });
    defer alloc.free(dst_path);

    const sfd = try openNoFollowRead(src_path.ptr);
    defer pfs.close(sfd);
    const scratch = try alloc.alloc(u8, 4096);
    defer alloc.free(scratch);

    const got_hex = try hashPrefixSha256(sfd, 16, scratch);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content[0..16], &expected, .{});
    const exp_hex = std.fmt.bytesToHex(expected, .lower);
    try std.testing.expectEqualStrings(&exp_hex, &got_hex);

    const dfd = try pfs.createExclusive(dst_path.ptr, 0o644);
    try copyPrefixToFd(sfd, dfd, 16, scratch);
    try writeAllFd(dfd, "NEW");
    pfs.close(dfd);

    const out = try tmp.dir.readFileAlloc(io, "dst.bin", alloc, .limited(1024));
    defer alloc.free(out);
    try std.testing.expectEqualStrings("0123456789abcdefNEW", out);
}
