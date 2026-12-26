const subject = @import("../../src-zig/files/builtin_fs.zig");
const std = @import("std");
const pfs = @import("../../src-zig/platform/platform.zig").fs;
const FileGrants = @import("../../src-zig/files/grants.zig").FileGrants;
const Root = subject.Root;
const isBuiltinName = subject.isBuiltinName;
const BuiltinFs = subject.BuiltinFs;

const TestEnv = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    /// Absolute path of the temp dir; `<root>/inside` is the configured root,
    /// `<root>/outside` holds secrets that must never be reachable.
    root: [:0]u8,
    files: *FileGrants,
    fs: *BuiltinFs,

    fn init(alloc: std.mem.Allocator, roots: []const Root) !TestEnv {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "inside");
        try tmp.dir.createDirPath(io, "outside");
        try tmp.dir.writeFile(io, .{ .sub_path = "inside/doc.txt", .data = "hello" });
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "SECRET" });
        const root: [:0]u8 = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        errdefer alloc.free(root);

        const files = try FileGrants.init(alloc, io);
        errdefer files.deinit();
        const fs = (try BuiltinFs.init(alloc, root, .{ .roots = roots }, files, null)).?;
        return .{ .alloc = alloc, .tmp = tmp, .root = root, .files = files, .fs = fs };
    }

    fn deinit(self: *TestEnv) void {
        self.fs.deinit();
        self.files.deinit();
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn path(self: *const TestEnv, rel: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.root, rel });
    }

    fn readFile(self: *const TestEnv, rel: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, rel, self.alloc, .limited(1 << 20));
    }

    /// Call a function with a JSON request built from a path.
    fn callPath(self: *TestEnv, name: []const u8, p: []const u8) ![]u8 {
        const req = try std.fmt.allocPrint(self.alloc, "{{\"path\":\"{s}\"}}", .{p});
        defer self.alloc.free(req);
        return self.fs.call(name, req, self.alloc);
    }

    fn callRel(self: *TestEnv, name: []const u8, rel: []const u8) ![]u8 {
        const p = try self.path(rel);
        defer self.alloc.free(p);
        return self.callPath(name, p);
    }

    fn symlink(self: *TestEnv, target_rel: []const u8, link_rel: []const u8) !void {
        const t = try self.path(target_rel);
        defer self.alloc.free(t);
        const l = try self.path(link_rel);
        defer self.alloc.free(l);
        const tz = try self.alloc.dupeSentinel(u8, t, 0);
        defer self.alloc.free(tz);
        const lz = try self.alloc.dupeSentinel(u8, l, 0);
        defer self.alloc.free(lz);
        try pfs.symlink(tz.ptr, lz.ptr);
    }

    /// Build a `fs_save_as` payload: u32 LE header length, JSON header, body.
    fn saveAsPayload(self: *TestEnv, p: []const u8, overwrite: bool, body: []const u8) ![]u8 {
        const header = try std.fmt.allocPrint(self.alloc, "{{\"path\":\"{s}\",\"overwrite\":{}}}", .{ p, overwrite });
        defer self.alloc.free(header);
        const out = try self.alloc.alloc(u8, 4 + header.len + body.len);
        std.mem.writeInt(u32, out[0..4], @intCast(header.len), .little);
        @memcpy(out[4 .. 4 + header.len], header);
        @memcpy(out[4 + header.len ..], body);
        return out;
    }
};

const rw_inside = [_]Root{.{ .path = "inside", .access = .read_write }};
const ro_inside = [_]Root{.{ .path = "inside", .access = .read }};

test "builtinFs: a leading ~ in a root expands to HOME, and needs HOME" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "docs", .default_dir);
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const files = try FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]Root{.{ .path = "~/docs", .access = .read_write }};
    const fs = (try BuiltinFs.init(alloc, "/", .{ .roots = &roots }, files, home)).?;
    defer fs.deinit();
    try std.testing.expect(std.mem.startsWith(u8, fs.roots[0].dir, home));
    try std.testing.expect(std.mem.endsWith(u8, fs.roots[0].dir, "/docs"));
    try std.testing.expectEqualStrings("~/docs", fs.roots[0].label);

    const home_root = [_]Root{.{ .path = "~" }};
    const fs2 = (try BuiltinFs.init(alloc, "/", .{ .roots = &home_root }, files, home)).?;
    defer fs2.deinit();
    try std.testing.expectEqualStrings(home, fs2.roots[0].dir);

    try std.testing.expectError(error.HomeUnset, BuiltinFs.init(alloc, "/", .{ .roots = &home_root }, files, null));
    // `~user` is not a home expansion; it is a plain relative path.
    const user_root = [_]Root{.{ .path = "~nobody" }};
    try std.testing.expectError(error.RootNotFound, BuiltinFs.init(alloc, "/", .{ .roots = &user_root }, files, home));
}

