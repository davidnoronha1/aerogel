const std = @import("std");
const builtin = @import("builtin");

/// Fully typed config — JSON or ZON, no std.json.Value, no manual parser.
/// One source of truth: `Disk` is what lives on disk; `Config` is what the
/// rest of the app uses. Both are `std.json`/`std.zon` parse targets.

/// What we accept from disk. All fields optional with defaults so missing
/// keys don't error — matches C# `Get("port", 8080)` etc.
pub const DiskVariant = struct {
    appId: ?[]const u8 = null,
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
};

pub const Disk = struct {
    appId: ?[]const u8 = null,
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
    variants: ?std.json.ArrayHashMap(DiskVariant) = null,
};

pub const ZonDisk = struct {
    appId: ?[]const u8 = null,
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
};

pub const Config = struct {
    appId: ?[]const u8 = null,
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

    filePath: ?[]const u8 = null,
    variantName: ?[]const u8 = null,

    // One backing store for whichever format was used.
    _json: ?std.json.Parsed(Disk) = null,
    _zon: ?struct {
        val: ZonDisk,
        src: [:0]u8,
        alloc: std.mem.Allocator,
    } = null,

    pub fn deinit(self: *Config) void {
        if (self._json) |*p| p.deinit();
        if (self._zon) |z| {
            std.zon.parse.free(z.alloc, z.val);
            z.alloc.free(z.src);
        }
    }

    pub fn fromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Config {
        return fromFileWithVariant(allocator, io, path, null);
    }

    pub fn fromFileWithVariant(allocator: std.mem.Allocator, io: std.Io, path: []const u8, variant: ?[]const u8) !Config {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(10 * 1024 * 1024));
        defer allocator.free(data);
        return fromSliceWithVariant(allocator, io, data, path, variant);
    }

    pub fn fromSlice(allocator: std.mem.Allocator, text: []const u8, file_path: ?[]const u8) !Config {
        return fromSliceWithVariant(allocator, null, text, file_path, null);
    }

    pub fn fromSliceWithVariant(allocator: std.mem.Allocator, io_opt: ?std.Io, text: []const u8, file_path: ?[]const u8, variant: ?[]const u8) !Config {
        if (std.mem.endsWith(u8, file_path orelse "", ".zon")) {
            return fromZonSlice(allocator, text, file_path, variant);
        }
        return fromJsonSlice(allocator, io_opt, text, file_path, variant);
    }

    pub fn fromJsonSlice(allocator: std.mem.Allocator, io_opt: ?std.Io, text: []const u8, file_path: ?[]const u8, variant: ?[]const u8) !Config {
        const parsed = try std.json.parseFromSlice(Disk, allocator, text, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        errdefer parsed.deinit();
        var c = try fromDisk(parsed.value, file_path, allocator);
        c._json = parsed;
        c.variantName = variant;

        if (variant) |var_name| {
            if (var_name.len > 0) {
                var found = false;
                if (parsed.value.variants) |variants_map| {
                    if (variants_map.map.get(var_name)) |var_disk| {
                        applyDiskVariant(&c, var_disk);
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
                            const var_parsed = std.json.parseFromSlice(DiskVariant, allocator, var_data, .{
                                .allocate = .alloc_always,
                                .ignore_unknown_fields = true,
                            }) catch null;
                            if (var_parsed) |vp| {
                                defer vp.deinit();
                                applyDiskVariant(&c, vp.value);
                                found = true;
                            }
                        } else |_| {}
                    } else |_| {}
                }
                try c.validate();
            }
        }
        return c;
    }

    pub fn fromZonSlice(allocator: std.mem.Allocator, text: []const u8, file_path: ?[]const u8, variant: ?[]const u8) !Config {
        const src = try allocator.dupeSentinel(u8, text, 0);
        errdefer allocator.free(src);
        const val = try std.zon.parse.fromSliceAlloc(ZonDisk, allocator, src, null, .{ .ignore_unknown_fields = true });
        errdefer std.zon.parse.free(allocator, val);
        var c = try fromDisk(.{
            .appId = val.appId,
            .fileServer = val.fileServer,
            .port = val.port,
            .appDirectory = val.appDirectory,
            .launchBrowser = val.launchBrowser,
            .browser = val.browser,
            .loadLibrary = val.loadLibrary,
            .package = val.package,
            .performInstallOnFirstRun = val.performInstallOnFirstRun,
            .verifyShortcutsOnRun = val.verifyShortcutsOnRun,
            .autoRun = val.autoRun,
        }, file_path, allocator);
        c._zon = .{ .val = val, .src = src, .alloc = allocator };
        c.variantName = variant;
        return c;
    }

    fn applyDiskVariant(c: *Config, v: DiskVariant) void {
        if (v.appId) |val| c.appId = val;
        if (v.fileServer) |val| c.fileServer = val;
        if (v.port) |val| c.port = val;
        if (v.appDirectory) |val| c.appDirectory = val;
        if (v.launchBrowser) |val| c.launchBrowser = val;
        if (v.browser) |val| c.browser = val;
        if (v.loadLibrary) |val| c.loadLibrary = val;
        if (v.package) |val| c.package = val;
        if (v.performInstallOnFirstRun) |val| c.performInstallOnFirstRun = val;
        if (v.autoRun) |val| {
            if (val.len == 0) {
                c.autoRun = null;
            } else {
                c.autoRun = val;
            }
        }
    }

    fn fromDisk(d: Disk, file_path: ?[]const u8, _: std.mem.Allocator) !Config {
        var c = Config{
            .filePath = file_path,
        };
        if (d.appId) |v| c.appId = v;
        if (d.fileServer) |v| c.fileServer = v;
        if (d.port) |v| c.port = v;
        if (d.appDirectory) |v| c.appDirectory = v;
        if (d.launchBrowser) |v| c.launchBrowser = v;
        if (d.browser) |v| c.browser = v;
        if (d.loadLibrary) |v| c.loadLibrary = v;
        if (d.package) |v| c.package = v;
        if (d.performInstallOnFirstRun) |v| c.performInstallOnFirstRun = v;
        if (d.verifyShortcutsOnRun) |v| c.verifyShortcutsOnRun = v;
        if (d.autoRun) |v| c.autoRun = v;
        try c.validate();
        return c;
    }

    fn validate(self: *const Config) !void {
        if (!std.mem.eql(u8, self.browser, "auto") and
            !std.mem.eql(u8, self.browser, "chrome") and
            !std.mem.eql(u8, self.browser, "firefox"))
        {
            return error.InvalidBrowser;
        }
        if (self.port == 0) return error.InvalidPort;
    }

    // ── helpers ──────────────────────────────────────────────────────

    pub fn getAppId(self: *const Config) ?[]const u8 {
        return self.appId;
    }

    /// Cross-platform data dir — mirrors C# `BrowserDataDir`.
    /// Uses `init.environ_map` (Io-aware) — never std.posix.getenv.
    /// Falls back to temp when no AppId or no home.
    pub fn browserDataDir(self: *const Config, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
        if (self.appId) |id| {
            if (builtin.os.tag == .windows) {
                if (environ.get("APPDATA")) |appdata| {
                    return try std.fs.path.join(allocator, &[_][]const u8{ appdata, "aerogel", id });
                }
                if (environ.get("USERPROFILE")) |home| {
                    return try std.fs.path.join(allocator, &[_][]const u8{ home, "AppData", "Roaming", "aerogel", id });
                }
                const tmp = environ.get("TMP") orelse environ.get("TEMP") orelse ".";
                return try std.fs.path.join(allocator, &[_][]const u8{ tmp, "aerogel", id });
            }
            if (builtin.os.tag == .macos) {
                const home = environ.get("HOME") orelse "/tmp";
                return try std.fs.path.join(allocator, &[_][]const u8{ home, "Library", "Application Support", "aerogel", id });
            }
            if (environ.get("XDG_DATA_HOME")) |xdg| {
                return try std.fs.path.join(allocator, &[_][]const u8{ xdg, "aerogel", id });
            }
            const home = environ.get("HOME") orelse "/tmp";
            return try std.fs.path.join(allocator, &[_][]const u8{ home, ".local", "share", "aerogel", id });
        } else {
            const base = environ.get("TMPDIR") orelse
                environ.get("TMP") orelse
                environ.get("TEMP") orelse "/tmp";
            return try std.fs.path.join(allocator, &[_][]const u8{ base, "aerogel" });
        }
    }

    // Test helper that uses a default empty environ (for unit tests without Init)
    pub fn browserDataDirDefault(self: *const Config, allocator: std.mem.Allocator) ![]const u8 {
        var map = std.process.Environ.Map.init(allocator);
        defer map.deinit();
        // empty map -> fallback to /tmp paths, which is fine for tests
        return self.browserDataDir(allocator, &map);
    }

    /// Optional helper: write current config back to JSON (typed, no Value)
    pub fn toJson(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(Disk{
            .appId = self.appId,
            .fileServer = self.fileServer,
            .port = self.port,
            .appDirectory = self.appDirectory,
            .launchBrowser = self.launchBrowser,
            .browser = self.browser,
            .loadLibrary = if (self.loadLibrary) |l| @constCast(l) else null,
            .package = self.package,
            .performInstallOnFirstRun = self.performInstallOnFirstRun,
            .verifyShortcutsOnRun = self.verifyShortcutsOnRun,
            .autoRun = self.autoRun,
        }, .{ .whitespace = .indent_2 })});
    }
};

