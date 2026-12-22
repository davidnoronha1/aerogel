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

        self.* = .{
            .allocator = allocator,
            .roots = try resolved.toOwnedSlice(),
            .files = files,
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
            entries[i] = .{ .path = r.dir, .access = accessName(r.access) };
        }
        return stringify(out_alloc, Out{ .roots = entries, .home = self.home });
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
            error.NotFound => return stringify(out_alloc, Out{ .exists = false }),
            else => return e,
        };
        defer self.allocator.free(found.canon);
        const v = try openVerified(found.root, found.canon, false);
        defer pfs.close(v.fd);
        return stringify(out_alloc, Out{
            .exists = true,
            .kind = kindName(v.st.kind),
            .size = v.st.id.size,
            .mtimeMs = mtimeMs(v.st.id),
            .mode = v.st.mode,
            .access = accessName(found.root.access),
        });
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
            const st = self.entryStat(try joinZ(a, found.canon, n)) orelse continue;
            entries[i] = .{ .name = n, .kind = kindName(st.kind), .size = st.id.size, .mtimeMs = mtimeMs(st.id) };
        }
        return stringify(out_alloc, Out{ .entries = entries });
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

    /// Create one directory. Its parent must exist inside a writable root.
    fn fsMkdir(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        try checkSyntax(req.path);

        const base = std.fs.path.basename(req.path);
        if (base.len == 0 or std.mem.eql(u8, base, ".")) return error.InvalidPath;
        const parent_req = std.fs.path.dirname(req.path) orelse return error.InvalidPath;

        const parent = try self.resolveExisting(parent_req);
        defer self.allocator.free(parent.canon);
        if (parent.root.access != .read_write) return error.ReadOnlyRoot;
        const pv = try openVerified(parent.root, parent.canon, true);
        pfs.close(pv.fd);

        const target = try joinZ(a, parent.canon, base);
        pfs.makeDir(target.ptr, 0o755) catch |e| return mapOpenError(e);
        const Out = struct { path: []const u8 };
        return stringify(out_alloc, Out{ .path = target });
    }

    fn fsOpen(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { path: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const found = try self.resolveExisting(req.path);
        defer self.allocator.free(found.canon);
        const v = try openVerified(found.root, found.canon, false);
        defer pfs.close(v.fd);
        if (v.st.kind != .file) return error.NotRegularFile;

        const writable = found.root.access == .read_write;
        const info = try self.files.grantWithInfo(found.canon, .{ .read = true, .write = writable });
        defer self.files.allocator.free(info.path);
        // The grant re-opened the path itself. It must be the object we verified.
        if (info.identity.dev != v.st.id.dev or info.identity.ino != v.st.id.ino) {
            _ = self.files.revoke(&info.token);
            return error.IdentityChanged;
        }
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
        return stringify(out_alloc, Out{
            .token = &info.token,
            .path = found.canon,
            .etag = info.identity.formatQuoted(&etag_buf),
            .size = info.identity.size,
            .mtimeMs = info.identity.mtimeMs(),
            .mode = info.mode,
            .read = true,
            .write = writable,
        });
    }

    fn fsRevoke(self: *BuiltinFs, a: std.mem.Allocator, out_alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
        const Req = struct { token: []const u8 = "" };
        const req = try parse(Req, a, payload);
        const ok = files_mod.isValidToken(req.token) and self.files.revoke(req.token);
        const Out = struct { ok: bool };
        return stringify(out_alloc, Out{ .ok = ok });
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
        try checkSyntax(req.path);

        const base = std.fs.path.basename(req.path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.InvalidPath;
        const parent_req = std.fs.path.dirname(req.path) orelse return error.InvalidPath;

        // The parent must exist inside a writable root.
        const parent = try self.resolveExisting(parent_req);
        defer self.allocator.free(parent.canon);
        if (parent.root.access != .read_write) return error.ReadOnlyRoot;
        const pv = try openVerified(parent.root, parent.canon, true);
        pfs.close(pv.fd);
        if (pv.st.kind != .directory) return error.NotDirectory;

        const target = try joinZ(a, parent.canon, base);
        // Existing target: refuse symlinks, and non-files.
        var existing_mode: ?u32 = null;
        if (openVerified(parent.root, target, false)) |tv| {
            defer pfs.close(tv.fd);
            if (tv.st.kind != .file) return error.NotRegularFile;
            existing_mode = tv.st.mode;
            if (!req.overwrite) return error.PathAlreadyExists;
        } else |e| switch (e) {
            error.NotFound => {},
            else => return e,
        }

        const tmp = try tempName(a, parent.canon, base);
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
        pfs.syncDir(parent.canon.ptr);

        // Report the file as it now is.
        const after = try openVerified(parent.root, target, false);
        defer pfs.close(after.fd);
        const Out = struct { path: []const u8, size: u64, mtimeMs: i64, mode: u32 };
        return stringify(out_alloc, Out{
            .path = target,
            .size = after.st.id.size,
            .mtimeMs = mtimeMs(after.st.id),
            .mode = after.st.mode,
        });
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

fn accessName(a: Access) []const u8 {
    return switch (a) {
        .read => "read",
        .read_write => "read_write",
    };
}

fn kindName(k: pfs.Kind) []const u8 {
    return switch (k) {
        .file => "file",
        .directory => "directory",
        .other => "other",
    };
}

fn mtimeMs(id: pfs.Identity) i64 {
    return id.mtime_sec * 1000 + @divTrunc(@as(i64, id.mtime_nsec), 1_000_000);
}

fn lessThanName(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn joinZ(a: std.mem.Allocator, dir: []const u8, base: []const u8) ![:0]u8 {
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.allocPrintSentinel(a, "{s}{s}{s}", .{ dir, sep, base }, 0);
}

fn tempName(a: std.mem.Allocator, dir: []const u8, base: []const u8) ![:0]u8 {
    var raw: [8]u8 = undefined;
    platform.random.fill(&raw) catch return error.RandomFailed;
    const hex = std.fmt.bytesToHex(raw, .lower);
    const name = try std.fmt.allocPrint(a, ".{s}.{s}.aerogel-tmp", .{ base, &hex });
    return joinZ(a, dir, name);
}

fn parse(comptime T: type, a: std.mem.Allocator, bytes: []const u8) !T {
    const parsed = std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    return parsed;
}

fn stringify(out_alloc: std.mem.Allocator, value: anytype) ![]u8 {
    return std.fmt.allocPrint(out_alloc, "{f}", .{std.json.fmt(value, .{})});
}

// ---------------------------------------------------------------------------
// Tests. Each one tries to get outside the roots or past a guarantee.
// ---------------------------------------------------------------------------

const TestEnv = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    /// Absolute path of the temp dir; `<root>/inside` is the configured root,
    /// `<root>/outside` holds secrets that must never be reachable.
    root: [:0]u8,
    files: *FileGrants,
    fs: *BuiltinFs,

    fn init(alloc: std.mem.Allocator, roots: []const Root) !TestEnv {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "inside");
        try tmp.dir.createDirPath(io, "outside");
        try tmp.dir.writeFile(io, .{ .sub_path = "inside/doc.txt", .data = "hello" });
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "SECRET" });
        const root: [:0]u8 = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        errdefer alloc.free(root);

        const files = try FileGrants.init(alloc, io);
        errdefer files.deinit();
        const fs = (try BuiltinFs.init(alloc, root, .{ .roots = roots }, files, null)).?;
        return .{ .alloc = alloc, .tmp = tmp, .root = root, .files = files, .fs = fs };
    }

    fn deinit(self: *TestEnv) void {
        self.fs.deinit();
        self.files.deinit();
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn path(self: *const TestEnv, rel: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.root, rel });
    }

    fn readFile(self: *const TestEnv, rel: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, rel, self.alloc, .limited(1 << 20));
    }

    /// Call a function with a JSON request built from a path.
    fn callPath(self: *TestEnv, name: []const u8, p: []const u8) ![]u8 {
        const req = try std.fmt.allocPrint(self.alloc, "{{\"path\":\"{s}\"}}", .{p});
        defer self.alloc.free(req);
        return self.fs.call(name, req, self.alloc);
    }

    fn callRel(self: *TestEnv, name: []const u8, rel: []const u8) ![]u8 {
        const p = try self.path(rel);
        defer self.alloc.free(p);
        return self.callPath(name, p);
    }

    fn symlink(self: *TestEnv, target_rel: []const u8, link_rel: []const u8) !void {
        const t = try self.path(target_rel);
        defer self.alloc.free(t);
        const l = try self.path(link_rel);
        defer self.alloc.free(l);
        const tz = try self.alloc.dupeSentinel(u8, t, 0);
        defer self.alloc.free(tz);
        const lz = try self.alloc.dupeSentinel(u8, l, 0);
        defer self.alloc.free(lz);
        try pfs.symlink(tz.ptr, lz.ptr);
    }

    /// Build a `fs_save_as` payload: u32 LE header length, JSON header, body.
    fn saveAsPayload(self: *TestEnv, p: []const u8, overwrite: bool, body: []const u8) ![]u8 {
        const header = try std.fmt.allocPrint(self.alloc, "{{\"path\":\"{s}\",\"overwrite\":{}}}", .{ p, overwrite });
        defer self.alloc.free(header);
        const out = try self.alloc.alloc(u8, 4 + header.len + body.len);
        std.mem.writeInt(u32, out[0..4], @intCast(header.len), .little);
        @memcpy(out[4 .. 4 + header.len], header);
        @memcpy(out[4 + header.len ..], body);
        return out;
    }
};