test "builtinFs: off unless configured" {
    const alloc = std.testing.allocator;
    var files_tmp = try FileGrants.init(alloc, std.testing.io);
    defer files_tmp.deinit();
    try std.testing.expect((try BuiltinFs.init(alloc, "/", .{}, files_tmp, null)) == null);
    try std.testing.expect(!isBuiltinName("not_a_builtin"));
    try std.testing.expect(isBuiltinName("fs_open"));
}

test "builtinFs: a root that is a file, or is missing, fails to start" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &ro_inside);
    defer env.deinit();
    const files2 = try FileGrants.init(alloc, std.testing.io);
    defer files2.deinit();
    const file_root = [_]Root{.{ .path = "inside/doc.txt" }};
    try std.testing.expectError(error.RootNotDirectory, BuiltinFs.init(alloc, env.root, .{ .roots = &file_root }, files2, null));
    const missing_root = [_]Root{.{ .path = "nope" }};
    try std.testing.expectError(error.RootNotFound, BuiltinFs.init(alloc, env.root, .{ .roots = &missing_root }, files2, null));
}

test "builtinFs: .., relative and NUL paths are refused before any OS call" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const escape = try env.path("inside/../outside/secret.txt");
    defer alloc.free(escape);
    try std.testing.expectError(error.PathEscapesRoot, env.callPath("fs_stat", escape));
    try std.testing.expectError(error.PathEscapesRoot, env.callPath("fs_open", escape));
    try std.testing.expectError(error.PathNotAbsolute, env.callPath("fs_open", "inside/doc.txt"));
    try std.testing.expectError(error.InvalidPath, env.callPath("fs_open", ""));
    try std.testing.expectError(error.InvalidJson, env.fs.call("fs_open", "not json", alloc));
}

test "builtinFs: absolute paths outside every root are refused" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const secret = try env.path("outside/secret.txt");
    defer alloc.free(secret);
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", secret));
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_stat", secret));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_list", "outside"));
    // A sibling whose name only shares the root's prefix is not inside it.
    const sibling = try env.path("insidesecret");
    defer alloc.free(sibling);
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "insidesecret", .data = "x" });
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", sibling));
}

test "builtinFs: symlinks pointing outside are refused, as a leaf and as a middle component" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.symlink("outside/secret.txt", "inside/leaf.txt");
    try env.symlink("outside", "inside/dirlink");
    const leaf = try env.path("inside/leaf.txt");
    defer alloc.free(leaf);
    const middle = try env.path("inside/dirlink/secret.txt");
    defer alloc.free(middle);
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", leaf));
    try std.testing.expectError(error.OutsideRoots, env.callPath("fs_open", middle));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_list", "inside/dirlink"));
    // Saving through the link must not reach the file it points at.
    const payload = try env.saveAsPayload(leaf, true, "PWNED");
    defer alloc.free(payload);
    // The link itself is refused (no-follow open), so nothing is written through it.
    try std.testing.expectError(error.SymlinkRefused, env.fs.call("fs_save_as", payload, alloc));
    const secret = try env.readFile("outside/secret.txt");
    defer alloc.free(secret);
    try std.testing.expectEqualStrings("SECRET", secret);
}

test "builtinFs: a symlink that stays inside the root works" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.symlink("inside/doc.txt", "inside/alias.txt");
    const alias = try env.path("inside/alias.txt");
    defer alloc.free(alias);
    const out = try env.callPath("fs_open", alias);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"token\":\"") != null);
}

test "builtinFs: a directory is not a regular file" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const dir = try env.path("inside");
    defer alloc.free(dir);
    try std.testing.expectError(error.NotRegularFile, env.callPath("fs_open", dir));
}