test "config json typed" {
    const alloc = std.testing.allocator;
    const json =
        \\{"appId":"test","port":3000,"fileServer":false,"browser":"chrome","loadLibrary":["lib.so"]}
    ;
    var cfg = try Config.fromSlice(alloc, json, null);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("test", cfg.appId.?);
    try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    try std.testing.expectEqual(false, cfg.fileServer);
    try std.testing.expectEqualStrings("chrome", cfg.browser);
    try std.testing.expect(cfg.loadLibrary.?[0].len > 0);
}

test "config defaults" {
    const alloc = std.testing.allocator;
    var cfg = try Config.fromSlice(alloc, "{}", null);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 8080), cfg.port);
    try std.testing.expectEqual(true, cfg.fileServer);
    try std.testing.expectEqualStrings("auto", cfg.browser);
}

test "config zon typed" {
    const alloc = std.testing.allocator;
    const zon =
        \\.{ .appId = "zon-test", .port = 4000, .browser = "firefox" }
    ;
    var cfg = try Config.fromSlice(alloc, zon, "test.zon");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("zon-test", cfg.appId.?);
    try std.testing.expectEqual(@as(u16, 4000), cfg.port);
    try std.testing.expectEqualStrings("firefox", cfg.browser);
}

test "config round-trip json" {
    const alloc = std.testing.allocator;
    var cfg = try Config.fromSlice(alloc,
        \\{"appId":"rt","port":9000,"browser":"firefox","autoRun":"bun run dev"}
    , null);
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
        var cfg = try Config.fromSlice(alloc, json, null);
        defer cfg.deinit();
        try std.testing.expectEqualStrings(".", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("auto", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    }
    // Package variant
    {
        var cfg = try Config.fromSliceWithVariant(alloc, null, json, null, "package");
        defer cfg.deinit();
        try std.testing.expectEqualStrings("./dist", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("auto", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3000), cfg.port);
    }
    // Firefox variant
    {
        var cfg = try Config.fromSliceWithVariant(alloc, null, json, null, "firefox");
        defer cfg.deinit();
        try std.testing.expectEqualStrings(".", cfg.appDirectory.?);
        try std.testing.expectEqualStrings("firefox", cfg.browser);
        try std.testing.expectEqual(@as(u16, 3001), cfg.port);
    }
}
