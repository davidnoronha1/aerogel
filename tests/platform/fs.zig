//! Cross-backend tests: run the native backend and the generic POSIX
//! fallbacks side by side on the host OS and check they agree.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../../src-zig/platform/fs.zig");
const handle = @import("../../src-zig/platform/handle.zig");
const process = @import("../../src-zig/platform/process.zig");

const skip_non_posix = builtin.os.tag == .windows;

fn tmpPath(buf: []u8, dir_abs: []const u8, name: []const u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir_abs, name }, 0);
}

fn writePatternFile(io: std.Io, dir: std.Io.Dir, name: []const u8, len: usize) !void {
    const alloc = std.testing.allocator;
    const data = try alloc.alloc(u8, len);
    defer alloc.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}

/// Drain everything `send` produces for [offset, offset+len) through a pipe.
fn collectSlices(
    comptime sendFn: anytype,
    in: fs.Fd,
    offset: u64,
    len: usize,
    out: *std.ArrayList(u8),
) !void {
    const alloc = std.testing.allocator;
    const p = try handle.pipe();
    defer handle.close(p[0]);
    defer handle.close(p[1]);
    handle.setNonBlocking(p[0]);
    handle.setNonBlocking(p[1]);
    var scratch: [4096]u8 = undefined; // small, to force many slices
    var off = offset;
    var remaining = len;
    var rbuf: [65536]u8 = undefined;
    while (remaining > 0) {
        const n = sendFn(p[1], in, off, remaining, &scratch) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return err,
        };
        off += n;
        remaining -= n;
        while (true) {
            const r = handle.read(p[0], &rbuf) catch break;
            if (r == 0) break;
            try out.appendSlice(alloc, rbuf[0..r]);
        }
    }
}

test "fs: sendFileSlice native and pread+write fallback produce identical bytes" {
    if (skip_non_posix) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);

    const size: usize = 1024 * 1024 + 777;
    try writePatternFile(io, tmp.dir, "data.bin", size);
    var pbuf: fs.PathBuf = undefined;
    const path = try tmpPath(&pbuf, dir_abs, "data.bin");
    const fd = try fs.openReadNoFollow(path.ptr);
    defer fs.close(fd);

    const ranges = [_][2]usize{ .{ 0, size }, .{ 12345, 200_000 }, .{ size - 10, 10 }, .{ 4095, 1 } };
    for (ranges) |r| {
        var native: std.ArrayList(u8) = .empty;
        defer native.deinit(alloc);
        var generic: std.ArrayList(u8) = .empty;
        defer generic.deinit(alloc);
        try collectSlices(fs.sendFileSlice, fd, r[0], r[1], &native);
        try collectSlices(fs.backends.posix.sendFileSliceGeneric, fd, r[0], r[1], &generic);
        try std.testing.expectEqual(r[1], native.items.len);
        try std.testing.expectEqualSlices(u8, native.items, generic.items);

        const expect = try alloc.alloc(u8, r[1]);
        defer alloc.free(expect);
        try std.testing.expectEqual(r[1], try fs.preadAll(fd, expect, r[0]));
        try std.testing.expectEqualSlices(u8, expect, native.items);
    }

    // Past EOF: both report 0.
    var scratch: [64]u8 = undefined;
    const p = try handle.pipe();
    defer handle.close(p[0]);
    defer handle.close(p[1]);
    try std.testing.expectEqual(@as(usize, 0), try fs.sendFileSlice(p[1], fd, size, 10, &scratch));
    try std.testing.expectEqual(@as(usize, 0), try fs.backends.posix.sendFileSliceGeneric(p[1], fd, size, 10, &scratch));
}

test "fs: copyRange native and generic fallback agree" {
    if (skip_non_posix) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    try writePatternFile(io, tmp.dir, "src.bin", 300_000);

    var b1: fs.PathBuf = undefined;
    var b2: fs.PathBuf = undefined;
    var b3: fs.PathBuf = undefined;
    const src_p = try tmpPath(&b1, dir_abs, "src.bin");
    const d1_p = try tmpPath(&b2, dir_abs, "d1.bin");
    const d2_p = try tmpPath(&b3, dir_abs, "d2.bin");

    const src = try fs.openReadNoFollow(src_p.ptr);
    defer fs.close(src);
    const d1 = try fs.createExclusive(d1_p.ptr, 0o600);
    const d2 = try fs.createExclusive(d2_p.ptr, 0o600);
    var scratch: [8192]u8 = undefined;
    try fs.writeAll(d1, "HDR");
    try fs.writeAll(d2, "HDR");
    try fs.copyRange(src, 1000, d1, 250_000, &scratch);
    try fs.backends.posix.copyRangeGeneric(src, 1000, d2, 250_000, &scratch);
    fs.close(d1);
    fs.close(d2);

    const a = try tmp.dir.readFileAlloc(io, "d1.bin", alloc, .unlimited);
    defer alloc.free(a);
    const b = try tmp.dir.readFileAlloc(io, "d2.bin", alloc, .unlimited);
    defer alloc.free(b);
    try std.testing.expectEqual(@as(usize, 250_003), a.len);
    try std.testing.expectEqualSlices(u8, a, b);
    try std.testing.expectError(error.UnexpectedEof, fs.backends.posix.copyRangeGeneric(src, 300_000, d2, 100, &scratch));
}

