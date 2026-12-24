const subject = @import("../../src-zig/protocol/pwa.zig");
const std = @import("std");
const cdp = @import("../../src-zig/protocol/cdp.zig");
const platform = @import("../../src-zig/platform/platform.zig");
const InstallParams = subject.InstallParams;
const UninstallParams = subject.UninstallParams;
const LaunchParams = subject.LaunchParams;
const ChangeAppUserSettingsParams = subject.ChangeAppUserSettingsParams;
const manifestIdFor = subject.manifestIdFor;
const install = subject.install;
const appIdFromManifestId = subject.appIdFromManifestId;
const isAppInstalled = subject.isAppInstalled;
const formatWindowIdentity = subject.formatWindowIdentity;
const app_map_file = subject.app_map_file;
const findInstalledAppId = subject.findInstalledAppId;

test "pwa: appIdFromManifestId produces 32 a-p chars and strips fragment" {
    const a = appIdFromManifestId("http://my-app.localhost:20000/");
    const b = appIdFromManifestId("http://my-app.localhost:20000/#frag");
    const c = appIdFromManifestId("http://other-app.localhost:20000/");

    try std.testing.expectEqual(@as(usize, 32), a.len);
    for (a) |ch| {
        try std.testing.expect(ch >= 'a' and ch <= 'p');
    }
    try std.testing.expectEqualStrings(&a, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &c));

    // Independently check the double SHA-256 nibble mapping for a known input.
    var inner: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("http://my-app.localhost:20000/", &inner, .{});
    var outer: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&inner, &outer, .{});
    try std.testing.expectEqual(@as(u8, 'a' + (outer[0] >> 4)), a[0]);
    try std.testing.expectEqual(@as(u8, 'a' + (outer[0] & 0x0f)), a[1]);
}

test "pwa: isAppInstalled checks Manifest Resources for exact app id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const app_id = appIdFromManifestId("http://my-app.localhost:20000/");
    const other_id = appIdFromManifestId("http://other-app.localhost:20000/");
    const profile_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(profile_abs);

    try std.testing.expect(!isAppInstalled(io, profile_abs, &app_id));

    const rel_dir = try std.fmt.allocPrint(alloc, "Default/Web Applications/Manifest Resources/{s}", .{&app_id});
    defer alloc.free(rel_dir);
    try tmp.dir.createDirPath(io, rel_dir);

    try std.testing.expect(isAppInstalled(io, profile_abs, &app_id));
    try std.testing.expect(!isAppInstalled(io, profile_abs, &other_id));

    const win_id = try formatWindowIdentity(alloc, &app_id);
    defer alloc.free(win_id);
    const expected = try std.fmt.allocPrint(alloc, "chrome-{s}-Default", .{&app_id});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, win_id);
}

test "pwa: manifestIdFor is the origin's root" {
    const alloc = std.testing.allocator;
    const id = try manifestIdFor(alloc, "http://localhost:5183/");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("http://localhost:5183/", id);
}

test "pwa: InstallParams serialization omits optional null" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(InstallParams){
        .id = 1,
        .method = "PWA.install",
        .params = .{ .manifestId = "http://localhost:5183/" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.install") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "manifestId") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "http://localhost:5183/") != null);
    // optional installUrlOrBundleUrl should be omitted
    try std.testing.expect(std.mem.indexOf(u8, json, "installUrlOrBundleUrl") == null);
}

test "pwa: InstallParams serialization with installUrl" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(InstallParams){
        .id = 2,
        .method = "PWA.install",
        .params = .{
            .manifestId = "http://localhost:5183/",
            .installUrlOrBundleUrl = "http://localhost:5183/",
        },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "installUrlOrBundleUrl") != null);
}

test "pwa: ChangeAppUserSettingsParams displayMode serialization" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(ChangeAppUserSettingsParams){
        .id = 3,
        .method = "PWA.changeAppUserSettings",
        .params = .{
            .manifestId = "http://localhost:5183/",
            .displayMode = .standalone,
        },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "standalone") != null);
    // linkCapturing omitted
    try std.testing.expect(std.mem.indexOf(u8, json, "linkCapturing") == null);
}

