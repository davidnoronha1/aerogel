const std = @import("std");
const builtin = @import("builtin");

/// Fully typed config — JSON or ZON, no std.json.Value, no manual parser.
/// One source of truth: `Disk` is what lives on disk; `Config` is what the
/// rest of the app uses. Both are `std.json`/`std.zon` parse targets.

/// What we accept from disk. All fields optional with defaults so missing
/// keys don't error — matches C# `Get("port", 8080)` etc.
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

    filePath: ?[]const u8 = null,

    // One backing store for whichever format was used.
    _json: ?std.json.Parsed(Disk) = null,
    _zon: ?struct {
        val: Disk,
        src: [:0]u8,
        alloc: std.mem.Allocator,
    } = null,

    pub fn deinit(self: *Config) void {
        if (self._json) |*p| p.deinit();
        if (self._zon) |z| {
            std.zon.parse.free(z.alloc, z.val);
            z.alloc.free(z.src);
        }
        // filePath is duped via the same allocator as the parse — freed above
        // via Parsed's arena for JSON/ZON; no separate free needed.
        // We keep it as borrowed from the parse arena.
    }

    pub fn fromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Config {
        // Io-aware file read — uses init.io, bounded limit, single allocation (minimal overhead)
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(10 * 1024 * 1024));
        defer allocator.free(data);
        return fromSlice(allocator, data, path);
    }

    pub fn fromSlice(allocator: std.mem.Allocator, text: []const u8, file_path: ?[]const u8) !Config {
        if (std.mem.endsWith(u8, file_path orelse "", ".zon")) {
            return fromZonSlice(allocator, text, file_path);
        }
        return fromJsonSlice(allocator, text, file_path);
    }

    pub fn fromJsonSlice(allocator: std.mem.Allocator, text: []const u8, file_path: ?[]const u8) !Config {
        const parsed = try std.json.parseFromSlice(Disk, allocator, text, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        errdefer parsed.deinit();
        var c = try fromDisk(parsed.value, file_path, allocator);
        c._json = parsed;
        return c;
    }

    pub fn fromZonSlice(allocator: std.mem.Allocator, text: []const u8, file_path: ?[]const u8) !Config {
        const src = try allocator.dupeSentinel(u8, text, 0);
        errdefer allocator.free(src);
        const val = try std.zon.parse.fromSliceAlloc(Disk, allocator, src, null, .{ .ignore_unknown_fields = true });
        errdefer std.zon.parse.free(allocator, val);
        var c = try fromDisk(val, file_path, allocator);
        c._zon = .{ .val = val, .src = src, .alloc = allocator };
        return c;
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
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try std.json.stringify(Disk{
            .appId = self.appId,
            .fileServer = self.fileServer,
            .port = self.port,
            .appDirectory = self.appDirectory,
            .launchBrowser = self.launchBrowser,
            .browser = self.browser,
            .loadLibrary = if (self.loadLibrary) |l| @ptrCast(l) else null,
            .package = self.package,
            .performInstallOnFirstRun = self.performInstallOnFirstRun,
            .verifyShortcutsOnRun = self.verifyShortcutsOnRun,
        }, .{ .whitespace = .indent_2 }, out.writer());
        return out.toOwnedSlice(allocator);
    }

    /// Optional helper: write as ZON
    pub fn toZon(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try std.zon.stringify.serialize(Disk{
            .appId = self.appId,
            .fileServer = self.fileServer,
            .port = self.port,
            .appDirectory = self.appDirectory,
            .launchBrowser = self.launchBrowser,
            .browser = self.browser,
            .loadLibrary = if (self.loadLibrary) |l| @ptrCast(l) else null,
            .package = self.package,
            .performInstallOnFirstRun = self.performInstallOnFirstRun,
            .verifyShortcutsOnRun = self.verifyShortcutsOnRun,
        }, .{}, out.writer());
        return out.toOwnedSlice(allocator);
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
        \\{"appId":"rt","port":9000,"browser":"firefox"}
    , null);
    defer cfg.deinit();
    const json = try cfg.toJson(alloc);
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"appId\"") != null);
}
