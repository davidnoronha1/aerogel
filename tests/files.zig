//! Unit tests for the shared `native-files` core (classify, skip rules,
//! indexing/search, pure-Zig ZIP central-directory parsing, Office extraction,
//! and previews).

const std = @import("std");
const core = @import("../src-zig/files/preview.zig");
const index_cache_mod = @import("../src-zig/files/index_cache.zig");

const alloc = std.testing.allocator;
const io = std.testing.io;

/// Build a tiny valid ZIP archive with stored (method 0) entries in memory.
fn buildStoredZip(allocator: std.mem.Allocator, files: []const struct { name: []const u8, data: []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var offsets = try allocator.alloc(u32, files.len);
    defer allocator.free(offsets);

    // Local file headers + file data
    for (files, 0..) |f, i| {
        offsets[i] = @intCast(out.items.len);
        var lfh: [30]u8 = @splat(0);
        std.mem.writeInt(u32, lfh[0..4], 0x04034b50, .little);
        std.mem.writeInt(u16, lfh[4..6], 20, .little);
        std.mem.writeInt(u16, lfh[8..10], 0, .little); // stored
        std.mem.writeInt(u32, lfh[18..22], @intCast(f.data.len), .little);
        std.mem.writeInt(u32, lfh[22..26], @intCast(f.data.len), .little);
        std.mem.writeInt(u16, lfh[26..28], @intCast(f.name.len), .little);
        try out.appendSlice(allocator, &lfh);
        try out.appendSlice(allocator, f.name);
        try out.appendSlice(allocator, f.data);
    }

    const cd_off: u32 = @intCast(out.items.len);
    for (files, 0..) |f, i| {
        var cdh: [46]u8 = @splat(0);
        std.mem.writeInt(u32, cdh[0..4], 0x02014b50, .little);
        std.mem.writeInt(u16, cdh[4..6], 20, .little);
        std.mem.writeInt(u16, cdh[6..8], 20, .little);
        std.mem.writeInt(u16, cdh[10..12], 0, .little);
        std.mem.writeInt(u32, cdh[20..24], @intCast(f.data.len), .little);
        std.mem.writeInt(u32, cdh[24..28], @intCast(f.data.len), .little);
        std.mem.writeInt(u16, cdh[28..30], @intCast(f.name.len), .little);
        std.mem.writeInt(u32, cdh[42..46], offsets[i], .little);
        try out.appendSlice(allocator, &cdh);
        try out.appendSlice(allocator, f.name);
    }
    const cd_size: u32 = @intCast(out.items.len - cd_off);

    var eocd: [22]u8 = @splat(0);
    std.mem.writeInt(u32, eocd[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, eocd[8..10], @intCast(files.len), .little);
    std.mem.writeInt(u16, eocd[10..12], @intCast(files.len), .little);
    std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
    std.mem.writeInt(u32, eocd[16..20], cd_off, .little);
    try out.appendSlice(allocator, &eocd);

    return out.toOwnedSlice(allocator);
}

test "files: classify kinds and languages" {
    try std.testing.expectEqual(core.Kind.text, core.classify("/a/notes.txt").kind);
    try std.testing.expectEqual(core.Kind.code, core.classify("/a/main.zig").kind);
    try std.testing.expectEqualStrings("zig", core.classify("/a/main.zig").language);
    try std.testing.expectEqualStrings("python", core.classify("/a/script.PY").language);
    try std.testing.expectEqual(core.Kind.image, core.classify("/a/pic.png").kind);
    try std.testing.expectEqual(core.Kind.audio, core.classify("/a/song.mp3").kind);
    try std.testing.expectEqual(core.Kind.audio, core.classify("/a/track.flac").kind);
    try std.testing.expectEqual(core.Kind.audio, core.classify("/a/voice.opus").kind);
    try std.testing.expectEqual(core.Kind.video, core.classify("/a/clip.mp4").kind);
    try std.testing.expectEqual(core.Kind.pdf, core.classify("/a/doc.pdf").kind);
    try std.testing.expectEqual(core.Kind.office, core.classify("/a/report.docx").kind);
    try std.testing.expectEqual(core.Kind.office, core.classify("/a/sheet.xlsx").kind);
    try std.testing.expectEqual(core.Kind.office, core.classify("/a/deck.pptx").kind);
    try std.testing.expectEqual(core.Kind.archive, core.classify("/a/bundle.zip").kind);
    try std.testing.expectEqual(core.Kind.binary, core.classify("/a/blob.dat").kind);
    try std.testing.expectEqual(core.Kind.binary, core.classify("/a/.gitignore").kind);
    try std.testing.expectEqual(core.Kind.text, core.classify("/a/Makefile").kind);
}

test "files: ZIP parsing and docx/xlsx/pptx text extraction" {
    const docx = try buildStoredZip(alloc, &.{
        .{ .name = "word/document.xml", .data = "<w:document><w:p><w:r><w:t>Hello &amp; world</w:t></w:r></w:p><w:p><w:r><w:t>Line 2</w:t></w:r></w:p></w:document>" },
        .{ .name = "word/media/image1.png", .data = "PNG" },
    });
    defer alloc.free(docx);

    const docx_txt = try core.extractOfficeText(alloc, docx, "docx");
    defer alloc.free(docx_txt);
    try std.testing.expect(std.mem.indexOf(u8, docx_txt, "Hello & world") != null);
    try std.testing.expect(std.mem.indexOf(u8, docx_txt, "Line 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, docx_txt, "word/media/image1.png") != null);

    const xlsx = try buildStoredZip(alloc, &.{
        .{ .name = "xl/sharedStrings.xml", .data = "<sst><si><t>Revenue</t></si><si><t>Quarter</t></si></sst>" },
        .{ .name = "xl/worksheets/sheet1.xml", .data = "<worksheet><sheetData><row><c><v>42</v></c><c><v>99</v></c></row></sheetData></worksheet>" },
    });
    defer alloc.free(xlsx);

    const xlsx_txt = try core.extractOfficeText(alloc, xlsx, "xlsx");
    defer alloc.free(xlsx_txt);
    try std.testing.expect(std.mem.indexOf(u8, xlsx_txt, "Revenue") != null);
    try std.testing.expect(std.mem.indexOf(u8, xlsx_txt, "42") != null);

    const pptx = try buildStoredZip(alloc, &.{
        .{ .name = "ppt/slides/slide1.xml", .data = "<p:sld><a:p><a:r><a:t>Title Slide</a:t></a:r></a:p></p:sld>" },
        .{ .name = "ppt/media/logo.png", .data = "PNG" },
    });
    defer alloc.free(pptx);

    const pptx_txt = try core.extractOfficeText(alloc, pptx, "pptx");
    defer alloc.free(pptx_txt);
    try std.testing.expect(std.mem.indexOf(u8, pptx_txt, "Title Slide") != null);
    try std.testing.expect(std.mem.indexOf(u8, pptx_txt, "ppt/media/logo.png") != null);
}

test "files: index walk skips hidden/node_modules and searches by basename" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/report.pdf", .data = "%PDF" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/pkg/index.js", .data = "export {}" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);

    var idx = core.Index.init(alloc);
    defer idx.deinit();
    idx.walkRoots(io, &.{root}, 4);

    try std.testing.expectEqual(@as(usize, 2), idx.entries.items.len);
    const dir_hits = try idx.search(alloc, "docs", 10);
    defer alloc.free(dir_hits);
    try std.testing.expect(dir_hits.len >= 1);
    try std.testing.expectEqualStrings("docs", dir_hits[0].name);
    try std.testing.expectEqual(core.Kind.directory, dir_hits[0].kind);

    const hits = try idx.search(alloc, "report", 10);
    defer alloc.free(hits);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("report.pdf", hits[0].name);

    const fuzzy = try idx.search(alloc, "rprt", 10);
    defer alloc.free(fuzzy);
    try std.testing.expect(fuzzy.len >= 1);
    try std.testing.expectEqualStrings("report.pdf", fuzzy[0].name);
}

test "files: hexdump formats binary bytes" {
    const dump = try core.hexdump(alloc, "ABC\x00\x01", 16);
    defer alloc.free(dump);
    try std.testing.expect(std.mem.indexOf(u8, dump, "41 42 43 00 01") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "|ABC..|") != null);
}

test "files: IndexCache caches in memory, persists to SQLite, and refreshes on demand" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/alpha.txt", .data = "a" });

    const root = try tmp.dir.realPathFileAlloc(io, "docs", alloc);
    defer alloc.free(root);
    const db_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(db_dir);
    const db_path = try std.fs.path.join(alloc, &.{ db_dir, "cache", "file-index.sqlite" });
    defer alloc.free(db_path);

    // First instance: cold walk + persist to SQLite.
    {
        var cache = try index_cache_mod.IndexCache.init(alloc, io, db_path);
        defer cache.deinit();
        try std.testing.expect(cache.hasSqlite());

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const hits1 = try cache.search(arena.allocator(), &.{root}, 4, "alpha", 10, false);
        try std.testing.expectEqual(@as(usize, 1), hits1.len);
        try std.testing.expectEqualStrings("alpha.txt", hits1[0].name);

        // Add zzzz_beta_999.txt on disk; cached search must NOT re-walk yet.
        try tmp.dir.writeFile(io, .{ .sub_path = "docs/zzzz_beta_999.txt", .data = "b" });
        const hits_cached = try cache.search(arena.allocator(), &.{root}, 4, "zzzz_beta_999", 10, false);
        try std.testing.expectEqual(@as(usize, 0), hits_cached.len);

        // Forced refresh must pick up zzzz_beta_999.txt and update SQLite.
        const hits_refreshed = try cache.search(arena.allocator(), &.{root}, 4, "zzzz_beta_999", 10, true);
        try std.testing.expectEqual(@as(usize, 1), hits_refreshed.len);
        try std.testing.expectEqualStrings("zzzz_beta_999.txt", hits_refreshed[0].name);
    }

    // Remove the file from disk before opening a fresh cache instance so a hit proves SQLite persistence.
    try tmp.dir.deleteFile(io, "docs/zzzz_beta_999.txt");
    {
        var cache2 = try index_cache_mod.IndexCache.init(alloc, io, db_path);
        defer cache2.deinit();

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const persisted = try cache2.search(arena.allocator(), &.{root}, 4, "zzzz_beta_999", 10, false);
        try std.testing.expectEqual(@as(usize, 1), persisted.len);
        try std.testing.expectEqualStrings("zzzz_beta_999.txt", persisted[0].name);
    }
}

