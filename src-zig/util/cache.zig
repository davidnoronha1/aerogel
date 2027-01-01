//! Generic two-tier cache shared across aerogel and apps built on it:
//!   1. In-memory hash map (mutex-guarded) for sub-millisecond reads.
//!   2. Optional SQLite persistence via `aerogel.sqlite` (gracefully falls back
//!      to in-memory-only if SQLite is unavailable or `db_path` is null).
//!
//! Supports TTL staleness checks, stale-while-revalidate background refreshes
//! with clean cancellation on `deinit()`, and both typed (`Cache`) and
//! ready-to-use byte/JSON (`KvCache`) APIs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite.zig");

pub const default_ttl_ms: i64 = 5 * 60 * 1000;

pub fn Loaded(comptime T: type) type {
    return struct {
        value: T,
        updated_ms: i64,
    };
}

pub fn Hit(comptime R: type) type {
    return struct {
        value: R,
        stale: bool,
    };
}

pub const Options = struct {
    /// Optional SQLite database file path. `null` runs in-memory only.
    db_path: ?[]const u8 = null,
    /// Logical namespace separating multiple caches sharing one SQLite file.
    namespace: []const u8 = "default",
    /// Entries older than `ttl_ms` are reported as stale for background refresh.
    ttl_ms: i64 = default_ttl_ms,
};

