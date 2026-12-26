//! One-shot blob handles served at `/_aerogel/blob/<id>`.

const std = @import("std");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const time_mod = @import("../util/time.zig");
const platform = @import("../platform/platform.zig");
const compress_mod = @import("../util/compress.zig");
const wire = @import("wire.zig");

const Blob = struct {
    ptr: ?*anyopaque,
    len: u32,
    mime: []const u8,
    owned: bool,
    /// The library that allocated `ptr` (owned blobs only).
    lib_idx: usize,
    expires: i64,
};

pub const BlobStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Frees owned blob memory; indexed by `Blob.lib_idx`.
    natives: []NativeCapability,
    lock: std.Io.Mutex = .init,
    map: std.AutoHashMap(u64, Blob),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, natives: []NativeCapability) BlobStore {
        return .{ .allocator = allocator, .io = io, .natives = natives, .map = std.AutoHashMap(u64, Blob).init(allocator) };
    }

    pub fn deinit(self: *BlobStore) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var it = self.map.valueIterator();
        while (it.next()) |blob| self.release(blob.*);
        self.map.deinit();
    }

    fn release(self: *BlobStore, blob: Blob) void {
        if (blob.owned and blob.lib_idx < self.natives.len) {
            self.natives[blob.lib_idx].freeOutput(blob.ptr);
        }
        self.allocator.free(blob.mime);
    }

    /// Returns the handle id, or 0 on failure.
    pub fn register(self: *BlobStore, ptr: ?*anyopaque, len: u32, mime: []const u8, owned: bool, lib_idx: usize) u64 {
        var id: u64 = platform.random.int(u64);
        if (id == 0) id = 1;

        const mime_dupe = self.allocator.dupe(u8, mime) catch return 0;

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        self.map.put(id, .{
            .ptr = ptr,
            .len = len,
            .mime = mime_dupe,
            .owned = owned,
            .lib_idx = lib_idx,
            .expires = time_mod.milliTimestamp() + 300_000,
        }) catch {
            self.allocator.free(mime_dupe);
            return 0;
        };

        return id;
    }

    pub fn sweepExpired(self: *BlobStore) void {
        const now = time_mod.milliTimestamp();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var expired = std.array_list.Managed(u64).init(self.allocator);
        defer expired.deinit();
        var it = self.map.iterator();
        while (it.next()) |kv| {
            if (now > kv.value_ptr.expires) expired.append(kv.key_ptr.*) catch {};
        }
        for (expired.items) |id| {
            if (self.map.fetchRemove(id)) |kv| self.release(kv.value);
        }
    }

    pub fn serve(self: *BlobStore, res: anytype, id_str: []const u8, accept_gzip: bool) !void {
        const id = std.fmt.parseInt(u64, id_str, 10) catch {
            try res.sendEmpty(404);
            return;
        };

        self.lock.lockUncancelable(self.io);
        const found = self.map.fetchRemove(id);
        self.lock.unlock(self.io);

        const blob = (found orelse {
            try res.sendEmpty(404);
            return;
        }).value;
        defer self.release(blob);

        const data: []const u8 = if (blob.ptr != null and blob.len > 0)
            @as([*]const u8, @ptrCast(blob.ptr.?))[0..blob.len]
        else
            &[_]u8{};

        if (accept_gzip and blob.len > wire.CompressionThreshold and compress_mod.isCompressibleMime(blob.mime)) {
            if (compress_mod.tryCompressGzip(self.allocator, &.{data})) |gz| {
                defer self.allocator.free(gz);
                try res.sendWithHeaderSlice(200, gz, &.{
                    .{ .name = "Content-Type", .value = blob.mime },
                    .{ .name = "Content-Encoding", .value = "gzip" },
                });
                return;
            }
        }

        try res.send(200, blob.mime, data);
    }
};