const rw_inside = [_]Root{.{ .path = "inside", .access = .read_write }};
const ro_inside = [_]Root{.{ .path = "inside", .access = .read }};

test "builtinFs: a leading ~ in a root expands to HOME, and needs HOME" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "docs", .default_dir);
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const files = try FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]Root{.{ .path = "~/docs", .access = .read_write }};
    const fs = (try BuiltinFs.init(alloc, "/", .{ .roots = &roots }, files, home)).?;
    defer fs.deinit();
    try std.testing.expect(std.mem.startsWith(u8, fs.roots[0].dir, home));
    try std.testing.expect(std.mem.endsWith(u8, fs.roots[0].dir, "/docs"));
    try std.testing.expectEqualStrings("~/docs", fs.roots[0].label);

    const home_root = [_]Root{.{ .path = "~" }};
    const fs2 = (try BuiltinFs.init(alloc, "/", .{ .roots = &home_root }, files, home)).?;
    defer fs2.deinit();
    try std.testing.expectEqualStrings(home, fs2.roots[0].dir);

    try std.testing.expectError(error.HomeUnset, BuiltinFs.init(alloc, "/", .{ .roots = &home_root }, files, null));
    // `~user` is not a home expansion; it is a plain relative path.
    const user_root = [_]Root{.{ .path = "~nobody" }};
    try std.testing.expectError(error.RootNotFound, BuiltinFs.init(alloc, "/", .{ .roots = &user_root }, files, home));
}