test "builtinFs: read-only root grants read only, and refuses saves" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &ro_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);
    const out = try env.callPath("fs_open", doc);
    defer alloc.free(out);
    const Parsed = struct { token: []const u8, write: bool };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.write);
    const entry = env.files.grants.get(parsed.value.token) orelse return error.TestUnexpectedResult;
    try std.testing.expect(entry.can_read and !entry.can_write);

    const target = try env.path("inside/new.txt");
    defer alloc.free(target);
    const payload = try env.saveAsPayload(target, false, "x");
    defer alloc.free(payload);
    try std.testing.expectError(error.ReadOnlyRoot, env.fs.call("fs_save_as", payload, alloc));
}

test "builtinFs: fs_save_as never overwrites unless asked, and writes atomically" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);

    const refuse = try env.saveAsPayload(doc, false, "replaced");
    defer alloc.free(refuse);
    try std.testing.expectError(error.PathAlreadyExists, env.fs.call("fs_save_as", refuse, alloc));
    const kept = try env.readFile("inside/doc.txt");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("hello", kept);

    const replace = try env.saveAsPayload(doc, true, "replaced");
    defer alloc.free(replace);
    const out = try env.fs.call("fs_save_as", replace, alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"size\":8") != null);
    const now = try env.readFile("inside/doc.txt");
    defer alloc.free(now);
    try std.testing.expectEqualStrings("replaced", now);

    // A new name works, and no temp file is left behind.
    const fresh = try env.path("inside/new.txt");
    defer alloc.free(fresh);
    const create = try env.saveAsPayload(fresh, false, "brand new");
    defer alloc.free(create);
    const out2 = try env.fs.call("fs_save_as", create, alloc);
    defer alloc.free(out2);
    const created = try env.readFile("inside/new.txt");
    defer alloc.free(created);
    try std.testing.expectEqualStrings("brand new", created);
    const listed = try env.callRel("fs_list", "inside");
    defer alloc.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "aerogel-tmp") == null);
}

test "builtinFs: fs_save_as refuses a parent outside the root and a bad header" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const escape = try env.path("outside/new.txt");
    defer alloc.free(escape);
    const payload = try env.saveAsPayload(escape, false, "x");
    defer alloc.free(payload);
    try std.testing.expectError(error.OutsideRoots, env.fs.call("fs_save_as", payload, alloc));
    const exists_outside = try env.readFile("outside/secret.txt");
    defer alloc.free(exists_outside);
    try std.testing.expectEqualStrings("SECRET", exists_outside);

    // Header length that runs past the payload.
    var bad = [_]u8{ 0xff, 0xff, 0x00, 0x00, '{', '}' };
    try std.testing.expectError(error.InvalidPayload, env.fs.call("fs_save_as", &bad, alloc));
    try std.testing.expectError(error.InvalidPayload, env.fs.call("fs_save_as", "ab", alloc));
}

test "builtinFs: fs_stat reports missing as not existing; fs_list is sorted" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const missing = try env.path("inside/absent.txt");
    defer alloc.free(missing);
    const s = try env.callPath("fs_stat", missing);
    defer alloc.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"exists\":false") != null);

    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside/b.txt", .data = "" });
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside/a.txt", .data = "" });
    const l = try env.callRel("fs_list", "inside");
    defer alloc.free(l);
    const a = std.mem.indexOf(u8, l, "a.txt") orelse return error.TestUnexpectedResult;
    const b = std.mem.indexOf(u8, l, "b.txt") orelse return error.TestUnexpectedResult;
    try std.testing.expect(a < b);
    try std.testing.expect(std.mem.indexOf(u8, l, "\"name\":\".\"") == null);
}

test "builtinFs: fs_revoke drops the grant, and a bad token is a no-op" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const doc = try env.path("inside/doc.txt");
    defer alloc.free(doc);
    const out = try env.callPath("fs_open", doc);
    defer alloc.free(out);
    const Parsed = struct { token: []const u8 };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const req = try std.fmt.allocPrint(alloc, "{{\"token\":\"{s}\"}}", .{parsed.value.token});
    defer alloc.free(req);
    const r1 = try env.fs.call("fs_revoke", req, alloc);
    defer alloc.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "\"ok\":true") != null);
    const r2 = try env.fs.call("fs_revoke", req, alloc);
    defer alloc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"ok\":false") != null);
    const r3 = try env.fs.call("fs_revoke", "{\"token\":\"../../etc\"}", alloc);
    defer alloc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "\"ok\":false") != null);
}

