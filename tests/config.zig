const subject = @import("../src-zig/config.zig");
const std = @import("std");
const LaunchGrantArgFiles = subject.LaunchGrantArgFiles;
const Disk = subject.Disk;
const Config = subject.Config;

test "config json typed" {
    const alloc = std.testing.allocator;
    const json =
        \\{"appId":"test","port":3000,"fileServer":false,"browser":"chrome","loadLibrary":["lib.so"]}
    ;
    var cfg = try Config.fromSlice(alloc, null, json, null, null);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("test", cfg.appId.?);
    try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    try std.testing.expectEqual(false, cfg.fileServer);
    try std.testing.expectEqualStrings("chrome", cfg.browser);
    try std.testing.expect(cfg.loadLibrary.?[0].len > 0);
}

test "config defaults" {
    const alloc = std.testing.allocator;
    var cfg = try Config.fromSlice(alloc, null, "{}", null, null);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 8080), cfg.port);
    try std.testing.expectEqual(true, cfg.fileServer);
    try std.testing.expectEqualStrings("auto", cfg.browser);
}

test "config: launch policy defaults and merges variants" {
    const alloc = std.testing.allocator;
    {
        var cfg = try Config.fromSlice(alloc, null, "{}", null, null);
        defer cfg.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.none, cfg.launch.grantArgFiles);
        try std.testing.expect(!cfg.launch.requireDaemon);
        try std.testing.expect(!cfg.launch.preferLayerProxy);
    }
    {
        const json =
            \\{"appId":"demo","launch":{"grantArgFiles":"read","requireDaemon":true,"preferLayerProxy":true},
            \\ "variants":{"rw":{"launch":{"grantArgFiles":"read_write","preferLayerProxy":false}}}}
        ;
        var cfg = try Config.fromSlice(alloc, null, json, null, null);
        defer cfg.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.read, cfg.launch.grantArgFiles);
        try std.testing.expect(cfg.launch.requireDaemon);
        try std.testing.expect(cfg.launch.preferLayerProxy);
        const out = try cfg.toJson(alloc);
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"grantArgFiles\": \"read\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"requireDaemon\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"preferLayerProxy\": true") != null);

        var rw = try Config.fromSlice(alloc, null, json, null, "rw");
        defer rw.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.read_write, rw.launch.grantArgFiles);
        try std.testing.expect(rw.launch.requireDaemon);
        try std.testing.expect(!rw.launch.preferLayerProxy);
    }
}

test "config round-trip json" {
    const alloc = std.testing.allocator;
    var cfg = try Config.fromSlice(alloc, null,
        \\{"appId":"rt","port":9000,"browser":"chrome","autoRun":"bun run dev"}
    , null, null);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("bun run dev", cfg.autoRun.?);
    const json = try cfg.toJson(alloc);
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"appId\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"autoRun\"") != null);
}

test "config variants merged" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "appId": "demo-app",
        \\  "port": 3000,
        \\  "appDirectory": ".",
        \\  "browser": "auto",
        \\  "variants": {
        \\    "package": {
        \\      "appDirectory": "./dist"
        \\    },
        \\    "chrome": {
        \\      "browser": "chrome",
        \\      "port": 3001
        \\    }
        \\  }
        \\}
    ;
    // Default base
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings(".", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("auto", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    }
    // Package variant
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, "package");
        defer cfg.deinit();
        try std.testing.expectEqualStrings("./dist", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("auto", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    }
    // Chrome variant
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, "chrome");
        defer cfg.deinit();
        try std.testing.expectEqualStrings(".", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("chrome", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3001), cfg.port);
    }
}

test "config installer variant" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "appId": "c51f4156-f0bd-4130-88e4-8fb4f9f3cf97",
        \\  "performInstallOnFirstRun": true,
        \\  "verifyShortcutsOnRun": true,
        \\  "pwa": true,
        \\  "port": 5183,
        \\  "appDirectory": "hello",
        \\  "variants": {
        \\    "installer": {
        \\      "port": 5183,
        \\      "appDirectory": "installer",
        \\      "appId": "c51f4156-f0bd-4130-88e4-8fb4f9f3cf97"
        \\    }
        \\  }
        \\}
    ;
    // Default base
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings("hello", cfg.appDirectory.?);
        try std.testing.expectEqual(true, cfg.performInstallOnFirstRun);
    }
    // Installer variant
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, "installer");
        defer cfg.deinit();
        try std.testing.expectEqualStrings("installer", cfg.appDirectory.?);
        try std.testing.expectEqual(@as(u16, 5183), cfg.port);
        try std.testing.expectEqualStrings("c51f4156-f0bd-4130-88e4-8fb4f9f3cf97", cfg.appId.?);
    }
}