test "builtinFs: off unless configured" {
    const alloc = std.testing.allocator;
    var files_tmp = try FileGrants.init(alloc, std.testing.io);
    defer files_tmp.deinit();
    try std.testing.expect((try BuiltinFs.init(alloc, "/", .{}, files_tmp, null)) == null);
    try std.testing.expect(!isBuiltinName("not_a_builtin"));
    try std.testing.expect(isBuiltinName("fs_open"));
}

test "builtinFs: a root that is a file, or is missing, fails to start" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &ro_inside);
    defer env.deinit();
    const files2 = try FileGrants.init(alloc, std.testing.io);
    defer files2.deinit();
    const file_root = [_]Root{.{ .path = "inside/doc.txt" }};
    try std.testing.expectError(error.RootNotDirectory, BuiltinFs.init(alloc, env.root, .{ .roots = &file_root }, files2, null));
    const missing_root = [_]Root{.{ .path = "nope" }};
    try std.testing.expectError(error.RootNotFound, BuiltinFs.init(alloc, env.root, .{ .roots = &missing_root }, files2, null));
}

test "builtinFs: .., relative and NUL paths are refused before any OS call" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const escape = try env.path("inside/../outside/secret.txt");
    defer alloc.free(escape);
    try std.testing.expectError(error.PathEscapesRoot, env.callPath("fs_stat", escape));
    try std.testing.expectError(error.PathEscapesRoot, env.callPath("fs_open", escape));
    try std.testing.expectError(error.PathNotAbsolute, env.callPath("fs_open", "inside/doc.txt"));
    try std.testing.expectError(error.InvalidPath, env.callPath("fs_open", ""));
    try std.testing.expectError(error.InvalidJson, env.fs.call("fs_open", "not json", alloc));
}

test "builtinFs: absolute paths outside every root are refused" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const secret = try env.path("outside/secret.txt");
    defer alloc.free(secret);
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", secret));
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_stat", secret));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_list", "outside"));
    // A sibling whose name only shares the root's prefix is not inside it.
    const sibling = try env.path("insidesecret");
    defer alloc.free(sibling);
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "insidesecret", .data = "x" });
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", sibling));
}

