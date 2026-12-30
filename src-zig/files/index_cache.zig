//! File search index cache built on top of `aerogel.cache` and `aerogel.sqlite`.
//!
//! Stores normalized `(path, name, size, mtime_ms, kind)` rows in SQLite so
//! cold starts of `md-launch` and other apps answer searches in milliseconds,
//! while stale snapshots refresh on a background thread. A search waits briefly
//! for that refresh, so that it finds files created or deleted moments ago.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../util/sqlite.zig");
const cache_mod = @import("../util/cache.zig");
const preview_mod = @import("preview.zig");

/// Short, because a walk of a home folder takes milliseconds: just enough that
/// typing does not walk again on every key.
pub const default_ttl_ms: i64 = 2 * 1000;
/// How long a search waits for a refresh before it answers from the old index.
const refresh_wait_ms: i64 = 250;

const IndexStorage = struct {
    pub const init_sql: ?[*:0]const u8 =
        "CREATE TABLE IF NOT EXISTS file_index_meta (" ++
        "  namespace TEXT NOT NULL," ++
        "  key TEXT NOT NULL," ++
        "  updated_ms INTEGER NOT NULL," ++
        "  PRIMARY KEY (namespace, key)" ++
        ");" ++
        "CREATE TABLE IF NOT EXISTS file_index_entries (" ++
        "  namespace TEXT NOT NULL," ++
        "  key TEXT NOT NULL," ++
        "  path TEXT NOT NULL," ++
        "  name TEXT NOT NULL," ++
        "  size INTEGER NOT NULL," ++
        "  mtime_ms INTEGER NOT NULL," ++
        "  kind INTEGER NOT NULL" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_file_index_entries_nk ON file_index_entries(namespace, key);";

    pub fn deinitValue(_: Allocator, idx: *preview_mod.Index) void {
        idx.deinit();
    }

    pub fn eql(a: *const preview_mod.Index, b: *const preview_mod.Index) bool {
        if (a.entries.items.len != b.entries.items.len) return false;
        for (a.entries.items, b.entries.items) |x, y| {
            if (x.size != y.size or x.mtime_ms != y.mtime_ms or x.kind != y.kind or !std.mem.eql(u8, x.path, y.path)) return false;
        }
        return true;
    }

    pub fn load(allocator: Allocator, db: *sqlite.Db, namespace: []const u8, key: []const u8) ?cache_mod.Loaded(preview_mod.Index) {
        var meta = db.prepare("SELECT updated_ms FROM file_index_meta WHERE namespace = ?1 AND key = ?2;") orelse return null;
        defer meta.finalize();
        _ = meta.bindText(1, namespace);
        _ = meta.bindText(2, key);
        if (meta.step() != .row) return null;
        const updated_ms = meta.columnInt64(0);

        var stmt = db.prepare("SELECT path, name, size, mtime_ms, kind FROM file_index_entries WHERE namespace = ?1 AND key = ?2;") orelse return null;
        defer stmt.finalize();
        _ = stmt.bindText(1, namespace);
        _ = stmt.bindText(2, key);

        var idx = preview_mod.Index.init(allocator);
        errdefer idx.deinit();

        while (true) {
            switch (stmt.step()) {
                .done => break,
                .err => {
                    idx.deinit();
                    return null;
                },
                .row => {
                    const p = stmt.columnText(0) orelse continue;
                    const n = stmt.columnText(1) orelse continue;
                    const size: u64 = @intCast(@max(0, stmt.columnInt64(2)));
                    const mtime_ms = stmt.columnInt64(3);
                    const kind_raw = stmt.columnInt64(4);
                    const kind: preview_mod.Kind = std.enums.fromInt(preview_mod.Kind, @as(u8, @intCast(@max(0, @min(kind_raw, 255))))) orelse
                        preview_mod.classify(p).kind;
                    idx.addEntry(p, n, size, mtime_ms, kind) catch break;
                },
            }
        }
        return .{ .value = idx, .updated_ms = updated_ms };
    }

    pub fn save(db: *sqlite.Db, namespace: []const u8, key: []const u8, updated_ms: i64, idx: *const preview_mod.Index) void {
        if (!db.beginImmediate()) return;
        errdefer db.rollback();

        var del = db.prepare("DELETE FROM file_index_entries WHERE namespace = ?1 AND key = ?2;") orelse {
            db.rollback();
            return;
        };
        _ = del.bindText(1, namespace);
        _ = del.bindText(2, key);
        const del_ok = del.step() == .done;
        del.finalize();
        if (!del_ok) {
            db.rollback();
            return;
        }

        var ins = db.prepare("INSERT INTO file_index_entries (namespace, key, path, name, size, mtime_ms, kind) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);") orelse {
            db.rollback();
            return;
        };
        defer ins.finalize();

        for (idx.entries.items) |e| {
            ins.reset();
            _ = ins.bindText(1, namespace);
            _ = ins.bindText(2, key);
            _ = ins.bindText(3, e.path);
            _ = ins.bindText(4, e.name);
            _ = ins.bindInt64(5, @intCast(@min(e.size, @as(u64, std.math.maxInt(i64)))));
            _ = ins.bindInt64(6, e.mtime_ms);
            _ = ins.bindInt64(7, @intFromEnum(e.kind));
            if (ins.step() != .done) {
                db.rollback();
                return;
            }
        }

        var meta = db.prepare("INSERT OR REPLACE INTO file_index_meta (namespace, key, updated_ms) VALUES (?1, ?2, ?3);") orelse {
            db.rollback();
            return;
        };
        _ = meta.bindText(1, namespace);
        _ = meta.bindText(2, key);
        _ = meta.bindInt64(3, updated_ms);
        const meta_ok = meta.step() == .done;
        meta.finalize();
        if (!meta_ok) {
            db.rollback();
            return;
        }

        _ = db.commit();
    }
};

