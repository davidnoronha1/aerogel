//! Small helpers for launchers and apps (`aerogel.utils`). Portable: only
//! `std` and the platform layer.

const std = @import("std");
const socket_mod = @import("net/socket.zig");

/// Whether `path` is an existing regular file (symlinks followed).
pub fn fileExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Whether `path` is an existing directory (symlinks followed).
pub fn dirExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// The canonical absolute form of `path`: symlinks resolved if it exists,
/// otherwise joined to the current directory and normalised. Caller owns it.
pub fn absolutePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator)) |real| {
        defer allocator.free(real);
        return allocator.dupe(u8, real);
    } else |_| {}
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(allocator, &.{path});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolve(allocator, &.{ cwd, path });
}

pub const AppDirOptions = struct {
    /// Environment variable that overrides the search.
    env: ?[]const u8 = null,
    /// Directories to try, relative to the executable's directory, in order.
    beside_exe: []const []const u8 = &.{},
    /// Tried last, relative to the current directory.
    fallback: ?[]const u8 = null,
    /// A file that marks the right directory.
    marker: []const u8 = "index.html",
};

/// Find an installed launcher's asset directory. Caller owns the result.
pub fn findAppDir(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, options: AppDirOptions) ![]u8 {
    if (options.env) |name| {
        if (environ.get(name)) |dir| {
            if (dir.len > 0 and dirExists(io, dir)) return absolutePath(allocator, io, dir);
        }
    }
    const exe_dir: ?[]u8 = std.process.executableDirPathAlloc(io, allocator) catch null;
    defer if (exe_dir) |d| allocator.free(d);
    if (exe_dir) |base| {
        for (options.beside_exe) |relative| {
            if (try markedDir(allocator, io, &.{ base, relative }, options.marker)) |dir| return dir;
        }
    }
    if (options.fallback) |fallback| {
        if (try markedDir(allocator, io, &.{fallback}, options.marker)) |dir| return dir;
    }
    return error.AppAssetsNotFound;
}

fn markedDir(allocator: std.mem.Allocator, io: std.Io, parts: []const []const u8, marker: []const u8) !?[]u8 {
    const dir = try std.fs.path.join(allocator, parts);
    defer allocator.free(dir);
    const marked = try std.fs.path.join(allocator, &.{ dir, marker });
    defer allocator.free(marked);
    if (!fileExists(io, marked)) return null;
    return try absolutePath(allocator, io, dir);
}

/// A port that was free a moment ago, for one-off servers. Servers whose pages
/// store data should use `stablePort` instead.
pub const freePort = socket_mod.findFreePort;
pub const stablePort = socket_mod.stablePort;

test "utils: exists, absolutePath and findAppDir" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/index.html", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const app = try std.fs.path.join(alloc, &.{ root, "app" });
    defer alloc.free(app);
    const page = try std.fs.path.join(alloc, &.{ app, "index.html" });
    defer alloc.free(page);

    try std.testing.expect(fileExists(io, page) and !fileExists(io, app));
    try std.testing.expect(dirExists(io, app) and !dirExists(io, page));

    const missing = try std.fs.path.join(alloc, &.{ app, "..", "nothing" });
    defer alloc.free(missing);
    const abs = try absolutePath(alloc, io, missing);
    defer alloc.free(abs);
    try std.testing.expect(std.mem.endsWith(u8, abs, "nothing") and std.mem.indexOf(u8, abs, "..") == null);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const found = try findAppDir(alloc, io, &env, .{ .fallback = app });
    defer alloc.free(found);
    try std.testing.expectEqualStrings(app, found);
    try env.put("MY_APP_DIR", root);
    const overridden = try findAppDir(alloc, io, &env, .{ .env = "MY_APP_DIR", .fallback = app });
    defer alloc.free(overridden);
    try std.testing.expectEqualStrings(root, overridden);
    try std.testing.expectError(error.AppAssetsNotFound, findAppDir(alloc, io, &env, .{}));
}
