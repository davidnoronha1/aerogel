const std = @import("std");
const sqlite = @import("../src-zig/util/sqlite.zig");
const cache_mod = @import("../src-zig/util/cache.zig");

const alloc = std.testing.allocator;
const io = std.testing.io;

test "sqlite: in-memory DB CRUD and transactions" {
    try std.testing.expect(sqlite.isAvailable());
    var db = sqlite.Db.openMemory().?;
    defer db.deinit();

    try std.testing.expect(db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT, raw BLOB);"));
    try std.testing.expect(db.beginImmediate());
    {
        var ins = db.prepare("INSERT INTO items (id, label, raw) VALUES (?1, ?2, ?3);").?;
        defer ins.finalize();
        try std.testing.expect(ins.bindInt64(1, 7));
        try std.testing.expect(ins.bindText(2, "hello"));
        try std.testing.expect(ins.bindBlob(3, &.{ 1, 2, 3, 4 }));
        try std.testing.expectEqual(sqlite.StepResult.done, ins.step());
    }
    try std.testing.expect(db.commit());

    var sel = db.prepare("SELECT id, label, raw FROM items WHERE id = ?1;").?;
    defer sel.finalize();
    try std.testing.expect(sel.bindInt64(1, 7));
    try std.testing.expectEqual(sqlite.StepResult.row, sel.step());
    try std.testing.expectEqual(@as(i64, 7), sel.columnInt64(0));
    try std.testing.expectEqualStrings("hello", sel.columnText(1).?);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, sel.columnBlob(2).?);
    try std.testing.expectEqual(sqlite.StepResult.done, sel.step());
}

test "cache: KvCache isolates namespaces and persists across restarts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const db_path = try std.fs.path.join(alloc, &.{ base, "shared.sqlite" });
    defer alloc.free(db_path);

    {
        var kv_a = try cache_mod.KvCache.init(alloc, io, .{ .db_path = db_path, .namespace = "app-a" });
        defer kv_a.deinit();
        var kv_b = try cache_mod.KvCache.init(alloc, io, .{ .db_path = db_path, .namespace = "app-b" });
        defer kv_b.deinit();

        try kv_a.put("k", "{\"n\":1}");
        try kv_b.put("k", "{\"n\":2}");
        kv_a.remove("missing");

        const got_a = (try kv_a.get(alloc, "k")).?;
        defer alloc.free(got_a.value);
        const got_b = (try kv_b.get(alloc, "k")).?;
        defer alloc.free(got_b.value);
        try std.testing.expectEqualStrings("{\"n\":1}", got_a.value);
        try std.testing.expectEqualStrings("{\"n\":2}", got_b.value);
        try std.testing.expect(!got_a.stale);
    }

    // Reopen fresh instance against the same SQLite file.
    {
        var kv_a2 = try cache_mod.KvCache.init(alloc, io, .{ .db_path = db_path, .namespace = "app-a" });
        defer kv_a2.deinit();
        const got = (try kv_a2.get(alloc, "k")).?;
        defer alloc.free(got.value);
        try std.testing.expectEqualStrings("{\"n\":1}", got.value);

        kv_a2.clear();
        try std.testing.expect((try kv_a2.get(alloc, "k")) == null);
    }
    // app-b namespace must be unaffected by clearing app-a.
    {
        var kv_b2 = try cache_mod.KvCache.init(alloc, io, .{ .db_path = db_path, .namespace = "app-b" });
        defer kv_b2.deinit();
        const got = (try kv_b2.get(alloc, "k")).?;
        defer alloc.free(got.value);
        try std.testing.expectEqualStrings("{\"n\":2}", got.value);
    }
}