test "files: a search on a stale IndexCache sees created and deleted files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/zzzz_old_999.txt", .data = "a" });
    const root = try tmp.dir.realPathFileAlloc(io, "docs", alloc);
    defer alloc.free(root);

    var cache = try index_cache_mod.IndexCache.init(alloc, io, null);
    defer cache.deinit();
    cache.inner.ttl_ms = -1; // always stale

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 1), (try cache.search(a, &.{root}, 4, "zzzz_old_999", 10, false)).len);

    try tmp.dir.deleteFile(io, "docs/zzzz_old_999.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/zzzz_new_999.txt", .data = "b" });
    try std.testing.expectEqual(@as(usize, 1), (try cache.search(a, &.{root}, 4, "zzzz_new_999", 10, false)).len);
    try std.testing.expectEqual(@as(usize, 0), (try cache.search(a, &.{root}, 4, "zzzz_old_999", 10, false)).len);
}

test "files: several words match a name in any order and whatever is between them" {
    var idx = core.Index.init(alloc);
    defer idx.deinit();
    try idx.addFile("/h/my-yearly-report.pdf", 1, 0);
    try idx.addFile("/h/my.txt", 1, 0);
    for ([_][]const u8{ "my report", "report my" }) |query| {
        const hits = try idx.search(alloc, query, 10);
        defer alloc.free(hits);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqualStrings("my-yearly-report.pdf", hits[0].name);
    }
}