/// Generic two-tier cache over `T`.
///
/// `Storage` must provide:
/// - `pub fn deinitValue(allocator: Allocator, val: *T) void`
/// And may optionally provide:
/// - `pub const init_sql: ?[*:0]const u8`
/// - `pub fn load(allocator: Allocator, db: *sqlite.Db, namespace: []const u8, key: []const u8) ?Loaded(T)`
/// - `pub fn save(db: *sqlite.Db, namespace: []const u8, key: []const u8, updated_ms: i64, val: *const T) void`
/// - `pub fn remove(db: *sqlite.Db, namespace: []const u8, key: []const u8) void`
/// - `pub fn clear(db: *sqlite.Db, namespace: []const u8) void`
/// - `pub fn eql(a: *const T, b: *const T) bool`: a refresh that changed nothing is then not saved again
pub fn Cache(comptime T: type, comptime Storage: type) type {
    return struct {
        const Self = @This();

        const Entry = struct {
            value: T,
            updated_ms: i64,
        };

        pub const ReadResult = struct {
            stale: bool,
        };

        const RefreshTask = struct {
            cache: *Self,
            key: []u8,
            ctx: ?*anyopaque,
            build: *const fn (?*anyopaque, Allocator, std.Io, *const std.atomic.Value(bool)) ?T,
            free_ctx: ?*const fn (Allocator, ?*anyopaque) void,
        };

        allocator: Allocator,
        io: std.Io,
        namespace: []u8,
        ttl_ms: i64,
        mutex: std.Io.Mutex = .init,
        entries: std.StringHashMapUnmanaged(Entry) = .empty,
        db: ?sqlite.Db = null,
        stopping: std.atomic.Value(bool) = .init(false),
        refreshing: std.atomic.Value(bool) = .init(false),
        refresh_thread: ?std.Thread = null,

        pub fn init(allocator: Allocator, io: std.Io, opts: Options) !Self {
            var self: Self = .{
                .allocator = allocator,
                .io = io,
                .namespace = try allocator.dupe(u8, opts.namespace),
                .ttl_ms = opts.ttl_ms,
            };
            if (opts.db_path) |path| {
                if (sqlite.Db.open(allocator, io, path)) |opened| {
                    var db = opened;
                    const ok = if (@hasDecl(Storage, "init_sql"))
                        if (Storage.init_sql) |sql| db.exec(sql) else true
                    else
                        true;
                    if (ok) self.db = db else db.deinit();
                }
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.stopping.store(true, .release);
            if (self.refresh_thread) |th| {
                th.join();
                self.refresh_thread = null;
            }
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
                Storage.deinitValue(self.allocator, &kv.value_ptr.value);
            }
            self.entries.deinit(self.allocator);
            if (self.db) |*db| db.deinit();
            self.allocator.free(self.namespace);
        }

        pub fn hasPersistentStore(self: *const Self) bool {
            return self.db != null;
        }

        pub fn nowMs(self: *const Self) i64 {
            return std.Io.Clock.real.now(self.io).toMilliseconds();
        }

        /// Look up `key` in memory, falling back to SQLite if configured.
        /// If found, calls `readFn(ctx, out_alloc, &value)` while holding the
        /// lock and returns its result along with whether the entry is stale.
        pub fn getWith(
            self: *Self,
            key: []const u8,
            out_alloc: Allocator,
            read_ctx: anytype,
            comptime R: type,
            comptime readFn: fn (@TypeOf(read_ctx), Allocator, *const T) anyerror!R,
        ) !?Hit(R) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            if (self.entries.getPtr(key)) |entry| {
                return .{
                    .value = try readFn(read_ctx, out_alloc, &entry.value),
                    .stale = (self.nowMs() - entry.updated_ms) > self.ttl_ms,
                };
            }

            if (@hasDecl(Storage, "load")) {
                if (self.db) |*db| {
                    if (Storage.load(self.allocator, db, self.namespace, key)) |loaded| {
                        const key_owned = try self.allocator.dupe(u8, key);
                        errdefer self.allocator.free(key_owned);
                        try self.entries.put(self.allocator, key_owned, .{
                            .value = loaded.value,
                            .updated_ms = loaded.updated_ms,
                        });
                        const entry = self.entries.getPtr(key_owned).?;
                        return .{
                            .value = try readFn(read_ctx, out_alloc, &entry.value),
                            .stale = (self.nowMs() - entry.updated_ms) > self.ttl_ms,
                        };
                    }
                }
            }
            return null;
        }

        /// Store `value` under `key` in memory and (if configured) SQLite.
        /// Takes ownership of `value`.
        pub fn put(self: *Self, key: []const u8, value: T) !void {
            const now = self.nowMs();
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (@hasDecl(Storage, "save")) {
                if (self.db) |*db| Storage.save(db, self.namespace, key, now, &value);
            }
            try self.putLocked(key, value, now);
        }

        /// Remove one key from memory and SQLite.
        pub fn remove(self: *Self, key: []const u8) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.entries.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
                var val = kv.value.value;
                Storage.deinitValue(self.allocator, &val);
            }
            if (@hasDecl(Storage, "remove")) {
                if (self.db) |*db| Storage.remove(db, self.namespace, key);
            }
        }

        /// Clear every key in this cache namespace from memory and SQLite.
        pub fn clear(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
                Storage.deinitValue(self.allocator, &kv.value_ptr.value);
            }
            self.entries.clearRetainingCapacity();
            if (@hasDecl(Storage, "clear")) {
                if (self.db) |*db| Storage.clear(db, self.namespace);
            }
        }

        /// Run `build` on a background thread (at most one refresh active at a time).
        /// On completion, persists to SQLite and swaps into memory unless `deinit()` started.
        pub fn scheduleRefresh(
            self: *Self,
            key: []const u8,
            ctx: ?*anyopaque,
            build: *const fn (?*anyopaque, Allocator, std.Io, *const std.atomic.Value(bool)) ?T,
            free_ctx: ?*const fn (Allocator, ?*anyopaque) void,
        ) void {
            if (self.stopping.load(.acquire)) {
                if (free_ctx) |f| f(self.allocator, ctx);
                return;
            }
            if (self.refreshing.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
                if (free_ctx) |f| f(self.allocator, ctx);
                return;
            }

            self.mutex.lockUncancelable(self.io);
            if (self.refresh_thread) |prev| {
                prev.join();
                self.refresh_thread = null;
            }
            self.mutex.unlock(self.io);

            const key_dup = self.allocator.dupe(u8, key) catch {
                if (free_ctx) |f| f(self.allocator, ctx);
                self.refreshing.store(false, .release);
                return;
            };
            const task = self.allocator.create(RefreshTask) catch {
                self.allocator.free(key_dup);
                if (free_ctx) |f| f(self.allocator, ctx);
                self.refreshing.store(false, .release);
                return;
            };
            task.* = .{ .cache = self, .key = key_dup, .ctx = ctx, .build = build, .free_ctx = free_ctx };

            const th = std.Thread.spawn(.{}, runRefresh, .{task}) catch {
                self.allocator.destroy(task);
                self.allocator.free(key_dup);
                if (free_ctx) |f| f(self.allocator, ctx);
                self.refreshing.store(false, .release);
                return;
            };
            self.mutex.lockUncancelable(self.io);
            self.refresh_thread = th;
            self.mutex.unlock(self.io);
        }

        /// Wait for the running refresh, if any. False if it takes longer than `timeout_ms`.
        pub fn waitRefresh(self: *Self, timeout_ms: i64) bool {
            // Polls, because an `Io.Event` cannot be reset while another search may still be waking from it.
            const start = std.Io.Clock.awake.now(self.io).toMilliseconds();
            while (self.refreshing.load(.acquire)) {
                if (std.Io.Clock.awake.now(self.io).toMilliseconds() - start >= timeout_ms) return false;
                self.io.sleep(.fromMilliseconds(1), .awake) catch return false;
            }
            return true;
        }

        fn putLocked(self: *Self, key: []const u8, value: T, updated_ms: i64) !void {
            if (self.entries.getPtr(key)) |existing| {
                Storage.deinitValue(self.allocator, &existing.value);
                existing.value = value;
                existing.updated_ms = updated_ms;
                return;
            }
            const key_owned = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_owned);
            try self.entries.put(self.allocator, key_owned, .{
                .value = value,
                .updated_ms = updated_ms,
            });
        }

        fn runRefresh(task: *RefreshTask) void {
            const self = task.cache;
            defer {
                if (task.free_ctx) |f| f(self.allocator, task.ctx);
                self.allocator.free(task.key);
                self.allocator.destroy(task);
                self.refreshing.store(false, .release);
            }
            if (self.stopping.load(.acquire)) return;

            var threaded: std.Io.Threaded = .init(self.allocator, .{});
            defer threaded.deinit();

            var fresh = task.build(task.ctx, self.allocator, threaded.io(), &self.stopping) orelse return;
            if (self.stopping.load(.acquire)) {
                Storage.deinitValue(self.allocator, &fresh);
                return;
            }
            const now = self.nowMs();
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping.load(.acquire)) {
                Storage.deinitValue(self.allocator, &fresh);
                return;
            }
            const unchanged = if (@hasDecl(Storage, "eql"))
                if (self.entries.getPtr(task.key)) |old| Storage.eql(&old.value, &fresh) else false
            else
                false;
            if (@hasDecl(Storage, "save") and !unchanged) {
                if (self.db) |*db| Storage.save(db, self.namespace, task.key, now, &fresh);
            }
            self.putLocked(task.key, fresh, now) catch {
                Storage.deinitValue(self.allocator, &fresh);
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Ready-to-use byte/JSON key-value cache backed by a shared SQLite table
// ---------------------------------------------------------------------------

const KvStorage = struct {
    pub const init_sql: ?[*:0]const u8 =
        "CREATE TABLE IF NOT EXISTS kv_cache (" ++
        "  namespace TEXT NOT NULL," ++
        "  key TEXT NOT NULL," ++
        "  value BLOB NOT NULL," ++
        "  updated_ms INTEGER NOT NULL," ++
        "  PRIMARY KEY (namespace, key)" ++
        ");";

    pub fn deinitValue(allocator: Allocator, val: *[]u8) void {
        allocator.free(val.*);
    }

    pub fn load(allocator: Allocator, db: *sqlite.Db, namespace: []const u8, key: []const u8) ?Loaded([]u8) {
        var stmt = db.prepare("SELECT value, updated_ms FROM kv_cache WHERE namespace = ?1 AND key = ?2;") orelse return null;
        defer stmt.finalize();
        _ = stmt.bindText(1, namespace);
        _ = stmt.bindText(2, key);
        if (stmt.step() != .row) return null;
        const blob = stmt.columnBlob(0) orelse "";
        const copy = allocator.dupe(u8, blob) catch return null;
        return .{ .value = copy, .updated_ms = stmt.columnInt64(1) };
    }

    pub fn save(db: *sqlite.Db, namespace: []const u8, key: []const u8, updated_ms: i64, val: *const []u8) void {
        var stmt = db.prepare("INSERT OR REPLACE INTO kv_cache (namespace, key, value, updated_ms) VALUES (?1, ?2, ?3, ?4);") orelse return;
        defer stmt.finalize();
        _ = stmt.bindText(1, namespace);
        _ = stmt.bindText(2, key);
        _ = stmt.bindBlob(3, val.*);
        _ = stmt.bindInt64(4, updated_ms);
        _ = stmt.step();
    }

    pub fn remove(db: *sqlite.Db, namespace: []const u8, key: []const u8) void {
        var stmt = db.prepare("DELETE FROM kv_cache WHERE namespace = ?1 AND key = ?2;") orelse return;
        defer stmt.finalize();
        _ = stmt.bindText(1, namespace);
        _ = stmt.bindText(2, key);
        _ = stmt.step();
    }

    pub fn clear(db: *sqlite.Db, namespace: []const u8) void {
        var stmt = db.prepare("DELETE FROM kv_cache WHERE namespace = ?1;") orelse return;
        defer stmt.finalize();
        _ = stmt.bindText(1, namespace);
        _ = stmt.step();
    }
};

/// Ready-to-use two-tier cache for arbitrary bytes or serialized JSON blobs.
pub const KvCache = struct {
    inner: Cache([]u8, KvStorage),

    pub fn init(allocator: Allocator, io: std.Io, opts: Options) !KvCache {
        return .{ .inner = try Cache([]u8, KvStorage).init(allocator, io, opts) };
    }

    pub fn deinit(self: *KvCache) void {
        self.inner.deinit();
    }

    pub fn hasPersistentStore(self: *const KvCache) bool {
        return self.inner.hasPersistentStore();
    }

    fn dupeValue(_: void, out_alloc: Allocator, val: *const []u8) ![]u8 {
        return out_alloc.dupe(u8, val.*);
    }

    pub fn get(self: *KvCache, out_alloc: Allocator, key: []const u8) !?Hit([]u8) {
        return self.inner.getWith(key, out_alloc, {}, []u8, dupeValue);
    }

    pub fn put(self: *KvCache, key: []const u8, value: []const u8) !void {
        const copy = try self.inner.allocator.dupe(u8, value);
        errdefer self.inner.allocator.free(copy);
        try self.inner.put(key, copy);
    }

    pub fn remove(self: *KvCache, key: []const u8) void {
        self.inner.remove(key);
    }

    pub fn clear(self: *KvCache) void {
        self.inner.clear();
    }
};
