//! Shared SQLite3 wrapper backed directly by system `<sqlite3.h>` via
//! `translate-c` (configured in `aerogel/build.zig`).
//!
//! Exposed as `aerogel.sqlite` so any app depending on `aerogel` can use it
//! without extra build wiring.

const std = @import("std");
const c = @import("sqlite_c");
const Allocator = std.mem.Allocator;

// SQLITE_TRANSIENT is `((sqlite3_destructor_type)-1)` in C, which translate-c
// cannot always emit as a typed function pointer constant.
const transient: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));

pub const StepResult = enum { row, done, err };

pub const Error = error{
    OpenFailed,
    InitFailed,
    OutOfMemory,
};

pub fn isAvailable() bool {
    return true;
}

/// Prepared statement handle tied to its parent `Db`. Call `finalize()` when done.
pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn finalize(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn reset(self: *Stmt) void {
        _ = c.sqlite3_reset(self.handle);
    }

    pub fn clearBindings(self: *Stmt) void {
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    pub fn step(self: *Stmt) StepResult {
        return switch (c.sqlite3_step(self.handle)) {
            c.SQLITE_ROW => .row,
            c.SQLITE_DONE => .done,
            else => .err,
        };
    }

    /// 1-indexed parameter binding helpers.
    pub fn bindNull(self: *Stmt, idx: c_int) bool {
        return c.sqlite3_bind_null(self.handle, idx) == c.SQLITE_OK;
    }

    pub fn bindInt64(self: *Stmt, idx: c_int, val: i64) bool {
        return c.sqlite3_bind_int64(self.handle, idx, val) == c.SQLITE_OK;
    }

    pub fn bindText(self: *Stmt, idx: c_int, text: []const u8) bool {
        const ptr: [*]const u8 = if (text.len > 0) text.ptr else "".ptr;
        return c.sqlite3_bind_text(self.handle, idx, ptr, @intCast(text.len), transient) == c.SQLITE_OK;
    }

    pub fn bindBlob(self: *Stmt, idx: c_int, bytes: []const u8) bool {
        const ptr: [*]const u8 = if (bytes.len > 0) bytes.ptr else "".ptr;
        return c.sqlite3_bind_blob(self.handle, idx, ptr, @intCast(bytes.len), transient) == c.SQLITE_OK;
    }

    /// 0-indexed column readers. Slices are valid until the next `step()`/`reset()`/`finalize()`.
    pub fn columnInt64(self: *Stmt, col: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, col);
    }

    pub fn columnText(self: *Stmt, col: c_int) ?[]const u8 {
        const ptr = c.sqlite3_column_text(self.handle, col) orelse return null;
        return ptr[0..@intCast(@max(0, c.sqlite3_column_bytes(self.handle, col)))];
    }

    pub fn columnBlob(self: *Stmt, col: c_int) ?[]const u8 {
        const ptr: [*]const u8 = @ptrCast(c.sqlite3_column_blob(self.handle, col) orelse return null);
        return ptr[0..@intCast(@max(0, c.sqlite3_column_bytes(self.handle, col)))];
    }
};

/// Open SQLite3 database handle.
pub const Db = struct {
    handle: *c.sqlite3,

    /// Open (creating parent directories if needed) with WAL mode enabled.
    pub fn open(allocator: Allocator, io: std.Io, path: []const u8) ?Db {
        return openOrError(allocator, io, path) catch null;
    }

    pub fn openOrError(allocator: Allocator, io: std.Io, path: []const u8) Error!Db {
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(io, dir) catch return error.OpenFailed;
        }
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);

        var db_opt: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(path_z.ptr, &db_opt, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX, null);
        if (rc != c.SQLITE_OK or db_opt == null) {
            if (db_opt) |d| _ = c.sqlite3_close(d);
            return error.OpenFailed;
        }
        var db: Db = .{ .handle = db_opt.? };
        if (!db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 2000;")) {
            _ = c.sqlite3_close(db.handle);
            return error.InitFailed;
        }
        return db;
    }

    /// Open an isolated in-memory database (useful for tests or scratch queries).
    pub fn openMemory() ?Db {
        var db_opt: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(":memory:", &db_opt, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX, null);
        if (rc != c.SQLITE_OK or db_opt == null) {
            if (db_opt) |d| _ = c.sqlite3_close(d);
            return null;
        }
        return .{ .handle = db_opt.? };
    }

    pub fn deinit(self: *Db) void {
        _ = c.sqlite3_close(self.handle);
    }

    pub fn errmsg(self: *const Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    pub fn exec(self: *Db, sql: [*:0]const u8) bool {
        var err_ptr: [*c]u8 = null;
        const rc = c.sqlite3_exec(self.handle, sql, null, null, &err_ptr);
        if (err_ptr != null) c.sqlite3_free(err_ptr);
        return rc == c.SQLITE_OK;
    }

    pub fn prepare(self: *const Db, sql: []const u8) ?Stmt {
        var stmt_opt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &stmt_opt, null) != c.SQLITE_OK or stmt_opt == null) {
            return null;
        }
        return .{ .handle = stmt_opt.? };
    }

    pub fn beginImmediate(self: *Db) bool {
        return self.exec("BEGIN IMMEDIATE;");
    }

    pub fn commit(self: *Db) bool {
        return self.exec("COMMIT;");
    }

    pub fn rollback(self: *Db) void {
        _ = self.exec("ROLLBACK;");
    }
};