test "config: autoRun forbidden in package variant" {
    const alloc = std.testing.allocator;
    const json_fail =
        \\{
        \\  "appId": "demo-app",
        \\  "autoRun": "bun run dev",
        \\  "variants": {
        \\    "package": {
        \\      "appDirectory": "./dist"
        \\    }
        \\  }
        \\}
    ;
    // Base is ok
    {
        var cfg = try Config.fromSlice(alloc, null, json_fail, null, null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings("bun run dev", cfg.autoRun.?);
    }
    // Package variant errors when autoRun is active
    try std.testing.expectError(error.AutoRunForbiddenInPackageVariant, Config.fromSlice(alloc, null, json_fail, null, "package"));

    // Package variant succeeds when autoRun is explicitly cleared
    const json_ok =
        \\{
        \\  "appId": "demo-app",
        \\  "autoRun": "bun run dev",
        \\  "variants": {
        \\    "package": {
        \\      "appDirectory": "./dist",
        \\      "autoRun": ""
        \\    }
        \\  }
        \\}
    ;
    {
        var cfg = try Config.fromSlice(alloc, null, json_ok, null, "package");
        defer cfg.deinit();
        try std.testing.expect(cfg.autoRun == null);
    }
}

test "config: builtinFs is off by default and parses roots" {
    const alloc = std.testing.allocator;
    {
        var cfg = try Config.fromSlice(alloc, null, "{\"appId\":\"x\"}", null, null);
        defer cfg.deinit();
        try std.testing.expect(cfg.builtinFs == null);
    }
    {
        var cfg = try Config.fromSlice(alloc, null,
            \\{"appId":"x","builtinFs":{"roots":[{"path":"docs"},{"path":"/tmp/out","access":"read_write"}]}}
        , null, null);
        defer cfg.deinit();
        const roots = cfg.builtinFs.?.roots.?;
        try std.testing.expectEqual(@as(usize, 2), roots.len);
        try std.testing.expectEqual(@import("../src-zig/files/builtin_fs.zig").Access.read, roots[0].access);
        try std.testing.expectEqual(@import("../src-zig/files/builtin_fs.zig").Access.read_write, roots[1].access);
    }
}

test "config: permissions parsing and isFunctionAllowed" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "appId": "secure-app",
        \\  "permissions": {
        \\    "functions": ["scan_start", "scan_cancel"],
        \\    "strictOrigin": true,
        \\    "csp": "default-src 'self'",
        \\    "sandbox": {
        \\      "enabled": true,
        \\      "allowSubprocess": false,
        \\      "filesystem": {
        \\        "allowRead": ["/tmp", "./dist"],
        \\        "allowWrite": ["/tmp"]
        \\      },
        \\      "network": {
        \\        "allowConnect": false,
        \\        "allowBind": false
        \\      }
        \\    }
        \\  }
        \\}
    ;
    var cfg = try Config.fromSlice(alloc, null, json, null, null);
    defer cfg.deinit();

    try std.testing.expect(cfg.permissions.isFunctionAllowed("scan_start"));
    try std.testing.expect(cfg.permissions.isFunctionAllowed("scan_cancel"));
    try std.testing.expect(!cfg.permissions.isFunctionAllowed("delete_system_files"));
    try std.testing.expectEqual(true, cfg.permissions.strictOrigin);
    try std.testing.expectEqual(true, cfg.permissions.sandbox.enabled);
    try std.testing.expectEqual(false, cfg.permissions.sandbox.allowSubprocess);
    try std.testing.expectEqualStrings("default-src 'self'", cfg.permissions.csp.?);
}

