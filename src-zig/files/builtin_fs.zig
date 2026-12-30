//! Optional built-in filesystem capability: seven bridge functions (`fs_roots`,
//! `fs_stat`, `fs_list`, `fs_open`, `fs_revoke`, `fs_save_as`, `fs_mkdir`) that
//! let a page browse, read and save files without shipping a native library.
//!
//! Off unless the app's config sets `builtinFs.roots`, and each function still
//! has to be named in `permissions.functions`. Every path a page sends must be
//! absolute and resolve (after all symlinks are followed) to a location inside
//! one configured root. A read-only root never grants write access.
//!
//! Checks, in order, for every path:
//!   1. syntax: absolute, no NUL, no `..` component (rejected, not resolved);
//!   2. `realpath` (`platform.fs.canonicalize`) follows every symlink, including
//!      ones in middle components, and the result must be inside a root;
//!   3. open with no-follow, then ask the kernel which path the descriptor refers
//!      to (`platform.fs.fdPath`) and require that path to be inside the same
//!      root. A platform without `verifies_open_paths` refuses to run at all.
//!   4. for grants, the grant's (dev, ino) must equal the verified descriptor's.
//! Writes go to a temp file in the target directory (created exclusively, no
//! follow), are fsynced, then committed with rename (overwrite) or link+unlink
//! (no-clobber, so an existing file is never replaced unless asked).
//!
//! Limits, stated plainly: hard links can make a file inside a root also
//! reachable from outside it, and the check above sees the path the kernel
//! reports, not every name. Landlock (daemon worker sandbox, when enabled) is
//! the second layer; these host-side checks are the one that works everywhere.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const pfs = platform.fs;
const files_mod = @import("grants.zig");
const FileGrants = files_mod.FileGrants;
const preview_mod = @import("preview.zig");
const index_cache_mod = @import("index_cache.zig");
const client = @import("../daemon/client.zig");

pub const max_payload_header: usize = 64 * 1024;

pub const Access = enum { read, read_write };

/// One configured root, as written in `aerogel.cfg.json`:
/// `"builtinFs": { "roots": [{ "path": "docs", "access": "read_write" }] }`.
/// A relative path is resolved against the app's working directory.
pub const Root = struct {
    path: []const u8,
    access: Access = .read,
};

/// Parsed `builtinFs` block. Lives in `Config` and in the on-disk `Disk`.
pub const Config = struct {
    roots: ?[]const Root = null,
};

/// Names of the built-in functions, in the order they are appended after the
/// native library's functions. All are synchronous and take/return JSON, except
/// `fs_save_as`, whose payload is `u32 LE header length | JSON header | bytes`.
pub const function_names = [_][]const u8{
    "fs_roots",
    "fs_stat",
    "fs_list",
    "fs_open",
    "fs_revoke",
    "fs_save_as",
    "fs_mkdir",
    "fs_search",
    "fs_preview",
};

/// Expands a leading `~` (or `~/`) in a configured root to `home`. Any other
/// path, including `~user`, is returned as written. `home` is null when the
/// caller has no HOME, which makes a `~` root an error rather than a guess.
pub fn expandHome(allocator: std.mem.Allocator, path: []const u8, home: ?[]const u8) ![]u8 {
    if (path.len == 0 or path[0] != '~') return allocator.dupe(u8, path);
    if (path.len > 1 and path[1] != '/') return allocator.dupe(u8, path);
    const h = home orelse return error.HomeUnset;
    const rest: []const u8 = if (path.len > 2) path[2..] else "";
    return std.fs.path.resolve(allocator, &.{ h, rest });
}

/// All but `fs_save_as`, which takes the file's contents.
pub fn takesJson(name: []const u8) bool {
    return isBuiltinName(name) and !std.mem.eql(u8, name, "fs_save_as");
}