const Inner = cache_mod.Cache(preview_mod.Index, IndexStorage);

const SearchCtx = struct { query: []const u8, limit: usize };

const WalkJob = struct {
    roots: [][]u8,
    max_depth: usize,
};

pub const IndexCache = struct {
    inner: Inner,

    pub fn init(allocator: Allocator, io: std.Io, cache_path: ?[]const u8) !IndexCache {
        return .{
            .inner = try Inner.init(allocator, io, .{
                .db_path = cache_path,
                .namespace = "builtin_fs",
                .ttl_ms = default_ttl_ms,
            }),
        };
    }

    pub fn deinit(self: *IndexCache) void {
        self.inner.deinit();
    }

    pub fn hasSqlite(self: *const IndexCache) bool {
        return self.inner.hasPersistentStore();
    }

    fn makeKey(allocator: Allocator, roots: []const []const u8, max_depth: usize) ![]u8 {
        const sorted = try allocator.alloc([]const u8, roots.len);
        defer allocator.free(sorted);
        @memcpy(sorted, roots);
        std.mem.sort([]const u8, sorted, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "v2|d{d}|", .{max_depth});
        for (sorted, 0..) |r, i| {
            if (i > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, r);
        }
        return out.toOwnedSlice(allocator);
    }

    fn searchCopy(ctx: SearchCtx, out_alloc: Allocator, idx: *const preview_mod.Index) ![]preview_mod.IndexEntry {
        const raw = try idx.search(out_alloc, ctx.query, ctx.limit);
        defer out_alloc.free(raw);
        const out = try out_alloc.alloc(preview_mod.IndexEntry, raw.len);
        for (raw, 0..) |h, i| {
            out[i] = .{
                .path = try out_alloc.dupe(u8, h.path),
                .name = try out_alloc.dupe(u8, h.name),
                .size = h.size,
                .mtime_ms = h.mtime_ms,
                .kind = h.kind,
            };
        }
        return out;
    }

    fn buildWalk(raw_ctx: ?*anyopaque, allocator: Allocator, io: std.Io, stop: *const std.atomic.Value(bool)) ?preview_mod.Index {
        const job: *WalkJob = @ptrCast(@alignCast(raw_ctx.?));
        const slices = allocator.alloc([]const u8, job.roots.len) catch return null;
        defer allocator.free(slices);
        for (job.roots, 0..) |r, i| slices[i] = r;

        var fresh = preview_mod.Index.init(allocator);
        fresh.walkRootsCancelable(io, slices, job.max_depth, stop);
        return fresh;
    }

    fn freeWalkJob(allocator: Allocator, raw_ctx: ?*anyopaque) void {
        const job: *WalkJob = @ptrCast(@alignCast(raw_ctx.?));
        for (job.roots) |r| allocator.free(r);
        allocator.free(job.roots);
        allocator.destroy(job);
    }

    fn makeWalkJob(allocator: Allocator, roots: []const []const u8, max_depth: usize) ?*WalkJob {
        const job = allocator.create(WalkJob) catch return null;
        const dup_roots = allocator.alloc([]u8, roots.len) catch {
            allocator.destroy(job);
            return null;
        };
        var filled: usize = 0;
        for (roots, 0..) |r, i| {
            dup_roots[i] = allocator.dupe(u8, r) catch {
                for (dup_roots[0..filled]) |p| allocator.free(p);
                allocator.free(dup_roots);
                allocator.destroy(job);
                return null;
            };
            filled += 1;
        }
        job.* = .{ .roots = dup_roots, .max_depth = max_depth };
        return job;
    }

    /// Search cached entries (memory -> SQLite -> cold walk). Copies hits into `out_alloc`.
    pub fn search(
        self: *IndexCache,
        out_alloc: Allocator,
        roots: []const []const u8,
        max_depth: usize,
        query: []const u8,
        limit: usize,
        force_refresh: bool,
    ) ![]preview_mod.IndexEntry {
        const key = try makeKey(self.inner.allocator, roots, max_depth);
        defer self.inner.allocator.free(key);

        if (!force_refresh) {
            const ctx: SearchCtx = .{ .query = query, .limit = limit };
            if (try self.inner.getWith(key, out_alloc, ctx, []preview_mod.IndexEntry, searchCopy)) |hit| {
                if (!hit.stale) return hit.value;
                const job = makeWalkJob(self.inner.allocator, roots, max_depth) orelse return hit.value;
                self.inner.scheduleRefresh(key, job, buildWalk, freeWalkJob);
                if (!self.inner.waitRefresh(refresh_wait_ms)) return hit.value;
                const fresh = try self.inner.getWith(key, out_alloc, ctx, []preview_mod.IndexEntry, searchCopy);
                return if (fresh) |f| f.value else hit.value;
            }
        }

        // Cold miss or forced refresh: walk outside the lock, then persist & store.
        var threaded: std.Io.Threaded = .init(self.inner.allocator, .{});
        defer threaded.deinit();

        var fresh = preview_mod.Index.init(self.inner.allocator);
        errdefer fresh.deinit();
        fresh.walkRootsCancelable(threaded.io(), roots, max_depth, &self.inner.stopping);

        const hits = try searchCopy(.{ .query = query, .limit = limit }, out_alloc, &fresh);
        try self.inner.put(key, fresh);
        return hits;
    }
};