test "config: load and verify all demo project permissions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. demos/bridge_demo
    {
        var cfg = try Config.fromFile(alloc, io, "demos/bridge_demo/aerogel.cfg.json", null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings("135ca1f2-9a6c-4823-9b6f-97cc9249fed2", cfg.appId.?);
        try std.testing.expect(cfg.permissions.isFunctionAllowed("test_packing"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("test_unpacking"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("hello"));
        try std.testing.expect(!cfg.permissions.isFunctionAllowed("unauthorized_op"));
        try std.testing.expectEqual(true, cfg.permissions.strictOrigin);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.enabled);
        try std.testing.expectEqual(false, cfg.permissions.sandbox.allowSubprocess);
        try std.testing.expectEqual(false, cfg.permissions.sandbox.network.allowConnect);
        try std.testing.expectEqual(false, cfg.permissions.sandbox.network.allowBind);
    }

    // 3. diskspace (git submodule; skipped when not initialized)
    if (Config.fromFile(alloc, io, "diskspace/aerogel.cfg.json", null)) |cfg_val| {
        var cfg = cfg_val;
        defer cfg.deinit();
        try std.testing.expectEqualStrings("4f6838b6-61d4-4ac4-961a-213f6f00c8c0", cfg.appId.?);
        try std.testing.expect(cfg.permissions.isFunctionAllowed("start_scan"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("get_tree_node"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("get_node_path"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("pick_folder"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("reveal_in_file_manager"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("move_to_trash"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("open_with_default_app"));
        try std.testing.expect(!cfg.permissions.isFunctionAllowed("eval_arbitrary_code"));
        try std.testing.expectEqual(true, cfg.permissions.strictOrigin);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.enabled);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.allowSubprocess);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // 4. gsnode (git submodule; skipped when not initialized)
    if (Config.fromFile(alloc, io, "gsnode/aerogel.cfg.json", null)) |cfg_val| {
        var cfg = cfg_val;
        defer cfg.deinit();
        try std.testing.expectEqualStrings("gsnode-c51f4156", cfg.appId.?);
        try std.testing.expect(cfg.permissions.isFunctionAllowed("get_gs_elements"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("run_pipeline"));
        try std.testing.expect(cfg.permissions.isFunctionAllowed("stop_pipeline"));
        try std.testing.expect(!cfg.permissions.isFunctionAllowed("delete_system_files"));
        try std.testing.expectEqual(true, cfg.permissions.strictOrigin);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.enabled);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.allowSubprocess);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.network.allowConnect);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.network.allowBind);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // 5. demos/install_demo
    {
        var cfg = try Config.fromFile(alloc, io, "demos/install_demo/aerogel.cfg.json", null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings("aerogel-demo-c51f4156", cfg.appId.?);
        try std.testing.expect(!cfg.permissions.isFunctionAllowed("any_custom_function"));
        try std.testing.expectEqual(true, cfg.permissions.strictOrigin);
        try std.testing.expectEqual(true, cfg.permissions.sandbox.enabled);
        try std.testing.expectEqual(false, cfg.permissions.sandbox.allowSubprocess);
    }
}

test "config: every app shares one browser profile" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", "/data");
    var a = try Config.fromSlice(alloc, null, "{\"appId\":\"a\",\"port\":0}", null, null);
    defer a.deinit();
    var b = try Config.fromSlice(alloc, null, "{\"appId\":\"b\",\"port\":3000,\"pwa\":true}", null, null);
    defer b.deinit();
    const dir_a = try a.browserDataDir(alloc, &env);
    defer alloc.free(dir_a);
    const dir_b = try b.browserDataDir(alloc, &env);
    defer alloc.free(dir_b);
    try std.testing.expectEqualStrings("/data/aerogel/browser", dir_a);
    try std.testing.expectEqualStrings(dir_a, dir_b);
}

test "config: browserWrapper field in app config is ignored" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"appId":"untrusted","port":0,"browserWrapper":"/bin/sh -c evil"}
    ;
    var cfg = try Config.fromSlice(alloc, null, raw, null, null);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("untrusted", cfg.appId.?);
    try std.testing.expect(!@hasField(Disk, "browserWrapper"));
    try std.testing.expect(!@hasField(Config, "browserWrapper"));
    try std.testing.expect(!@hasField(Config, "browser_wrapper"));
}

test "config: port 0 is accepted and means an OS-assigned port" {
    const alloc = std.testing.allocator;
    const json =
        \\{"appId":"ephemeral","port":0}
    ;
    var cfg = try Config.fromSlice(alloc, null, json, null, null);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 0), cfg.port);
    try cfg.validate();
}

test "config: allows line and block comments without disturbing strings" {
    const alloc = std.testing.allocator;
    const jsonc =
        \\// Leading file comment
        \\{
        \\  /* Block comment explaining appId */
        \\  "appId": "commented-app", // inline comment
        \\  "port": /* inline block */ 6789,
        \\  "permissions": {
        \\    /*
        \\     * Multi-line comment: URLs and comment tokens inside strings
        \\     * must stay untouched.
        \\     */
        \\    "csp": "default-src 'self' http://localhost:* /* not a comment */ \" // still string \\"
        \\  }
        \\}
        \\// Trailing comment without newline
    ;
    var cfg = try Config.fromSlice(alloc, null, jsonc, null, null);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("commented-app", cfg.appId.?);
    try std.testing.expectEqual(@as(u16, 6789), cfg.port);
    try std.testing.expectEqualStrings(
        "default-src 'self' http://localhost:* /* not a comment */ \" // still string \\",
        cfg.permissions.csp.?,
    );
}

test "config: unterminated block comment is rejected" {
    const alloc = std.testing.allocator;
    const bad =
        \\{"appId": "oops" /* unclosed
    ;
    try std.testing.expectError(error.UnterminatedComment, Config.fromSlice(alloc, null, bad, null, null));
}

test "config: stripJsonComments preserves newlines and prevents token pasting" {
    const alloc = std.testing.allocator;
    const input = "1/*a\nb*/2// end\r\n3";
    const out = try Config.stripJsonComments(alloc, input);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("1 \n2\r\n3", out);
}
