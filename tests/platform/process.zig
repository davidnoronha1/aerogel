const subject = @import("../../src-zig/platform/process.zig");
const std = @import("std");
const handle = @import("../../src-zig/platform/handle.zig");
const is_windows = @import("builtin").os.tag == .windows;
const is_macos = @import("builtin").os.tag.isDarwin();
const hasExited = subject.hasExited;
const spawnBrowserWithPipes = subject.spawnBrowserWithPipes;
const findProgram = subject.findProgram;
const getTempDir = subject.getTempDir;
const userDataDir = subject.userDataDir;

test "process: findProgram" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, std.posix.mode_t }{ .{ "good.exe", 0o755 }, .{ "noexec.exe", 0o644 } }) |file| {
        const name, const mode = file;
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        try tmp.dir.setFilePermissions(io, name, .fromMode(mode), .{});
    }
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const path = try std.fmt.allocPrint(alloc, "/nowhere{c}{c}{s}", .{ std.fs.path.delimiter, std.fs.path.delimiter, dir });
    defer alloc.free(path);

    const good = try findProgram(alloc, io, path, "good.exe");
    defer alloc.free(good);
    try std.testing.expect(std.mem.startsWith(u8, good, dir));
    // A path is taken as it is, whatever `$PATH` says.
    const same = try findProgram(alloc, io, null, good);
    defer alloc.free(same);
    try std.testing.expectEqualStrings(good, same);

    try std.testing.expectError(error.NotExecutable, findProgram(alloc, io, path, "noexec.exe"));
    try std.testing.expectError(error.NotExecutable, findProgram(alloc, io, null, dir));
    try std.testing.expectError(error.NotFound, findProgram(alloc, io, path, "missing.exe"));
    try std.testing.expectError(error.NotFound, findProgram(alloc, io, null, "good.exe"));
}

test "process: getTempDir" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    try env_map.put("TMPDIR", "/custom/tmp");

    const tmp_dir = getTempDir(&env_map);
    try std.testing.expectEqualStrings("/custom/tmp", tmp_dir);
}

test "process: userDataDir" {
    if (is_windows or is_macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", "/home/u");
    const a = try userDataDir(alloc, &env_map, &.{ "aerogel", "browser" });
    defer alloc.free(a);
    try std.testing.expectEqualStrings("/home/u/.local/share/aerogel/browser", a);
    try env_map.put("XDG_DATA_HOME", "/x");
    const b = try userDataDir(alloc, &env_map, &.{ "aerogel", "daemon-browser" });
    defer alloc.free(b);
    try std.testing.expectEqualStrings("/x/aerogel/daemon-browser", b);
}

test "process: hasExited reaps a finished child" {
    if (is_windows) return error.SkipZigTest;
    const spawned = try spawnBrowserWithPipes(std.testing.allocator, &.{"/bin/true"});
    handle.close(spawned.read_fd);
    handle.close(spawned.write_fd);
    var tries: usize = 0;
    while (!hasExited(spawned.pid) and tries < 200) : (tries += 1) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(hasExited(spawned.pid));
}
