//! File name index for a process that stays running (the daemon). It walks the roots once and
//! watches every folder; a search then lists only the folders in which names changed since
//! the last one. Between searches it does nothing.
//!
//! Not thread-safe: the daemon uses it on its worker only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const watch = @import("../platform/platform.zig").watch;
const preview = @import("preview.zig");
const Entry = preview.IndexEntry;

const Folder = struct {
    /// Owned; also its key in `folders`.
    path: [:0]u8,
    depth: usize,
    /// Null if it is not watched, and so is listed for every search.
    id: ?watch.Id = null,
    /// Its entries may be out of date.
    dirty: bool = true,
    /// Each owns its `path`, of which `name` is the end.
    entries: std.ArrayList(Entry) = .empty,
};

pub const LiveIndex = struct {
    allocator: Allocator,
    io: std.Io,
    watcher: watch.FolderWatcher,
    roots: [][]u8,
    max_depth: usize,
    folders: std.StringArrayHashMapUnmanaged(*Folder) = .empty,
    by_id: std.AutoHashMapUnmanaged(watch.Id, *Folder) = .empty,
    /// The entries of all folders, borrowed from them, for searching.
    all: preview.Index,
    total: usize = 0,
    /// How many times a folder was listed, for tests.
    listings: usize = 0,

    /// Fails where folders cannot be watched.
    pub fn init(allocator: Allocator, io: std.Io, roots: []const []const u8, max_depth: usize) !*LiveIndex {
        const self = try allocator.create(LiveIndex);
        errdefer allocator.destroy(self);
        const watcher: watch.FolderWatcher = try .init();
        errdefer watcher.deinit();
        const own = try allocator.alloc([]u8, roots.len);
        errdefer allocator.free(own);
        var copied: usize = 0;
        errdefer for (own[0..copied]) |root| allocator.free(root);
        for (roots, own) |root, *copy| {
            copy.* = try allocator.dupe(u8, root);
            copied += 1;
        }
        self.* = .{ .allocator = allocator, .io = io, .watcher = watcher, .roots = own, .max_depth = max_depth, .all = .init(allocator) };
        return self;
    }

    pub fn deinit(self: *LiveIndex) void {
        self.clear();
        self.folders.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
        self.all.entries.deinit(self.allocator);
        self.watcher.deinit();
        for (self.roots) |root| self.allocator.free(root);
        self.allocator.free(self.roots);
        self.allocator.destroy(self);
    }

    pub fn covers(self: *const LiveIndex, roots: []const []const u8, max_depth: usize) bool {
        if (self.max_depth != max_depth or self.roots.len != roots.len) return false;
        for (self.roots, roots) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }

    /// The best matches, with their current size and time. They last until the next search,
    /// except the slice, which is the caller's.
    pub fn search(self: *LiveIndex, allocator: Allocator, query: []const u8, limit: usize) ![]Entry {
        try self.update();
        const found = try self.all.search(allocator, query, limit);
        defer allocator.free(found);
        const out = try allocator.dupe(Entry, found);
        for (out) |*entry| {
            const stat = std.Io.Dir.cwd().statFile(self.io, entry.path, .{}) catch continue;
            if (entry.kind != .directory) entry.size = stat.size;
            entry.mtime_ms = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms));
        }
        return out;
    }

    fn update(self: *LiveIndex) !void {
        // Taken before listing, so a change made meanwhile is seen at the next search.
        self.watcher.drain(self, onEvent) catch self.clear();
        for (self.roots) |root| {
            if (!self.folders.contains(root)) try self.addFolder(root, 0);
        }
        for (self.folders.values()) |folder| {
            if (folder.id == null) folder.dirty = true;
        }

        var changed = false;
        // Listing adds folders at the end and removes others, so go round until none is left.
        var again = true;
        while (again) {
            again = false;
            var i: usize = 0;
            while (i < self.folders.count()) : (i += 1) {
                const folder = self.folders.values()[i];
                if (!folder.dirty) continue;
                try self.list(folder);
                again = true;
                changed = true;
            }
        }
        if (!changed) return;
        self.all.entries.clearRetainingCapacity();
        try self.all.entries.ensureTotalCapacity(self.allocator, self.total);
        for (self.folders.values()) |folder| self.all.entries.appendSliceAssumeCapacity(folder.entries.items);
    }

    fn onEvent(self: *LiveIndex, event: watch.Event) void {
        const folder = self.by_id.get(event.folder) orelse return;
        switch (event.what) {
            .changed => if (!preview.shouldSkip(event.name)) {
                folder.dirty = true;
            },
            // Another may be at its path by now, so nothing known about what is in it holds.
            .gone => {
                self.unwatch(folder);
                self.empty(folder);
                folder.dirty = true;
            },
        }
    }

    fn addFolder(self: *LiveIndex, path: []const u8, depth: usize) !void {
        const folder = try self.allocator.create(Folder);
        errdefer self.allocator.destroy(folder);
        folder.* = .{ .path = try self.allocator.dupeSentinel(u8, path, 0), .depth = depth };
        errdefer self.allocator.free(folder.path);
        try self.folders.put(self.allocator, folder.path, folder);
    }

    /// Read what is in `folder`. Folders in it that are already known are kept as they are.
    fn list(self: *LiveIndex, folder: *Folder) !void {
        self.listings += 1;
        // Before listing, so that nothing is missed in between.
        if (folder.id == null) try self.watchFolder(folder);

        var old = folder.entries;
        folder.entries = .empty;
        self.total -= old.items.len;
        defer {
            for (old.items) |entry| self.allocator.free(entry.path);
            old.deinit(self.allocator);
        }
        // Still dirty if this fails halfway: the next search tries again.
        try self.readEntries(folder);

        var still: std.StringHashMapUnmanaged(void) = .empty;
        defer still.deinit(self.allocator);
        for (folder.entries.items) |entry| {
            if (entry.kind == .directory) try still.put(self.allocator, entry.path, {});
        }
        for (old.items) |entry| {
            if (entry.kind == .directory and !still.contains(entry.path)) self.removeFolder(entry.path);
        }
        if (folder.depth < self.max_depth) {
            for (folder.entries.items) |entry| {
                if (entry.kind == .directory and !self.folders.contains(entry.path)) try self.addFolder(entry.path, folder.depth + 1);
            }
        }
        folder.dirty = false;
    }

    fn readEntries(self: *LiveIndex, folder: *Folder) !void {
        var dir = std.Io.Dir.openDirAbsolute(self.io, folder.path, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |item| {
            if (self.total >= preview.max_index_entries) return;
            if (item.kind != .directory and item.kind != .file) continue;
            if (preview.shouldSkip(item.name)) continue;
            const path = try std.fs.path.join(self.allocator, &.{ folder.path, item.name });
            errdefer self.allocator.free(path);
            try folder.entries.append(self.allocator, .{
                .path = path,
                .name = path[path.len - item.name.len ..],
                .size = 0,
                .mtime_ms = 0,
                .kind = if (item.kind == .directory) .directory else preview.classify(path).kind,
            });
            self.total += 1;
        }
    }

    fn watchFolder(self: *LiveIndex, folder: *Folder) !void {
        try self.by_id.ensureUnusedCapacity(self.allocator, 1);
        const id = self.watcher.add(folder.path) orelse return;
        const slot = self.by_id.getOrPutAssumeCapacity(id);
        // It was moved here and is still known at its old path, which has it no more.
        if (slot.found_existing) {
            slot.value_ptr.*.id = null;
            slot.value_ptr.*.dirty = true;
        }
        slot.value_ptr.* = folder;
        folder.id = id;
    }

    fn unwatch(self: *LiveIndex, folder: *Folder) void {
        const id = folder.id orelse return;
        folder.id = null;
        _ = self.by_id.remove(id);
        self.watcher.remove(id);
    }

    /// Forget everything in `folder`, and the folders below it.
    fn empty(self: *LiveIndex, folder: *Folder) void {
        var entries = folder.entries;
        folder.entries = .empty;
        self.total -= entries.items.len;
        for (entries.items) |entry| {
            if (entry.kind == .directory) self.removeFolder(entry.path);
            self.allocator.free(entry.path);
        }
        entries.deinit(self.allocator);
    }

    fn removeFolder(self: *LiveIndex, path: []const u8) void {
        const folder = (self.folders.fetchSwapRemove(path) orelse return).value;
        self.unwatch(folder);
        self.empty(folder);
        self.allocator.free(folder.path);
        self.allocator.destroy(folder);
    }

    fn clear(self: *LiveIndex) void {
        while (self.folders.count() > 0) self.removeFolder(self.folders.keys()[0]);
    }
};
