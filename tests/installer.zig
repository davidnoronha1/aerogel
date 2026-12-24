const subject = @import("../src-zig/installer.zig");
const std = @import("std");
const Config = @import("../src-zig/config.zig").Config;
const platform = @import("../src-zig/platform/platform.zig");
const installApp = subject.installApp;
const isInstalled = subject.isInstalled;
const uninstallApp = subject.uninstallApp;

test "installer: installApp, isInstalled, and uninstallApp" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    const tmp_dir = "/tmp/aerogel-test-installer-shortcuts";
    try env_map.put("XDG_DATA_HOME", tmp_dir);

    const cfg = Config{
        .appId = "aerogel-demo-installer-test1234",
        .appName = "Aerogel Demo Installer",
        .appDirectory = "hello",
        .port = 5183,
    };

    const io = std.testing.io;
    try installApp(alloc, io, &env_map, &cfg, "demos/install_demo/aerogel.cfg.json", "demos/install_demo");
    try std.testing.expect(isInstalled(alloc, io, &env_map, &cfg));

    const p = try platform.shortcuts.getShortcutPath(alloc, &env_map, cfg.appId.?, cfg.appName.?);
    defer alloc.free(p);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1024 * 1024));
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Name=Aerogel Demo Installer") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Icon=") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "/./") == null);

    try uninstallApp(alloc, io, &env_map, &cfg);
    try std.testing.expect(!isInstalled(alloc, io, &env_map, &cfg));
}