pub fn isBuiltinName(name: []const u8) bool {
    for (function_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

const Resolved = struct {
    /// Canonical directory, no trailing slash (except "/" itself).
    dir: []u8,
    /// Configured path as written, for `fs_roots`.
    label: []u8,
    access: Access,
};

pub const BuiltinFs = struct {
    allocator: std.mem.Allocator,
    roots: []Resolved,
    /// Grant registry of the owning app. Borrowed, not owned.
    files: *FileGrants,
    /// Canonical HOME when it lies inside a root, else empty. Reported by `fs_roots`.
    home: []u8 = &.{},
    /// Two-tier file index cache (in-memory + optional SQLite persistence).
    cache: index_cache_mod.IndexCache,
    /// The daemon to ask when searching, before `cache`. Set by an app that has its window in one.
    daemon_socket: ?[]u8 = null,

    /// Returns null when the config does not opt in. Fails (and the caller
    /// should log and continue without the capability) if a root is missing,
    /// not a directory, or if the platform cannot verify open paths.
    pub fn init(
        allocator: std.mem.Allocator,
        base_dir: []const u8,
        cfg: Config,
        files: *FileGrants,
        home: ?[]const u8,
    ) !?*BuiltinFs {
        const list = cfg.roots orelse return null;
        if (!pfs.verifies_open_paths) return error.PlatformCannotVerifyPaths;

        const self = try allocator.create(BuiltinFs);
        errdefer allocator.destroy(self);
        var resolved = std.array_list.Managed(Resolved).init(allocator);
        errdefer {
            for (resolved.items) |r| {
                allocator.free(r.dir);
                allocator.free(r.label);
            }
            resolved.deinit();
        }

        for (list) |r| {
            const expanded = try expandHome(allocator, r.path, home);
            defer allocator.free(expanded);
            const abs = try std.fs.path.resolve(allocator, &.{ base_dir, expanded });
            defer allocator.free(abs);
            const abs_z = try allocator.dupeSentinel(u8, abs, 0);
            defer allocator.free(abs_z);

            var buf: pfs.PathBuf = undefined;
            const canon = pfs.canonicalize(abs_z.ptr, &buf) catch return error.RootNotFound;
            const st = pfs.stat(abs_z.ptr) catch return error.RootNotFound;
            if (st.kind != .directory) return error.RootNotDirectory;

            const dir = try allocator.dupe(u8, canon);
            errdefer allocator.free(dir);
            const label = try allocator.dupe(u8, r.path);
            errdefer allocator.free(label);
            try resolved.append(.{ .dir = dir, .label = label, .access = r.access });
        }

        const cache_path: ?[]u8 = if (home) |h|
            std.fs.path.join(allocator, &.{ h, ".cache", "aerogel", "file-index.sqlite" }) catch null
        else
            null;
        defer if (cache_path) |p| allocator.free(p);

        self.* = .{
            .allocator = allocator,
            .roots = try resolved.toOwnedSlice(),
            .files = files,
            .cache = try index_cache_mod.IndexCache.init(allocator, files.io, cache_path),
        };
        if (home) |h| {
            const z = try allocator.dupeSentinel(u8, h, 0);
            defer allocator.free(z);
            var buf: pfs.PathBuf = undefined;
            if (pfs.canonicalize(z.ptr, &buf)) |canon| {
                // Out of memory here only costs the page its starting folder.
                if (self.rootFor(canon) != null) self.home = allocator.dupe(u8, canon) catch &.{};
            } else |_| {}
        }
        return self;
    }

    pub fn deinit(self: *BuiltinFs) void {
        self.cache.deinit();
        if (self.daemon_socket) |path| self.allocator.free(path);
        for (self.roots) |r| {
            self.allocator.free(r.dir);
            self.allocator.free(r.label);
        }
        self.allocator.free(self.roots);
        self.allocator.free(self.home);
        self.allocator.destroy(self);
    }

    /// Directories the daemon's worker sandbox must be able to reach (read) or
    /// modify (write), as absolute paths. Caller frees the two slices (not the
    /// strings, which belong to `self`).
    pub fn sandboxPaths(self: *const BuiltinFs, allocator: std.mem.Allocator) !struct { read: [][]const u8, write: [][]const u8 } {
        var read = std.array_list.Managed([]const u8).init(allocator);
        errdefer read.deinit();
        var write = std.array_list.Managed([]const u8).init(allocator);
        errdefer write.deinit();
        for (self.roots) |r| {
            try read.append(r.dir);
            if (r.access == .read_write) try write.append(r.dir);
        }
        return .{ .read = try read.toOwnedSlice(), .write = try write.toOwnedSlice() };
    }

    /// Run one built-in function. `payload` is the bridge request body. Returns
    /// the JSON reply, owned by `out_alloc`. Errors are named after the failure
    /// (e.g. `OutsideRoots`, `PathAlreadyExists`) and are sent to the page as the
    /// error message.
    pub fn call(self: *BuiltinFs, name: []const u8, payload: []const u8, out_alloc: std.mem.Allocator) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        if (std.mem.eql(u8, name, "fs_roots")) return self.fsRoots(out_alloc);
        if (std.mem.eql(u8, name, "fs_stat")) return self.fsStat(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_list")) return self.fsList(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_open")) return self.fsOpen(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_revoke")) return self.fsRevoke(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_save_as")) return self.fsSaveAs(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_mkdir")) return self.fsMkdir(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_search")) return self.fsSearch(a, out_alloc, payload);
        if (std.mem.eql(u8, name, "fs_preview")) return self.fsPreview(a, out_alloc, payload);
        return error.UnknownFunction;
    }

    // -----------------------------------------------------------------------
    // Path handling
    // -----------------------------------------------------------------------

    fn rootFor(self: *const BuiltinFs, canon: []const u8) ?*const Resolved {
        var best: ?*const Resolved = null;
        for (self.roots) |*r| {
            if (!isWithin(r.dir, canon)) continue;
            // Nested roots: the most specific one decides the access.
            if (best == null or r.dir.len > best.?.dir.len) best = r;
        }
        return best;
    }

    /// Syntax checks on the raw request path, before any OS call.
    fn checkSyntax(p: []const u8) !void {
        if (p.len == 0 or p.len >= pfs.max_path_bytes) return error.InvalidPath;
        if (!std.fs.path.isAbsolute(p)) return error.PathNotAbsolute;
        if (std.mem.indexOfScalar(u8, p, 0) != null) return error.InvalidPath;
        var it = std.mem.splitScalar(u8, p, '/');
        while (it.next()) |comp| {
            if (std.mem.eql(u8, comp, "..")) return error.PathEscapesRoot;
        }
    }

    /// Canonicalize an existing path (following every symlink) and locate its root.
    fn resolveExisting(self: *const BuiltinFs, req: []const u8) !struct { canon: [:0]u8, root: *const Resolved } {
        try checkSyntax(req);
        var in_buf: pfs.PathBuf = undefined;
        @memcpy(in_buf[0..req.len], req);
        in_buf[req.len] = 0;
        var out: pfs.PathBuf = undefined;
        const canon = pfs.canonicalize(@ptrCast(&in_buf), &out) catch return error.NotFound;
        const root = self.rootFor(canon) orelse return error.OutsideRoots;
        return .{ .canon = try self.allocator.dupeSentinel(u8, canon, 0), .root = root };
    }

    // -----------------------------------------------------------------------
    // Verified open: no-follow open, then confirm the kernel's path is inside the root
    // -----------------------------------------------------------------------

    const Verified = struct {
        fd: pfs.Fd,
        st: pfs.Stat,
    };

    fn openVerified(root: *const Resolved, canon_z: [:0]const u8, want_dir: bool) !Verified {
        const fd = if (want_dir)
            pfs.openDirNoFollow(canon_z.ptr) catch |e| return mapOpenError(e)
        else
            pfs.openReadNoFollow(canon_z.ptr) catch |e| return mapOpenError(e);
        errdefer pfs.close(fd);

        const st = pfs.fstat(fd) catch return error.StatFailed;
        var real_buf: pfs.PathBuf = undefined;
        const real = pfs.fdPath(fd, &real_buf) catch return error.PathUnverified;
        if (!isWithin(root.dir, real)) return error.OutsideRoots;
        return .{ .fd = fd, .st = st };
    }

    fn mapOpenError(e: anyerror) anyerror {
        return switch (e) {
            error.FileNotFound => error.NotFound,
            error.SymlinkRefused => error.SymlinkRefused,
            error.AccessDenied => error.AccessDenied,
            error.NotDir => error.NotDirectory,
            error.PathAlreadyExists => error.PathAlreadyExists,
            else => error.OpenFailed,
        };
    }

    // -----------------------------------------------------------------------
    // Functions
    // -----------------------------------------------------------------------

    fn fsRoots(self: *BuiltinFs, out_alloc: std.mem.Allocator) ![]u8 {
        const Entry = struct { path: []const u8, access: []const u8 };
        const Out = struct { roots: []const Entry, home: []const u8 };
        var entries = try self.allocator.alloc(Entry, self.roots.len);
        defer self.allocator.free(entries);
        for (self.roots, 0..) |r, i| {
            entries[i] = .{ .path = r.dir, .access = @tagName(r.access) };
        }
        return std.json.Stringify.valueAlloc(out_alloc, Out{ .roots = entries, .home = self.home }, .{});
    }

    fn fsStat(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const Out = struct {
            exists: bool,
            kind: []const u8 = "",
            size: u64 = 0,
            mtimeMs: i64 = 0,
            mode: u32 = 0,
            access: []const u8 = "",
        };
        const found = self.resolveExisting(req.path) catch |e| switch (e) {
            error.NotFound => return std.json.Stringify.valueAlloc(out_alloc, Out{ .exists = false }, .{}),
            else => return e,
        };
        defer self.allocator.free(found.canon);
        const v = try openVerified(found.root, found.canon, false);
        defer pfs.close(v.fd);
        return std.json.Stringify.valueAlloc(out_alloc, Out{
            .exists = true,
            .kind = @tagName(v.st.kind),
            .size = v.st.id.size,
            .mtimeMs = mtimeMs(v.st.id),
            .mode = v.st.mode,
            .access = @tagName(found.root.access),
        }, .{});
    }

    fn fsList(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const found = try self.resolveExisting(req.path);
        defer self.allocator.free(found.canon);
        const v = try openVerified(found.root, found.canon, true);
        if (v.st.kind != .directory) {
            pfs.close(v.fd);
            return error.NotDirectory;
        }
        // readDirNames consumes the descriptor.
        const names = try pfs.readDirNames(self.allocator, v.fd);
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }
        std.mem.sort([]u8, names, {}, lessThanName);

        const Entry = struct { name: []const u8, kind: []const u8 = "other", size: u64 = 0, mtimeMs: i64 = 0 };
        const Out = struct { entries: []const Entry };
        const entries = try a.alloc(Entry, names.len);
        for (names, 0..) |n, i| {
            entries[i] = .{ .name = n };
            const st = self.entryStat(try std.fs.path.joinZ(a, &.{ found.canon, n })) orelse continue;
            entries[i] = .{ .name = n, .kind = @tagName(st.kind), .size = st.id.size, .mtimeMs = mtimeMs(st.id) };
        }
        return std.json.Stringify.valueAlloc(out_alloc, Out{ .entries = entries }, .{});
    }

    /// Metadata for one listed entry, without opening it. A symlink is followed
    /// only if its target is inside a root, so nothing outside is described.
    fn entryStat(self: *const BuiltinFs, path: [:0]const u8) ?pfs.Stat {
        const st = pfs.lstat(path.ptr) catch return null;
        if (st.kind != .other) return st;
        var out: pfs.PathBuf = undefined;
        const canon = pfs.canonicalize(path.ptr, &out) catch return st;
        if (self.rootFor(canon) == null) return st;
        return pfs.lstat(canon.ptr) catch st;
    }

    const Child = struct { parent: [:0]u8, root: *const Resolved, path: [:0]u8 };

    /// Where a new entry `req` would go: its parent must be an existing directory
    /// inside a writable root. `parent` is freed by the caller.
    fn resolveNew(self: *const BuiltinFs, a: std.mem.Allocator, req: []const u8) !Child {
        try checkSyntax(req);
        const base = std.fs.path.basename(req);
        if (base.len == 0 or std.mem.eql(u8, base, ".")) return error.InvalidPath;
        const parent_req = std.fs.path.dirname(req) orelse return error.InvalidPath;

        const parent = try self.resolveExisting(parent_req);
        errdefer self.allocator.free(parent.canon);
        if (parent.root.access != .read_write) return error.ReadOnlyRoot;
        const pv = try openVerified(parent.root, parent.canon, true);
        pfs.close(pv.fd);
        if (pv.st.kind != .directory) return error.NotDirectory;
        return .{ .parent = parent.canon, .root = parent.root, .path = try std.fs.path.joinZ(a, &.{ parent.canon, base }) };
    }

    /// Search filenames within configured roots (or one validated `root` beneath them).
    /// The daemon answers from an index it keeps up to date. Without one, `cache` does.
    fn fsSearch(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct {
            query: []const u8 = "",
            limit: u32 = 50,
            root: ?[]const u8 = null,
            maxDepth: u32 = preview_mod.max_walk_depth,
            refresh: bool = false,
        };
        const req = try parse(Req, a, payload);

        var roots: std.ArrayList([]const u8) = .empty;
        if (req.root) |r| {
            const found = try self.resolveExisting(r);
            defer self.allocator.free(found.canon);
            const v = try openVerified(found.root, found.canon, true);
            pfs.close(v.fd);
            if (v.st.kind != .directory) return error.NotDirectory;
            try roots.append(a, try a.dupe(u8, found.canon));
        } else {
            for (self.roots) |r| try roots.append(a, r.dir);
        }

        const depth = @min(req.maxDepth, 12);
        const hits = self.searchInDaemon(a, roots.items, depth, req.query, req.limit) catch
            try self.cache.search(a, roots.items, depth, req.query, req.limit, req.refresh);

        const Match = struct {
            path: []const u8,
            name: []const u8,
            size: u64,
            mtimeMs: i64,
            kind: []const u8,
            mime: []const u8,
            language: []const u8,
        };
        const Out = struct { matches: []const Match };
        const matches = try a.alloc(Match, hits.len);
        for (hits, 0..) |h, i| {
            const info: preview_mod.FileInfo = if (h.kind == .directory)
                .{ .kind = .directory, .mime = "inode/directory", .language = "" }
            else
                preview_mod.classify(h.path);
            matches[i] = .{
                .path = h.path,
                .name = h.name,
                .size = h.size,
                .mtimeMs = h.mtime_ms,
                .kind = @tagName(info.kind),
                .mime = info.mime,
                .language = info.language,
            };
        }
        return std.json.Stringify.valueAlloc(out_alloc, Out{ .matches = matches }, .{});
    }

    fn searchInDaemon(self: *BuiltinFs, a: std.mem.Allocator, roots: []const []const u8, depth: u32, query: []const u8, limit: u32) ![]preview_mod.IndexEntry {
        const found = try client.searchFiles(a, self.daemon_socket orelse return error.NoDaemon, roots, depth, query, limit);
        const hits = try a.alloc(preview_mod.IndexEntry, found.len);
        for (found, hits) |f, *hit| {
            const path = try a.dupe(u8, f.path);
            hit.* = .{ .path = path, .name = path[path.len - std.fs.path.basename(path).len ..], .size = f.size, .mtime_ms = f.mtimeMs, .kind = f.kind };
        }
        return hits;
    }

    fn openAndGrant(self: *BuiltinFs, path: []const u8, allow_write: bool) !struct {
        canon: [:0]u8,
        info: files_mod.GrantInfo,
        writable: bool,
    } {
        const found = try self.resolveExisting(path);
        errdefer self.allocator.free(found.canon);
        const v = try openVerified(found.root, found.canon, false);
        defer pfs.close(v.fd);
        if (v.st.kind != .file) return error.NotRegularFile;

        const writable = allow_write and found.root.access == .read_write;
        const info = try self.files.grantWithInfo(found.canon, .{ .read = true, .write = writable });
        errdefer self.files.allocator.free(info.path);
        // The grant re-opened the path itself. It must be the object we verified.
        if (info.identity.dev != v.st.id.dev or info.identity.ino != v.st.id.ino) {
            _ = self.files.revoke(&info.token);
            return error.IdentityChanged;
        }
        return .{ .canon = found.canon, .info = info, .writable = writable };
    }

    /// Preview a file inside a configured root, returning text/metadata plus a
    /// read-only `/_aerogel/file/<token>` grant for media, PDFs, or raw bytes.
    fn fsPreview(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const opened = try self.openAndGrant(req.path, false);
        defer self.allocator.free(opened.canon);
        defer self.files.allocator.free(opened.info.path);

        const p = try preview_mod.previewFile(a, self.files.io, opened.canon);

        const Out = struct {
            path: []const u8,
            kind: []const u8,
            mime: []const u8,
            language: []const u8,
            text: []const u8,
            token: []const u8,
            size: u64,
        };
        return std.json.Stringify.valueAlloc(out_alloc, Out{
            .path = opened.canon,
            .kind = @tagName(p.kind),
            .mime = p.mime,
            .language = p.language,
            .text = p.text,
            .token = &opened.info.token,
            .size = p.size,
        }, .{});
    }

    /// Create one directory. Its parent must exist inside a writable root.
    fn fsMkdir(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const new = try self.resolveNew(a, req.path);
        defer self.allocator.free(new.parent);
        pfs.makeDir(new.path.ptr, 0o755) catch |e| return mapOpenError(e);
        const Out = struct { path: []const u8 };
        return std.json.Stringify.valueAlloc(out_alloc, Out{ .path = new.path }, .{});
    }

    fn fsOpen(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const opened = try self.openAndGrant(req.path, true);
        defer self.allocator.free(opened.canon);
        defer self.files.allocator.free(opened.info.path);

        var etag_buf: [98]u8 = undefined;
        const Out = struct {
            token: []const u8,
            path: []const u8,
            etag: []const u8,
            size: u64,
            mtimeMs: i64,
            mode: u32,
            read: bool,
            write: bool,
        };
        return std.json.Stringify.valueAlloc(out_alloc, Out{
            .token = &opened.info.token,
            .path = opened.canon,
            .etag = opened.info.identity.formatQuoted(&etag_buf),
            .size = opened.info.identity.size,
            .mtimeMs = opened.info.identity.mtimeMs(),
            .mode = opened.info.mode,
            .read = true,
            .write = opened.writable,
        }, .{});
    }

    fn fsRevoke(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { token: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const ok = files_mod.isValidToken(req.token) and self.files.revoke(req.token);
        const Out = struct { ok: bool };
        return std.json.Stringify.valueAlloc(out_alloc, Out{ .ok = ok }, .{});
    }

    /// Create a new file (or replace one, if `overwrite`), atomically.
    fn fsSaveAs(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        if (payload.len < 4) return error.InvalidPayload;
        const header_len = std.mem.readInt(u32, payload[0..4], .little);
        if (header_len > max_payload_header or 4 + header_len > payload.len) return error.InvalidPayload;
        const header = payload[4 .. 4 + header_len];
        const body = payload[4 + header_len ..];

        const Req = struct { path: []const u8 = "", overwrite: bool = false };
        const req = try parse(Req, a, header);
        const new = try self.resolveNew(a, req.path);
        defer self.allocator.free(new.parent);
        const target = new.path;
        // Existing target: refuse symlinks, and non-files.
        var existing_mode: ?u32 = null;
        if (openVerified(new.root, target, false)) |tv| {
            defer pfs.close(tv.fd);
            if (tv.st.kind != .file) return error.NotRegularFile;
            existing_mode = tv.st.mode;
            if (!req.overwrite) return error.PathAlreadyExists;
        } else |e| switch (e) {
            error.NotFound => {},
            else => return e,
        }

        const tmp = try tempName(a, new.parent, std.fs.path.basename(target));
        const tmp_fd = pfs.createExclusive(tmp.ptr, existing_mode orelse 0o644) catch |e| return mapOpenError(e);
        var committed = false;
        defer {
            if (!committed) pfs.unlink(tmp.ptr);
        }
        {
            defer pfs.close(tmp_fd);
            if (existing_mode) |m| pfs.fchmod(tmp_fd, m & 0o7777) catch {};
            pfs.writeAll(tmp_fd, body) catch return error.WriteFailed;
            pfs.syncFile(tmp_fd) catch return error.SyncFailed;
        }

        if (req.overwrite) {
            pfs.atomicReplace(tmp.ptr, target.ptr) catch return error.CommitFailed;
        } else {
            pfs.linkNoReplace(tmp.ptr, target.ptr) catch |e| switch (e) {
                error.PathAlreadyExists => return error.PathAlreadyExists,
                else => return error.CommitFailed,
            };
        }
        committed = true;
        if (!req.overwrite) pfs.unlink(tmp.ptr);
        pfs.syncDir(new.parent.ptr);

        // Report the file as it now is.
        const after = try openVerified(new.root, target, false);
        defer pfs.close(after.fd);
        const Out = struct { path: []const u8, size: u64, mtimeMs: i64, mode: u32 };
        return std.json.Stringify.valueAlloc(out_alloc, Out{
            .path = target,
            .size = after.st.id.size,
            .mtimeMs = mtimeMs(after.st.id),
            .mode = after.st.mode,
        }, .{});
    }
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// `dir` is canonical with no trailing slash (or "/"). True when `p` is `dir`
/// itself or a path beneath it, compared by whole components.
pub fn isWithin(dir: []const u8, p: []const u8) bool {
    if (!std.mem.startsWith(u8, p, dir)) return false;
    if (p.len == dir.len) return true;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return p[dir.len] == '/';
}

fn mtimeMs(id: pfs.Identity) i64 {
    return id.mtime_sec * 1000 + @divTrunc(@as(i64, id.mtime_nsec), 1_000_000);
}

fn lessThanName(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn tempName(a: std.mem.Allocator, dir: []const u8, base: []const u8) ![:0]u8 {
    var raw: [8]u8 = undefined;
    platform.random.fill(&raw) catch return error.RandomFailed;
    const hex = std.fmt.bytesToHex(raw, .lower);
    const name = try std.fmt.allocPrint(a, ".{s}.{s}.aerogel-tmp", .{ base, &hex });
    return std.fs.path.joinZ(a, &.{ dir, name });
}

fn parse(comptime T: type, a: std.mem.Allocator, bytes: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true }) catch error.InvalidJson;
}
