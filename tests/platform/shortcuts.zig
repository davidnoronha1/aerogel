const subject = @import("../../src-zig/platform/shortcuts.zig");
const std = @import("std");
const ShortcutOptions = subject.ShortcutOptions;
const getShortcutPath = subject.getShortcutPath;
const shortcutExists = subject.shortcutExists;
const createShortcut = subject.createShortcut;

test "shortcuts: createShortcut and shortcutExists" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // A private temp dir for XDG_DATA_HOME: the test never writes to a fixed path in /tmp,
    // and it does not depend on what an earlier run or another user left there.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(data_home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", data_home);

    const app_id = "test-app-id-1234";
    const app_name = "Test App";

    const opts = ShortcutOptions{
        .appId = app_id,
        .name = app_name,
        .exec_cmd = "/bin/true",
        .comment = "Test comment",
        .working_dir = data_home,
    };

    try createShortcut(alloc, io, &env_map, opts);
    try std.testing.expect(shortcutExists(alloc, io, &env_map, app_id, app_name));

    const p = try getShortcutPath(alloc, &env_map, app_id, app_name);
    defer alloc.free(p);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1024 * 1024));
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Exec=/bin/true") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Name=Test App") != null);
}
