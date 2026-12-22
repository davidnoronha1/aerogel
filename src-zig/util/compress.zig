const std = @import("std");

pub fn isCompressibleMime(mime: []const u8) bool {
    return std.mem.startsWith(u8, mime, "text/") or
        std.mem.indexOf(u8, mime, "json") != null or
        std.mem.indexOf(u8, mime, "javascript") != null or
        std.mem.indexOf(u8, mime, "svg") != null or
        std.mem.indexOf(u8, mime, "xml") != null or
        std.mem.indexOf(u8, mime, "wasm") != null;
}

pub fn compressGzipSlices(
    allocator: std.mem.Allocator,
    slices: []const []const u8,
    opts: std.compress.flate.Compress.Options,
) ![]u8 {
    var total_len: usize = 0;
    for (slices) |s| total_len += s.len;
    const init_cap = @min(@as(usize, 64 * 1024), @max(@as(usize, 1024), total_len / 2));
    var out_writer = try std.Io.Writer.Allocating.initCapacity(allocator, init_cap);
    defer out_writer.deinit();

    // Keep both the flate window and the ~224 KB Compress struct off the stack.
    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);
    const comp = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(comp);
    comp.* = try std.compress.flate.Compress.init(
        &out_writer.writer,
        window_buf,
        .gzip,
        opts,
    );

    for (slices) |s| {
        if (s.len > 0) try comp.writer.writeAll(s);
    }
    try comp.finish();

    return try out_writer.toOwnedSlice();
}

pub fn compressGzipWithOptions(
    allocator: std.mem.Allocator,
    input: []const u8,
    opts: std.compress.flate.Compress.Options,
) ![]u8 {
    const slices = [_][]const u8{input};
    return compressGzipSlices(allocator, &slices, opts);
}

pub fn compressGzip(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return compressGzipWithOptions(allocator, input, .best);
}

pub fn decompressGzip(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var in_reader: std.Io.Reader = .fixed(compressed);
    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);
    const decomp = try allocator.create(std.compress.flate.Decompress);
    defer allocator.destroy(decomp);
    decomp.* = std.compress.flate.Decompress.init(&in_reader, .gzip, window_buf);

    var out_writer: std.Io.Writer.Allocating = .init(allocator);
    defer out_writer.deinit();

    _ = try decomp.reader.streamRemaining(&out_writer.writer);
    return try out_writer.toOwnedSlice();
}

pub fn tryCompressGzipSlices(allocator: std.mem.Allocator, slices: []const []const u8) ?[]u8 {
    var total_len: usize = 0;
    for (slices) |s| total_len += s.len;
    if (total_len < 64) return null;
    const res = compressGzipSlices(allocator, slices, .best) catch return null;
    if (res.len >= total_len) {
        allocator.free(res);
        return null;
    }
    return res;
}

pub fn tryCompressGzip(allocator: std.mem.Allocator, input: []const u8) ?[]u8 {
    const slices = [_][]const u8{input};
    return tryCompressGzipSlices(allocator, &slices);
}