test "builtinFs: sandboxPaths lists read roots and only read-write roots as writable" {
    const alloc = std.testing.allocator;
    const both = [_]Root{
        .{ .path = "inside", .access = .read_write },
        .{ .path = "outside", .access = .read },
    };
    var env = try TestEnv.init(alloc, &both);
    defer env.deinit();
    const paths = try env.fs.sandboxPaths(alloc);
    defer alloc.free(paths.read);
    defer alloc.free(paths.write);
    try std.testing.expectEqual(@as(usize, 2), paths.read.len);
    try std.testing.expectEqual(@as(usize, 1), paths.write.len);
    try std.testing.expect(std.mem.endsWith(u8, paths.write[0], "inside"));
}

test "builtinFs: fs_list describes entries, without describing link targets outside the root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    try env.tmp.dir.createDirPath(std.testing.io, "inside/sub");
    try env.symlink("inside/doc.txt", "inside/in_link");
    try env.symlink("outside/secret.txt", "inside/out_link");

    const out = try env.callRel("fs_list", "inside");
    defer alloc.free(out);
    const Entry = struct { name: []const u8, kind: []const u8, size: u64 };
    const parsed = try std.json.parseFromSlice(struct { entries: []const Entry }, alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const want = [_]Entry{
        .{ .name = "doc.txt", .kind = "file", .size = 5 },
        .{ .name = "in_link", .kind = "file", .size = 5 },
        .{ .name = "out_link", .kind = "other", .size = 0 },
        .{ .name = "sub", .kind = "directory", .size = 0 },
    };
    try std.testing.expectEqual(want.len, parsed.value.entries.len);
    for (want, parsed.value.entries) |w, got| {
        try std.testing.expectEqualStrings(w.name, got.name);
        try std.testing.expectEqualStrings(w.kind, got.kind);
        // Directory and link sizes depend on the filesystem.
        if (std.mem.eql(u8, w.kind, "file")) try std.testing.expectEqual(w.size, got.size);
    }
}

test "builtinFs: fs_mkdir creates once, only inside a writable root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const made = try env.callRel("fs_mkdir", "inside/made");
    defer alloc.free(made);
    const stat = try env.callRel("fs_stat", "inside/made");
    defer alloc.free(stat);
    try std.testing.expect(std.mem.indexOf(u8, stat, "\"kind\":\"directory\"") != null);
    try std.testing.expectError(error.PathAlreadyExists, env.callRel("fs_mkdir", "inside/made"));
    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_mkdir", "outside/made"));

    var ro = try TestEnv.init(alloc, &ro_inside);
    defer ro.deinit();
    try std.testing.expectError(error.ReadOnlyRoot, ro.callRel("fs_mkdir", "inside/made"));
}

test "builtinFs: fs_search and fs_preview enforce configured roots" {
    const roots = [_]Root{.{ .path = "inside", .access = .read }};
    var env = try TestEnv.init(std.testing.allocator, &roots);
    defer env.deinit();

    const search_json = try env.fs.call("fs_search", "{\"query\":\"doc\"}", std.testing.allocator);
    defer std.testing.allocator.free(search_json);
    try std.testing.expect(std.mem.indexOf(u8, search_json, "doc.txt") != null);

    const dir_search = try env.fs.call("fs_search", "{\"query\":\"sub\"}", std.testing.allocator);
    defer std.testing.allocator.free(dir_search);
    if (std.mem.indexOf(u8, dir_search, "\"sub\"") != null) {
        try std.testing.expect(std.mem.indexOf(u8, dir_search, "\"kind\":\"directory\"") != null);
    }

    const preview_json = try env.callRel("fs_preview", "inside/doc.txt");
    defer std.testing.allocator.free(preview_json);
    try std.testing.expect(std.mem.indexOf(u8, preview_json, "\"kind\":\"text\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, preview_json, "\"token\":\"") != null);

    try std.testing.expectError(error.OutsideRoots, env.callRel("fs_preview", "outside/secret.txt"));
}

test "builtinFs: fs_roots reports HOME only when it is inside a root" {
    const alloc = std.testing.allocator;
    var env = try TestEnv.init(alloc, &rw_inside);
    defer env.deinit();
    const inside = try env.path("inside");
    defer alloc.free(inside);
    const outside = try env.path("outside");
    defer alloc.free(outside);
    for ([_][]const u8{ inside, outside }, [_][]const u8{ inside, "" }) |home, want| {
        const fs = (try BuiltinFs.init(alloc, env.root, .{ .roots = &rw_inside }, env.files, home)).?;
        defer fs.deinit();
        try std.testing.expectEqualStrings(want, fs.home);
    }
}
