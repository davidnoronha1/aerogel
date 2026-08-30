const std = @import("std");
const builtin = @import("builtin");

/// What we accept from disk. All fields optional with defaults so missing
/// keys don't error. Used for root config and variants.
pub const Disk = struct {
    appId: ?[]const u8 = null,
    appName: ?[]const u8 = null,
    fileServer: ?bool = null,
    port: ?u16 = null,
    appDirectory: ?[]const u8 = null,
    launchBrowser: ?bool = null,
    browser: ?[]const u8 = null,
    loadLibrary: ?[][]const u8 = null,
    package: ?[]const u8 = null,
    performInstallOnFirstRun: ?bool = null,
    verifyShortcutsOnRun: ?bool = null,
    autoRun: ?[]const u8 = null,
    pwa: ?bool = null,
    allowedPaths: ?[][]const u8 = null,
    variants: ?std.json.ArrayHashMap(Disk) = null,
};

pub const Config = struct {
    appId: ?[]const u8 = null,
    appName: ?[]const u8 = null,
    fileServer: bool = true,
    port: u16 = 8080,
    appDirectory: ?[]const u8 = null,
    launchBrowser: bool = true,
    browser: []const u8 = "auto", // auto|chrome|firefox — validated
    loadLibrary: ?[]const []const u8 = null,
    package: ?[]const u8 = null,
    performInstallOnFirstRun: bool = false,
    verifyShortcutsOnRun: bool = false,
    autoRun: ?[]const u8 = null,
    pwa: bool = false,
    allowedPaths: ?[]const []const u8 = null,

    filePath: ?[]const u8 = null,
    variantName: ?[]const u8 = null,

    _json: ?std.json.Parsed(Disk) = null,

    pub fn deinit(self: *Config) void {
        if (self._json) |*p| p.deinit();
    }

    pub fn fromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, variant: ?[]const u8) !Config {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(10 * 1024 * 1024));
        defer allocator.free(data);
        return fromSlice(allocator, io, data, path, variant);
    }

    pub fn fromSlice(allocator: std.mem.Allocator, io_opt: ?std.Io, text: []const u8, file_path: ?[]const u8, variant: ?[]const u8) !Config {
        const parsed = try std.json.parseFromSlice(Disk, allocator, text, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        errdefer parsed.deinit();

        var c = Config{
            .filePath = file_path,
            .variantName = variant,
            ._json = parsed,
        };
        applyDisk(&c, parsed.value);

        if (variant) |var_name| {
            if (var_name.len > 0) {
                var found = false;
                if (parsed.value.variants) |variants_map| {
                    if (variants_map.map.get(var_name)) |var_disk| {
                        applyDisk(&c, var_disk);
                        found = true;
                    }
                }
                if (!found and io_opt != null and file_path != null) {
                    const ext = std.fs.path.extension(file_path.?);
                    const stem = file_path.?[0 .. file_path.?.len - ext.len];
                    var var_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.fmt.bufPrint(&var_path_buf, "{s}.{s}{s}", .{ stem, var_name, ext })) |var_path| {
                        if (std.Io.Dir.cwd().readFileAlloc(io_opt.?, var_path, allocator, .limited(10 * 1024 * 1024))) |var_data| {
                            defer allocator.free(var_data);
                            const var_parsed = std.json.parseFromSlice(Disk, allocator, var_data, .{
                                .allocate = .alloc_always,
                                .ignore_unknown_fields = true,
                            }) catch null;
                            if (var_parsed) |vp| {
                                defer vp.deinit();
                                applyDisk(&c, vp.value);
                                found = true;
                            }
                        } else |_| {}
                    } else |_| {}
                }
            }
        }

        try c.validate();
        return c;
    }

    fn applyDisk(c: *Config, d: Disk) void {
        inline for (@typeInfo(Disk).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "variants")) continue;
            if (@field(d, name)) |val| {
                if (comptime std.mem.eql(u8, name, "autoRun")) {
                    c.autoRun = if (val.len == 0) null else val;
                } else {
                    @field(c, name) = val;
                }
            }
        }
    }

    pub fn validate(self: *const Config) !void {
        if (!std.mem.eql(u8, self.browser, "auto") and
            !std.mem.eql(u8, self.browser, "chrome") and
            !std.mem.eql(u8, self.browser, "firefox"))
        {
            return error.InvalidBrowser;
        }
        if (self.port == 0) return error.InvalidPort;

        if (self.variantName) |vn| {
            if (std.mem.eql(u8, vn, "package")) {
                if (self.autoRun) |ar| {
                    if (ar.len > 0) {
                        return error.AutoRunForbiddenInPackageVariant;
                    }
                }
            }
        }
    }

    /// Cross-platform shared browser profile data dir.
    /// Shared across Aerogel microapps (under $XDG_DATA_HOME/aerogel/browser or %LOCALAPPDATA%/aerogel/browser)
    /// to avoid dumping and recreating a full browser profile (50+ MB) every time an app launches.
    pub fn browserDataDir(self: *const Config, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
        _ = self;
        if (environ.get("XDG_DATA_HOME")) |xdg| {
            return try std.fs.path.join(allocator, &[_][]const u8{ xdg, "aerogel", "browser" });
        }
        if (builtin.os.tag == .windows) {
            if (environ.get("LOCALAPPDATA")) |local| {
                return try std.fs.path.join(allocator, &[_][]const u8{ local, "aerogel", "browser" });
            }
            if (environ.get("APPDATA")) |appdata| {
                return try std.fs.path.join(allocator, &[_][]const u8{ appdata, "aerogel", "browser" });
            }
            if (environ.get("USERPROFILE")) |home| {
                return try std.fs.path.join(allocator, &[_][]const u8{ home, "AppData", "Local", "aerogel", "browser" });
            }
            const tmp = environ.get("TEMP") orelse environ.get("TMP") orelse "C:\\Temp";
            return try std.fs.path.join(allocator, &[_][]const u8{ tmp, "aerogel", "browser" });
        }
        if (builtin.os.tag == .macos) {
            const home = environ.get("HOME") orelse "/tmp";
            return try std.fs.path.join(allocator, &[_][]const u8{ home, "Library", "Application Support", "aerogel", "browser" });
        }
        const home = environ.get("HOME") orelse "/tmp";
        return try std.fs.path.join(allocator, &[_][]const u8{ home, ".local", "share", "aerogel", "browser" });
    }

    /// Optional helper: write current config back to JSON (typed, no Value)
    pub fn toJson(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        var d: Disk = .{};
        inline for (@typeInfo(Disk).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "variants")) continue;
            if (comptime std.mem.eql(u8, name, "loadLibrary")) {
                d.loadLibrary = if (self.loadLibrary) |l| @constCast(l) else null;
            } else if (comptime std.mem.eql(u8, name, "allowedPaths")) {
                d.allowedPaths = if (self.allowedPaths) |p| @constCast(p) else null;
            } else {
                @field(d, name) = @field(self, name);
            }
        }
        return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(d, .{ .whitespace = .indent_2 })});
    }
};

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

test "config round-trip json" {
    const alloc = std.testing.allocator;
    var cfg = try Config.fromSlice(alloc, null,
        \\{"appId":"rt","port":9000,"browser":"firefox","autoRun":"bun run dev"}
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
        \\    "firefox": {
        \\      "browser": "firefox",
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
    // Firefox variant
    {
        var cfg = try Config.fromSlice(alloc, null, json, null, "firefox");
        defer cfg.deinit();
        try std.testing.expectEqualStrings(".", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("firefox", cfg.browser);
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