test "builtinFs: symlinks pointing outside are refused, as a leaf and as a middle component" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.symlink("outside/secret.txt", "inside/leaf.txt");
    try env.symlink("outside", "inside/dirlink");
    const leaf = try env.path("inside/leaf.txt");
    defer alloc.free(leaf);
    const middle = try env.path("inside/dirlink/secret.txt");
    defer alloc.free(middle);
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", leaf));
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", middle));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_list", "inside/dirlink"));
    // Saving through the link must not reach the file it points at.
    const payload = try env.saveAsPayload(leaf, true, "PWNED");
    defer alloc.free(payload);
    // The link itself is refused (no-follow open), so nothing is written through it.
    try std.testing.expectError(error.SymlinkRefused, env.fs.call("fs_save_as", payload, alloc));
    const secret = try env.readFile("outside/secret.txt");
    defer alloc.free(secret);
    try std.testing.expectEqualStrings("SECRET", secret);
}

test "builtinFs: a symlink that stays inside the root works" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.symlink("inside/doc.txt", "inside/alias.txt");
    const alias = try env.path("inside/alias.txt");
    defer alloc.free(alias);
    const out = try env.callPath("fs_open", alias);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"token\":\"") != null);
}

test "builtinFs: a directory is not a regular file" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const dir = try env.path("inside");
    defer alloc.free(dir);
    try std.testing.expectError(error.NotRegularFile, env.callPath("fs_open", dir));
}

test "builtinFs: read-only root grants read only, and refuses saves" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &ro_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);
    const out = try env.callPath("fs_open", doc);
    defer alloc.free(out);
    const Parsed = struct { token: []const u8, write: bool };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.write);
    const entry = env.files.grants.get(parsed.value.token) orelse return error.TestUnexpectedResult;
    try std.testing.expect(entry.can_read and !entry.can_write);

    const target = try env.path("inside/new.txt");
    defer alloc.free(target);
    const payload = try env.saveAsPayload(target, false, "x");
    defer alloc.free(payload);
    try std.testing.expectError(error.ReadOnlyRoot, env.fs.call("fs_save_as", payload, alloc));
    try std.testing.expectError(error.ReadOnlyRoot, env.fs.call("fs_save_as", payload, alloc));
}

test "builtinFs: fs_save_as never overwrites unless asked, and writes atomically" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);

    const refuse = try env.saveAsPayload(doc, false, "replaced");
    defer alloc.free(refuse);
    try std.testing.expectError(error.PathAlreadyExists, env.fs.call("fs_save_as", refuse, alloc));
    const kept = try env.readFile("inside/doc.txt");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("hello", kept);

    const replace = try env.saveAsPayload(doc, true, "replaced");
    defer alloc.free(replace);
    const out = try env.fs.call("fs_save_as", replace, alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"size\":8") != null);
    const now = try env.readFile("inside/doc.txt");
    defer alloc.free(now);
    try std.testing.expectEqualStrings("replaced", now);

    // A new name works, and no temp file is left behind.
    const fresh = try env.path("inside/new.txt");
    defer alloc.free(fresh);
    const create = try env.saveAsPayload(fresh, false, "brand new");
    defer alloc.free(create);
    const out2 = try env.fs.call("fs_save_as", create, alloc);
    defer alloc.free(out2);
    const created = try env.readFile("inside/new.txt");
    defer alloc.free(created);
    try std.testing.expectEqualStrings("brand new", created);
    const listed = try env.callRel("fs_list", "inside");
    defer alloc.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "aerogel-tmp") == null);
}

test "builtinFs: fs_save_as refuses a parent outside the root and a bad header" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const escape = try env.path("outside/new.txt");
    defer alloc.free(escape);
    const payload = try env.saveAsPayload(escape, false, "x");
    defer alloc.free(payload);
    try std.testing.expectError(error.OutsideRoots, env.fs.call("fs_save_as", payload, alloc));
    const exists_outside = try env.readFile("outside/secret.txt");
    defer alloc.free(exists_outside);
    try std.testing.expectEqualStrings("SECRET", exists_outside);

    // Header length that runs past the payload.
    var bad = [_]u8{ 0xff, 0xff, 0x00, 0x00, '{', '}' };
    try std.testing.expectError(error.InvalidPayload, env.fs.call("fs_save_as", &bad, alloc));
    try std.testing.expectError(error.InvalidPayload, env.fs.call("fs_save_as", "ab", alloc));
}