test "pwa: LaunchParams serialization" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(LaunchParams){
        .id = 4,
        .method = "PWA.launch",
        .params = .{ .manifestId = "http://localhost:5183/", .url = "http://localhost:5183/settings" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.launch") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "settings") != null);
}

test "pwa: UninstallParams json" {
    const alloc = std.testing.allocator;
    const req = cdp.CdpRequest(UninstallParams){
        .id = 6,
        .method = "PWA.uninstall",
        .params = .{ .manifestId = "http://localhost:5183/" },
    };
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "PWA.uninstall") != null);
}

test "pwa: install over pipe session" {
    const alloc = std.testing.allocator;
    const pipe1 = try platform.handle.pipe();
    const pipe2 = try platform.handle.pipe();

    var sess = cdp.CdpSession.initPipe(alloc, pipe2[0], pipe1[1]);
    defer sess.close();
    defer {
        platform.handle.close(pipe1[0]);
        platform.handle.close(pipe2[1]);
    }

    const mock_resp = "{\"id\":1,\"result\":{}}\x00";
    try platform.handle.writeAll(pipe2[1], mock_resp);

    try install(&sess, "http://localhost:5190/", "http://localhost:5190/");
}

test "pwa: live browser PWA domain over pipe" {
    const alloc = std.testing.allocator;
    const browser_path = "/opt/microsoft/msedge/msedge";
    std.Io.Dir.accessAbsolute(std.testing.io, browser_path, .{ .execute = true }) catch return;

    const argv = [_][]const u8{
        browser_path,
        "--headless=new",
        "--remote-debugging-pipe",
        "--enable-devtools-pwa-handler",
        "--user-data-dir=/tmp/aerogel-test-pwa-install-live",
        "--no-first-run",
        "--no-default-browser-check",
        "about:blank",
    };

    const spawned = try platform.process.spawnBrowserWithPipes(alloc, &argv);
    defer {
        platform.process.terminate(spawned.pid);
        platform.process.waitExit(spawned.pid);
    }

    var sess = cdp.CdpSession.initPipe(alloc, spawned.read_fd, spawned.write_fd);
    defer sess.close();

    // Browser.getVersion to verify pipe communication
    const ver = try sess.send(cdp.EmptyParams, cdp.EmptyResult, "Browser.getVersion", null, null);
    defer ver.deinit();
    try std.testing.expect(ver.value.id != null);
}

test "pwa: findInstalledAppId is keyed by manifest id, not by the first entry" {
    // The lookup returns a slice of the map file's text, so use an arena that owns it all.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try tmp.dir.createDirPath(io, "profile/Default/Web Applications/Manifest Resources/" ++ id_a);
    try tmp.dir.createDirPath(io, "profile/Default/Web Applications/Manifest Resources/" ++ id_b);
    // The lookup needs an absolute profile dir, as Chromium's real profile path is.
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", alloc);
    defer alloc.free(profile);

    // Two origins installed in one profile: a different port is a different manifest id.
    const map = try std.fmt.allocPrint(alloc, "http://localhost:41000/\t{s}\nhttp://localhost:41001/\t{s}\n", .{ id_a, id_b });
    defer alloc.free(map);
    const map_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ profile, app_map_file });
    defer alloc.free(map_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = map_path, .data = map });

    const second = (try findInstalledAppId(alloc, io, profile, "http://localhost:41001/")).?;
    try std.testing.expectEqualStrings(id_b, second);

    const first = (try findInstalledAppId(alloc, io, profile, "http://localhost:41000/")).?;
    try std.testing.expectEqualStrings(id_a, first);

    // An origin with no entry is not installed, even though other apps are.
    try std.testing.expect((try findInstalledAppId(alloc, io, profile, "http://localhost:41002/")) == null);
}
