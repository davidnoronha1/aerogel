const subject = @import("../../src-zig/files/grants.zig");
const std = @import("std");
const pfs = @import("../../src-zig/platform/platform.zig").fs;
const RangeResult = subject.RangeResult;
const parseRangeHeader = subject.parseRangeHeader;
const etagMatches = subject.etagMatches;
const ifRangeMatches = subject.ifRangeMatches;
const isValidToken = subject.isValidToken;
const openNoFollowRead = subject.openNoFollowRead;
const probeLaunchPath = subject.probeLaunchPath;
const hashPrefixSha256 = subject.hashPrefixSha256;
const FileGrants = subject.FileGrants;

test "files: parseRangeHeader covers standard, suffix, multi, and unsatisfiable" {
    try std.testing.expectEqual(RangeResult.full, parseRangeHeader("", 100));
    try std.testing.expectEqual(RangeResult.full, parseRangeHeader("items=0-5", 100));

    const r1 = parseRangeHeader("bytes=0-9", 100);
    try std.testing.expectEqual(@as(u64, 0), r1.partial.start);
    try std.testing.expectEqual(@as(u64, 9), r1.partial.end);

    const r2 = parseRangeHeader("bytes=50-", 100);
    try std.testing.expectEqual(@as(u64, 50), r2.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r2.partial.end);

    const r3 = parseRangeHeader("bytes=-16", 100);
    try std.testing.expectEqual(@as(u64, 84), r3.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r3.partial.end);

    const r4 = parseRangeHeader("bytes=-500", 100);
    try std.testing.expectEqual(@as(u64, 0), r4.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r4.partial.end);

    // Clamps end past EOF
    const r5 = parseRangeHeader("bytes=90-999", 100);
    try std.testing.expectEqual(@as(u64, 90), r5.partial.start);
    try std.testing.expectEqual(@as(u64, 99), r5.partial.end);

    // Multi-range picks first satisfiable range
    const r6 = parseRangeHeader("bytes=200-210, 5-8, 20-25", 100);
    try std.testing.expectEqual(@as(u64, 5), r6.partial.start);
    try std.testing.expectEqual(@as(u64, 8), r6.partial.end);

    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=100-110", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=50-40", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=-0", 100));
    try std.testing.expectEqual(RangeResult.unsatisfiable, parseRangeHeader("bytes=0-0", 0));
}

test "files: etagMatches and ifRangeMatches" {
    const tag = "1-2-a-100-500";
    try std.testing.expect(etagMatches("\"1-2-a-100-500\"", tag, true));
    try std.testing.expect(!etagMatches("W/\"1-2-a-100-500\"", tag, true));
    try std.testing.expect(etagMatches("W/\"1-2-a-100-500\"", tag, false));
    try std.testing.expect(etagMatches("\"other\", \"1-2-a-100-500\"", tag, true));
    try std.testing.expect(etagMatches("*", tag, true));
    try std.testing.expect(!etagMatches("\"other\"", tag, false));

    try std.testing.expect(ifRangeMatches("\"1-2-a-100-500\"", tag));
    try std.testing.expect(!ifRangeMatches("W/\"1-2-a-100-500\"", tag));
    try std.testing.expect(!ifRangeMatches("\"different\"", tag));
}

test "files: grant registry issues CSPRNG hex tokens, rejects symlinks, and revokes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.pdf", .data = "%PDF-1.4\nhello world\n" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.pdf" });
    defer alloc.free(file_abs);

    const reg = try FileGrants.init(alloc, io);
    defer reg.deinit();

    const t1 = try reg.grant(file_abs, .{ .read = true, .write = true });
    const t2 = try reg.grant(file_abs, .{ .read = true, .write = false });
    try std.testing.expect(isValidToken(&t1));
    try std.testing.expect(isValidToken(&t2));
    try std.testing.expect(!std.mem.eql(u8, &t1, &t2));
    try std.testing.expect(!isValidToken("../etc/passwd"));

    var snap = reg.snapshot(&t1).?;
    defer snap.deinit(alloc);
    try std.testing.expect(snap.can_read and snap.can_write);
    try std.testing.expectEqualStrings("application/pdf", snap.content_type);

    try std.testing.expect(reg.revoke(&t1));
    try std.testing.expect(reg.snapshot(&t1) == null);
    try std.testing.expect(!reg.revoke(&t1));
    var snap2 = reg.snapshot(&t2).?;
    defer snap2.deinit(alloc);

    // Replace file with a symlink -> openNoFollowRead must refuse it.
    const link_target = try std.fs.path.joinZ(alloc, &.{ dir_abs, "other.pdf" });
    defer alloc.free(link_target);
    try tmp.dir.writeFile(io, .{ .sub_path = "other.pdf", .data = "secret" });
    const file_z = try alloc.dupeSentinel(u8, file_abs, 0);
    defer alloc.free(file_z);
    pfs.unlink(file_z.ptr);
    try pfs.symlink(link_target.ptr, file_z.ptr);
    try std.testing.expectError(error.SymlinkRefused, openNoFollowRead(file_z.ptr));
}

