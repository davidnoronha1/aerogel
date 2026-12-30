const std = @import("std");
const LiveIndex = @import("../../src-zig/files/live_index.zig").LiveIndex;

const alloc = std.testing.allocator;
const io = std.testing.io;

const Env = struct {
    tmp: std.testing.TmpDir,
    index: *LiveIndex,

    fn init() !Env {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "root/sub/deep");
        const root = try tmp.dir.realPathFileAlloc(io, "root", alloc);
        defer alloc.free(root);
        const index = LiveIndex.init(alloc, io, &.{root}, 8) catch |err| return if (err == error.Unsupported) error.SkipZigTest else err;
        return .{ .tmp = tmp, .index = index };
    }

    fn deinit(self: *Env) void {
        self.index.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Env, path: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    }

    /// That what ends in each of `paths`, and nothing else, is found for "zzq".
    fn expect(self: *Env, paths: []const []const u8) !void {
        const hits = try self.index.search(alloc, "zzq", 50);
        defer alloc.free(hits);
        for (paths) |path| {
            for (hits) |hit| {
                if (std.mem.endsWith(u8, hit.path, path)) break;
            } else {
                std.debug.print("not found: {s}\n", .{path});
                return error.TestUnexpectedResult;
            }
        }
        // The search also matches letters spread over the path, such as the random folder's.
        var named: usize = 0;
        for (hits) |hit| named += @intFromBool(std.mem.startsWith(u8, hit.name, "zzq"));
        try std.testing.expectEqual(paths.len, named);
    }
};

test "live index: follows files made, deleted and renamed" {
    var env: Env = try .init();
    defer env.deinit();
    try env.expect(&.{});
    try env.write("root/sub/deep/zzq1");
    try env.expect(&.{"deep/zzq1"});
    try env.tmp.dir.rename("root/sub/deep/zzq1", env.tmp.dir, "root/zzq2", io);
    try env.expect(&.{"root/zzq2"});
    try env.tmp.dir.deleteFile(io, "root/zzq2");
    try env.expect(&.{});
}

test "live index: lists only folders in which names changed" {
    var env: Env = try .init();
    defer env.deinit();
    try env.write("root/zzq1");
    try env.expect(&.{"root/zzq1"});
    const before = env.index.listings;
    try env.expect(&.{"root/zzq1"});
    // Contents and hidden names do not matter to it.
    try env.write("root/zzq1");
    try env.write("root/.zzq-hidden");
    try env.expect(&.{"root/zzq1"});
    try std.testing.expectEqual(before, env.index.listings);
    try env.write("root/sub/zzq2");
    try env.expect(&.{ "root/zzq1", "sub/zzq2" });
    try std.testing.expectEqual(before + 1, env.index.listings);
}

test "live index: follows folders made, moved, replaced and deleted" {
    var env: Env = try .init();
    defer env.deinit();
    try env.expect(&.{});
    try env.tmp.dir.createDirPath(io, "root/new/a/b");
    try env.write("root/new/a/b/zzq1");
    try env.expect(&.{"new/a/b/zzq1"});
    // Moved, and still followed at its new place, also below the folder that moved.
    try env.tmp.dir.rename("root/new", env.tmp.dir, "root/sub/moved", io);
    try env.expect(&.{"sub/moved/a/b/zzq1"});
    try env.write("root/sub/moved/a/b/zzq2");
    try env.expect(&.{ "sub/moved/a/b/zzq1", "sub/moved/a/b/zzq2" });
    // Two folders trade names between searches.
    try env.tmp.dir.createDirPath(io, "root/other/a");
    try env.write("root/other/a/zzq3");
    try env.expect(&.{ "moved/a/b/zzq1", "moved/a/b/zzq2", "other/a/zzq3" });
    try env.tmp.dir.rename("root/other", env.tmp.dir, "root/temporary", io);
    try env.tmp.dir.rename("root/sub/moved", env.tmp.dir, "root/other", io);
    try env.tmp.dir.rename("root/temporary", env.tmp.dir, "root/sub/moved", io);
    try env.expect(&.{ "other/a/b/zzq1", "other/a/b/zzq2", "moved/a/zzq3" });
    try env.write("root/sub/moved/a/zzq4");
    try env.expect(&.{ "other/a/b/zzq1", "other/a/b/zzq2", "moved/a/zzq3", "moved/a/zzq4" });
    // Moved out of the root, then deleted.
    try env.tmp.dir.rename("root/other", env.tmp.dir, "outside", io);
    try env.expect(&.{ "moved/a/zzq3", "moved/a/zzq4" });
    try env.tmp.dir.deleteTree(io, "root/sub");
    try env.expect(&.{});
    // The root itself.
    try env.tmp.dir.deleteTree(io, "root");
    try env.expect(&.{});
    try env.tmp.dir.createDirPath(io, "root");
    try env.write("root/zzq5");
    try env.expect(&.{"root/zzq5"});
}
