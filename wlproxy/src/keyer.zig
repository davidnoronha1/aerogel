//! Chroma keying of a widget's wl_shm buffers.
//!
//! Chromium draws opaque ARGB8888, so a page paints its background in a key colour and the
//! proxy replaces exactly those pixels, in the client's own memory, before the compositor
//! reads them. Keeps a mapping of every shm pool of a connection for that.
//!
//! Pools are matched to their descriptors by kind: wl_shm.create_pool is the only request a
//! client sends with a regular file (clipboard transfers pass pipes or sockets), so the
//! n-th regular file received belongs to the n-th pool.

const std = @import("std");
const linux = std.os.linux;
const config_mod = @import("config.zig");

const max_pending_fds = 32;
const argb8888: u32 = 0;

fn statFd(fd: linux.fd_t, mask: linux.STATX) ?linux.Statx {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stx);
    return if (linux.errno(rc) == .SUCCESS) stx else null;
}

const Pool = struct {
    fd: linux.fd_t,
    map: []align(std.heap.page_size_min) u8 = &.{},
    /// The wl_shm_pool object plus every buffer made from it, which may outlive it.
    refs: u32 = 1,

    fn remap(self: *Pool, size: u32) void {
        if (self.map.len > 0) std.posix.munmap(self.map);
        self.map = &.{};
        if (size == 0) return;
        // Touching a page past the end of the file would kill the proxy.
        const stx = statFd(self.fd, .{ .SIZE = true }) orelse return;
        if (stx.size < size) return;
        self.map = std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, self.fd, 0) catch &.{};
    }
};

const Buffer = struct {
    pool: *Pool,
    offset: u32,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
};

pub const Keyer = struct {
    alloc: std.mem.Allocator,
    pools: std.AutoHashMapUnmanaged(u32, *Pool) = .empty,
    buffers: std.AutoHashMapUnmanaged(u32, Buffer) = .empty,
    /// Descriptors received for pools whose create_pool hasn't been translated yet.
    pending: [max_pending_fds]linux.fd_t = undefined,
    pending_len: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Keyer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Keyer) void {
        var buffers = self.buffers.valueIterator();
        while (buffers.next()) |b| self.release(b.pool);
        self.buffers.deinit(self.alloc);
        var pools = self.pools.valueIterator();
        while (pools.next()) |p| self.release(p.*);
        self.pools.deinit(self.alloc);
        for (self.pending[0..self.pending_len]) |fd| _ = linux.close(fd);
    }

    /// Look at a descriptor from the client; keeps its own copy if it can be a pool's.
    pub fn offerFd(self: *Keyer, fd: linux.fd_t) void {
        const stx = statFd(fd, .{ .TYPE = true }) orelse return;
        if (!linux.S.ISREG(stx.mode)) return;
        const dup = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
        if (linux.errno(dup) != .SUCCESS) return;
        if (self.pending_len == max_pending_fds) _ = linux.close(self.takeFd().?);
        self.pending[self.pending_len] = @intCast(dup);
        self.pending_len += 1;
    }

    fn takeFd(self: *Keyer) ?linux.fd_t {
        if (self.pending_len == 0) return null;
        const fd = self.pending[0];
        self.pending_len -= 1;
        @memmove(self.pending[0..self.pending_len], self.pending[1..][0..self.pending_len]);
        return fd;
    }

    fn release(self: *Keyer, pool: *Pool) void {
        pool.refs -= 1;
        if (pool.refs > 0) return;
        pool.remap(0);
        _ = linux.close(pool.fd);
        self.alloc.destroy(pool);
    }

    pub fn createPool(self: *Keyer, id: u32, size: u32) !void {
        self.destroyPool(id);
        const fd = self.takeFd() orelse return;
        errdefer _ = linux.close(fd);
        const pool = try self.alloc.create(Pool);
        errdefer self.alloc.destroy(pool);
        pool.* = .{ .fd = fd };
        try self.pools.put(self.alloc, id, pool);
        pool.remap(size);
    }

    pub fn resizePool(self: *Keyer, id: u32, size: u32) void {
        if (self.pools.get(id)) |pool| pool.remap(size);
    }

    pub fn destroyPool(self: *Keyer, id: u32) void {
        if (self.pools.fetchRemove(id)) |old| self.release(old.value);
    }

    pub fn createBuffer(self: *Keyer, id: u32, pool_id: u32, offset: u32, width: u32, height: u32, stride: u32, format: u32) !void {
        self.destroyBuffer(id);
        const pool = self.pools.get(pool_id) orelse return;
        try self.buffers.put(self.alloc, id, .{ .pool = pool, .offset = offset, .width = width, .height = height, .stride = stride, .format = format });
        pool.refs += 1;
    }

    pub fn destroyBuffer(self: *Keyer, id: u32) void {
        if (self.buffers.fetchRemove(id)) |old| self.release(old.value.pool);
    }

    /// Make a whole buffer transparent.
    pub fn clear(self: *Keyer, buffer_id: u32) void {
        var it = self.rows(buffer_id) orelse return;
        while (it.next()) |row| @memset(row, 0);
    }

    const Rows = struct {
        buffer: Buffer,
        y: u32 = 0,

        fn next(self: *Rows) ?[]u32 {
            const b = self.buffer;
            if (self.y == b.height) return null;
            const start = b.offset + @as(usize, self.y) * b.stride;
            self.y += 1;
            const bytes: []align(4) u8 = @alignCast(b.pool.map[start..][0 .. @as(usize, b.width) * 4]);
            return std.mem.bytesAsSlice(u32, bytes);
        }
    };

    /// The pixel rows of an ARGB buffer that lies wholly inside its mapping.
    fn rows(self: *Keyer, buffer_id: u32) ?Rows {
        const b = self.buffers.get(buffer_id) orelse return null;
        if (b.format != argb8888) return null;
        const row_bytes = @as(u64, b.width) * 4;
        if (b.height == 0 or row_bytes == 0 or b.stride < row_bytes or b.stride % 4 != 0 or b.offset % 4 != 0) return null;
        const end = @as(u64, b.offset) + @as(u64, b.stride) * (b.height - 1) + row_bytes;
        if (end > b.pool.map.len) return null;
        return .{ .buffer = b };
    }

    /// Replace the key colours in a buffer that is about to be committed. The whole buffer is
    /// scanned: Chromium carries pixels over between buffers, so damage alone isn't enough to
    /// know what still holds a key.
    /// Returns whether any pixel was a key.
    pub fn apply(self: *Keyer, buffer_id: u32, keys: []const config_mod.Key) bool {
        var it = self.rows(buffer_id) orelse return false;
        var found = false;
        while (it.next()) |row| found = replace(row, keys) or found;
        return found;
    }
};

pub fn replace(pixels: []u32, keys: []const config_mod.Key) bool {
    var found = false;
    const Block = @Vector(8, u32);
    var i: usize = 0;
    while (i < pixels.len) {
        const n = @min(pixels.len - i, 8);
        // Skip blocks without any key quickly.
        if (n == 8) {
            const block: Block = pixels[i..][0..8].*;
            var hit: @Vector(8, bool) = @splat(false);
            for (keys) |k| hit |= block == @as(Block, @splat(k.from));
            if (!@reduce(.Or, hit)) {
                i += 8;
                continue;
            }
        }
        for (pixels[i..][0..n]) |*p| {
            for (keys) |k| {
                if (p.* == k.from) {
                    p.* = k.to;
                    found = true;
                    break;
                }
            }
        }
        i += n;
    }
    return found;
}