test "files: scoped grants revoke per scope and revokeAll clears everything" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.pdf", .data = "scoped" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.pdf" });
    defer alloc.free(file_abs);

    const reg = try FileGrants.init(alloc, io);
    defer reg.deinit();

    const app_tok = try reg.grant(file_abs, .{ .read = true });
    const win1 = try reg.grantWithInfoScoped(file_abs, .{ .read = true }, 7);
    defer alloc.free(win1.path);
    const win2 = try reg.grantWithInfoScoped(file_abs, .{ .read = true }, 8);
    defer alloc.free(win2.path);
    try std.testing.expectEqual(@as(usize, 3), reg.grants.count());

    try std.testing.expectEqual(@as(usize, 1), reg.revokeScope(7));
    try std.testing.expect(reg.snapshot(&win1.token) == null);
    {
        var s = reg.snapshot(&win2.token) orelse return error.TestUnexpectedResult;
        defer s.deinit(alloc);
    }
    {
        var s = reg.snapshot(&app_tok) orelse return error.TestUnexpectedResult;
        defer s.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), reg.grants.count());

    // Scope 0 is the app-wide/default scope; revoking it is explicit.
    try std.testing.expectEqual(@as(usize, 0), reg.revokeScope(99));
    reg.revokeAll();
    try std.testing.expectEqual(@as(usize, 0), reg.grants.count());
}

test "files: probeLaunchPath resolves and validates client-readable files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);

    // Relative path (resolved against the process cwd via realpath).
    const rel = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(rel);
    const probe = try probeLaunchPath(alloc, rel);
    defer alloc.free(probe.path);
    try std.testing.expect(std.fs.path.isAbsolute(probe.path));
    try std.testing.expect(std.mem.endsWith(u8, probe.path, "doc.pdf"));
    try std.testing.expect(probe.can_write);

    try std.testing.expectError(error.NotRegularFile, probeLaunchPath(alloc, dir_abs));
    const missing = try std.fs.path.join(alloc, &.{ dir_abs, "missing.pdf" });
    defer alloc.free(missing);
    try std.testing.expectError(error.FileNotFound, probeLaunchPath(alloc, missing));

    // A symlink is resolved to its canonical target by realpath.
    const link_abs = try std.fs.path.join(alloc, &.{ dir_abs, "link.pdf" });
    defer alloc.free(link_abs);
    const target_z = try alloc.dupeSentinel(u8, rel, 0);
    defer alloc.free(target_z);
    const link_z = try alloc.dupeSentinel(u8, link_abs, 0);
    defer alloc.free(link_z);
    try pfs.symlink(target_z.ptr, link_z.ptr);
    const link_probe = try probeLaunchPath(alloc, link_abs);
    defer alloc.free(link_probe.path);
    try std.testing.expectEqualStrings(probe.path, link_probe.path);
}

test "files: prefix sha256 verification and prefix copy" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "0123456789abcdefTAIL";
    try tmp.dir.writeFile(io, .{ .sub_path = "src.bin", .data = content });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const src_path = try std.fs.path.joinZ(alloc, &.{ dir_abs, "src.bin" });
    defer alloc.free(src_path);
    const dst_path = try std.fs.path.joinZ(alloc, &.{ dir_abs, "dst.bin" });
    defer alloc.free(dst_path);

    const sfd = try openNoFollowRead(src_path.ptr);
    defer pfs.close(sfd);
    const scratch = try alloc.alloc(u8, 4096);
    defer alloc.free(scratch);

    const got_hex = try hashPrefixSha256(sfd, 16, scratch);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content[0..16], &expected, .{});
    const exp_hex = std.fmt.bytesToHex(expected, .lower);
    try std.testing.expectEqualStrings(&exp_hex, &got_hex);

    const dfd = try pfs.createExclusive(dst_path.ptr, 0o644);
    try pfs.copyRange(sfd, 0, dfd, 16, scratch);
    try pfs.writeAll(dfd, "NEW");
    pfs.close(dfd);

    const out = try tmp.dir.readFileAlloc(io, "dst.bin", alloc, .limited(1024));
    defer alloc.free(out);
    try std.testing.expectEqualStrings("0123456789abcdefNEW", out);
}
