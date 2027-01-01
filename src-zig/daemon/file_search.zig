//! `files.search`: file name search for the apps that have their windows here. The daemon
//! outlives them, so it can keep an index and follow changes instead of each app walking
//! the disk. Runs on the loop's worker, because the first search walks the roots.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const protocol = @import("protocol.zig");
const message = @import("../protocol/message.zig");
const Tasks = @import("../server/tasks.zig").Tasks;
const LiveIndex = @import("../files/live_index.zig").LiveIndex;

/// The longest unused one goes when there would be more.
const max_indexes = 4;

pub const FileSearch = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Most recently used last. Only the worker touches them.
    indexes: std.ArrayList(*LiveIndex) = .empty,

    const Call = struct {
        fd: platform.Handle,
        id: ?u32,
        line: []const u8,
    };

    /// After the worker has stopped.
    pub fn deinit(self: *FileSearch) void {
        for (self.indexes.items) |index| index.deinit();
        self.indexes.deinit(self.allocator);
    }

    /// Answer the request in `line` on the worker, which then closes the connection.
    pub fn start(self: *FileSearch, tasks: *Tasks, client: protocol.Client, line: []const u8) !void {
        try (try tasks.worker()).postWith(self, run, .{ .fd = client.fd, .id = client.id, .line = line });
    }

    fn run(self: *FileSearch, call: Call) void {
        defer platform.handle.close(call.fd);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const reply = if (self.search(a, call.line)) |found|
            protocol.encodeLine(a, .{ .id = call.id, .result = .{ .found = found } })
        else |err|
            protocol.encodeLine(a, .{ .id = call.id, .@"error" = message.Error{ .code = "search_failed", .message = @errorName(err) } });
        platform.handle.writeAll(call.fd, reply catch return) catch {};
    }

    fn search(self: *FileSearch, a: std.mem.Allocator, line: []const u8) ![]const protocol.FoundFile {
        const params = (try protocol.parseRequest(a, line)).value().*;
        const roots = params.roots orelse return error.MissingRoots;
        for (roots) |root| if (!std.fs.path.isAbsolute(root)) return error.InvalidPath;
        const index = try self.indexFor(roots, @min(params.maxDepth orelse 6, 12));
        const hits = try index.search(a, params.query orelse "", params.limit orelse 50);
        const found = try a.alloc(protocol.FoundFile, hits.len);
        for (hits, found) |hit, *f| f.* = .{ .path = hit.path, .size = hit.size, .mtimeMs = hit.mtime_ms, .kind = hit.kind };
        return found;
    }

    fn indexFor(self: *FileSearch, roots: []const []const u8, max_depth: usize) !*LiveIndex {
        try self.indexes.ensureTotalCapacity(self.allocator, max_indexes + 1);
        for (self.indexes.items, 0..) |index, i| {
            if (!index.covers(roots, max_depth)) continue;
            self.indexes.appendAssumeCapacity(self.indexes.orderedRemove(i));
            return index;
        }
        const index: *LiveIndex = try .init(self.allocator, self.io, roots, max_depth);
        self.indexes.appendAssumeCapacity(index);
        if (self.indexes.items.len > max_indexes) self.indexes.orderedRemove(0).deinit();
        return index;
    }
};