test "builtinFs: fs_stat reports missing as not existing; fs_list is sorted" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const missing = try env.path("inside/absent.txt");
    defer alloc.free(missing);
    const s = try env.callPath("fs_stat", missing);
    defer alloc.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"exists\":false") != null);

    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside/b.txt", .data = "" });
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside/a.txt", .data = "" });
    const l = try env.callRel("fs_list", "inside");
    defer alloc.free(l);
    const a = std.mem.indexOf(u8, l, "a.txt") orelse return error.TestUnexpectedResult;
    const b = std.mem.indexOf(u8, l, "b.txt") orelse return error.TestUnexpectedResult;
    try std.testing.expect(a < b);
    try std.testing.expect(std.mem.indexOf(u8, l, "\"name\":\".\"") == null);
}

test "builtinFs: fs_revoke drops the grant, and a bad token is a no-op" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);
    const out = try env.callPath("fs_open", doc);
    defer alloc.free(out);
    const Parsed = struct { token: []const u8 };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const req = try std.fmt.allocPrint(alloc, "{{\"token\":\"{s}\"}}", .{parsed.value.token});
    defer alloc.free(req);
    const r1 = try env.fs.call("fs_revoke", req, alloc);
    defer alloc.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "\"ok\":true") != null);
    const r2 = try env.fs.call("fs_revoke", req, alloc);
    defer alloc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"ok\":false") != null);
    const r3 = try env.fs.call("fs_revoke", "{\"token\":\"../../etc\"}", alloc);
    defer alloc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "\"ok\":false") != null);
}

test "builtinFs: sandboxPaths lists read roots and only read-write roots as writable" {
    const alloc = std.testing.allocator;
    const both = [_]Root{
        .{ .path = "inside", .access = .read_write },
        .{ .path = "outside", .access = .read },
    };
    var env = try TestEnv.init(alloc, &both);
    defer env.deinit();
    const paths = try env.fs.sandboxPaths(alloc);
    defer alloc.free(paths.read);
    defer alloc.free(paths.write);
    try std.testing.expectEqual(@as(usize, 2), paths.read.len);
    try std.testing.expectEqual(@as(usize, 1), paths.write.len);
    try std.testing.expect(std.mem.endsWith(u8, paths.write[0], "inside"));
}

test "builtinFs: fs_list describes entries, without describing link targets outside the root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.tmp.dir.createDirPath(std.testing.io, "inside/sub");
    try env.symlink("inside/doc.txt", "inside/in_link");
    try env.symlink("outside/secret.txt", "inside/out_link");

    const out = try env.callRel("fs_list", "inside");
    defer alloc.free(out);
    const Entry = struct { name: []const u8, kind: []const u8, size: u64 };
    const parsed = try std.json.parseFromSlice(struct { entries: []const Entry }, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const want = [_]Entry{
        .{ .name = "doc.txt", .kind = "file", .size = 5 },
        .{ .name = "in_link", .kind = "file", .size = 5 },
        .{ .name = "out_link", .kind = "other", .size = 0 },
        .{ .name = "sub", .kind = "directory", .size = 0 },
    };
    try std.testing.expectEqual(want.len, parsed.value.entries.len);
    for (want, parsed.value.entries) |w, got| {
        try std.testing.expectEqualStrings(w.name, got.name);
        try std.testing.expectEqualStrings(w.kind, got.kind);
        // Directory and link sizes depend on the filesystem.
        if (std.mem.eql(u8, w.kind, "file")) try std.testing.expectEqual(w.size, got.size);
    }
}

test "builtinFs: fs_mkdir creates once, only inside a writable root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const made = try env.callRel("fs_mkdir", "inside/made");
    defer alloc.free(made);
    const stat = try env.callRel("fs_stat", "inside/made");
    defer alloc.free(stat);
    try std.testing.expect(std.mem.indexOf(u8, stat, "\"kind\":\"directory\"") != null);
    try std.testing.expectError(error.PathAlreadyExists, env.callRel("fs_mkdir", "inside/made"));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_mkdir", "outside/made"));

    var ro = try TestEnv.init(alloc, &ro_inside);
    defer ro.deinit();
    try std.testing.expectError(error.ReadOnlyRoot, ro.callRel("fs_mkdir", "inside/made"));
}

test "builtinFs: fs_roots reports HOME only when it is inside a root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const inside = try env.path("inside");
    defer alloc.free(inside);
    const outside = try env.path("outside");
    defer alloc.free(outside);
    for ([_][]const u8{ inside, outside }, [_][]const u8{ inside, "" }) |home, want| {
        const fs = (try BuiltinFs.init(alloc, env.root, .{ .roots = &rw_inside }, env.files, home)).?;
        defer fs.deinit();
        try std.testing.expectEqualStrings(want, fs.home);
    }
}