test "fs: file identity is stable, distinguishes files, and changes on replace" {
    if (skip_non_posix) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "aaaa" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "bb" });

    var ba: fs.PathBuf = undefined;
    var bb: fs.PathBuf = undefined;
    var bt: fs.PathBuf = undefined;
    const a_p = try tmpPath(&ba, dir_abs, "a.txt");
    const b_p = try tmpPath(&bb, dir_abs, "b.txt");
    const t_p = try tmpPath(&bt, dir_abs, "a.txt.tmp");

    const fa = try fs.openReadNoFollow(a_p.ptr);
    const s1 = try fs.fstat(fa);
    const s2 = try fs.fstat(fa);
    fs.close(fa);
    try std.testing.expectEqual(fs.Kind.file, s1.kind);
    try std.testing.expectEqual(@as(u64, 4), s1.id.size);
    try std.testing.expectEqual(s1.id, s2.id);
    try std.testing.expectEqual(process.effectiveUserId(), s1.uid);

    const sb = try fs.stat(b_p.ptr);
    try std.testing.expect(sb.id.ino != s1.id.ino or sb.id.dev != s1.id.dev);

    // Atomic replace: write tmp, sync, rename over a.txt, sync dir.
    const tfd = try fs.createExclusive(t_p.ptr, 0o640);
    try std.testing.expectError(error.PathAlreadyExists, fs.createExclusive(t_p.ptr, 0o640));
    try fs.writeAll(tfd, "replaced!");
    try fs.fchmod(tfd, 0o640);
    try fs.syncFile(tfd);
    fs.close(tfd);
    var dir_z_buf: fs.PathBuf = undefined;
    const dir_z = try std.fmt.bufPrintSentinel(&dir_z_buf, "{s}", .{dir_abs}, 0);
    try fs.atomicReplace(t_p.ptr, a_p.ptr);
    fs.syncDir(dir_z.ptr);

    const s3 = try fs.stat(a_p.ptr);
    try std.testing.expect(s3.id.ino != s1.id.ino);
    try std.testing.expectEqual(@as(u64, 9), s3.id.size);
    try std.testing.expectEqual(@as(u32, 0o640), s3.mode);
    const content = try tmp.dir.readFileAlloc(io, "a.txt", alloc, .limited(64));
    defer alloc.free(content);
    try std.testing.expectEqualStrings("replaced!", content);
    try std.testing.expectError(error.FileNotFound, fs.openReadNoFollow(t_p.ptr));
}

test "fs: no-follow open and canonicalize" {
    if (skip_non_posix) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "x" });
    var br: fs.PathBuf = undefined;
    var bl: fs.PathBuf = undefined;
    const real_p = try tmpPath(&br, dir_abs, "real.txt");
    const link_p = try tmpPath(&bl, dir_abs, "link.txt");
    try fs.symlink(real_p.ptr, link_p.ptr);
    try std.testing.expectError(error.SymlinkRefused, fs.openReadNoFollow(link_p.ptr));
    var out: fs.PathBuf = undefined;
    const canon = try fs.canonicalize(link_p.ptr, &out);
    try std.testing.expectEqualStrings(real_p, canon);
    try std.testing.expect(fs.isWritable(real_p.ptr));
}

test "fs: ensurePrivateDir rejects symlinks and enforces 0700" {
    if (skip_non_posix) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);

    var b1: fs.PathBuf = undefined;
    var b2: fs.PathBuf = undefined;
    var b3: fs.PathBuf = undefined;
    const real_dir = try tmpPath(&b1, dir_abs, "priv");
    const link_path = try tmpPath(&b2, dir_abs, "priv-link");
    const file_path = try tmpPath(&b3, dir_abs, "priv-file");

    try fs.ensurePrivateDir(alloc, io, real_dir);
    // Re-running on an existing owned dir succeeds; a loose mode is fixed.
    try std.Io.Dir.cwd().setFilePermissions(io, real_dir, .fromMode(0o755), .{});
    try fs.ensurePrivateDir(alloc, io, real_dir);
    try std.testing.expectEqual(@as(u32, 0o700), (try fs.stat(real_dir.ptr)).mode & 0o777);

    try fs.symlink(real_dir.ptr, link_path.ptr);
    try std.testing.expectError(error.RuntimeDirNotDirectory, fs.ensurePrivateDir(alloc, io, link_path));

    try tmp.dir.writeFile(io, .{ .sub_path = "priv-file", .data = "" });
    try std.testing.expectError(error.RuntimeDirNotDirectory, fs.ensurePrivateDir(alloc, io, file_path));
}
