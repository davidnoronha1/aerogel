const std = @import("std");
const platform = @import("platform/platform.zig");
const sandbox_mod = @import("security/sandbox.zig");
const builtin_fs_mod = @import("files/builtin_fs.zig");
pub const SandboxDisk = sandbox_mod.SandboxDisk;
pub const SandboxConfig = sandbox_mod.SandboxConfig;

/// `path`, taken from `dir` when it is relative and there is a `dir`.
pub fn pathIn(arena: std.mem.Allocator, dir: ?[]const u8, path: []const u8) ![]const u8 {
    const d = dir orelse return path;
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(arena, &.{ d, path });
}

/// The config file names looked for when none is given, in order.
pub const default_names = [_][]const u8{ "aerogel.cfg.json", "config.json" };

/// The first of `default_names` present in `dir` (null: the current directory).
pub fn findDefaultName(io: std.Io, dir: ?[]const u8) ?[]const u8 {
    for (default_names) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (dir) |d| std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, name }) catch name else name;
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return name else |_| {}
    }
    return null;
}

// ---------------------------------------------------------------------------
// Permissions and launch settings
// ---------------------------------------------------------------------------

pub const PermissionsDisk = struct {
    functions: ?[]const []const u8 = null,
    sandbox: ?SandboxDisk = null,
    strictOrigin: ?bool = null,
    csp: ?[]const u8 = null,
};

/// Optional app-level opt-in for granting positional file arguments passed in
/// `argv`. Defaults to `none`; explicit launcher file requests are independent.
pub const LaunchGrantArgFiles = enum {
    none,
    read,
    read_write,
};

pub const LaunchDisk = struct {
    grantArgFiles: ?LaunchGrantArgFiles = null,
};

pub const LaunchConfig = struct {
    grantArgFiles: LaunchGrantArgFiles = .none,
};

pub const PermissionsConfig = struct {
    functions: ?[]const []const u8 = null,
    sandbox: SandboxConfig = .{},
    strictOrigin: bool = true,
    csp: ?[]const u8 = null,

    pub fn isFunctionAllowed(self: *const PermissionsConfig, fn_name: []const u8) bool {
        const list = self.functions orelse return true;
        for (list) |p| {
            if (std.mem.eql(u8, p, "*")) return true;
            if (std.mem.eql(u8, p, fn_name)) return true;
        }
        return false;
    }
};

// ---------------------------------------------------------------------------
// On-disk form
// ---------------------------------------------------------------------------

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
    loadLibrary: ?[]const []const u8 = null,
    package: ?[]const u8 = null,
    performInstallOnFirstRun: ?bool = null,
    verifyShortcutsOnRun: ?bool = null,
    autoRun: ?[]const u8 = null,
    pwa: ?bool = null,
    daemon: ?bool = null,
    singleInstance: ?bool = null,
    unloadOnClose: ?bool = null,
    allowedPaths: ?[]const []const u8 = null,
    /// Opt-in built-in filesystem functions. Absent means off.
    builtinFs: ?builtin_fs_mod.Config = null,
    launch: ?LaunchDisk = null,
    permissions: ?PermissionsDisk = null,
    variants: ?std.json.ArrayHashMap(Disk) = null,
};

// ---------------------------------------------------------------------------
// Resolved configuration
// ---------------------------------------------------------------------------

pub const Config = struct {
    appId: ?[]const u8 = null,
    appName: ?[]const u8 = null,
    fileServer: bool = true,
    /// Preferred HTTP port. 0 derives one from the app id (`socket.stablePort`),
    /// so the origin is the same on every launch.
    port: u16 = 8080,
    appDirectory: ?[]const u8 = null,
    launchBrowser: bool = true,
    browser: []const u8 = "auto", // auto|chrome — validated
    loadLibrary: ?[]const []const u8 = null,
    package: ?[]const u8 = null,
    performInstallOnFirstRun: bool = false,
    verifyShortcutsOnRun: bool = false,
    autoRun: ?[]const u8 = null,
    pwa: bool = false,
    daemon: bool = true,
    singleInstance: bool = false,
    unloadOnClose: bool = false,
    allowedPaths: ?[]const []const u8 = null,
    /// Built-in filesystem capability; null (the default) leaves it off.
    builtinFs: ?builtin_fs_mod.Config = null,
    launch: LaunchConfig = .{},
    permissions: PermissionsConfig = .{},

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

    /// Strip `//` line comments and `/* ... */` block comments from JSONC text
    /// while leaving string literals (including escapes like `\"` and `\\`) intact.
    /// Newlines are preserved so parse error line numbers still match the source.
    fn stripJsonComments(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
        var out = try std.ArrayList(u8).initCapacity(allocator, text.len);
        errdefer out.deinit(allocator);

        var i: usize = 0;
        var in_string = false;
        while (i < text.len) {
            const c = text[i];
            if (in_string) {
                try out.append(allocator, c);
                if (c == '\\' and i + 1 < text.len) {
                    i += 1;
                    try out.append(allocator, text[i]);
                } else if (c == '"') {
                    in_string = false;
                }
                i += 1;
                continue;
            }
            if (c == '"') {
                in_string = true;
                try out.append(allocator, c);
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < text.len) {
                if (text[i + 1] == '/') {
                    i += 2;
                    while (i < text.len and text[i] != '\n' and text[i] != '\r') : (i += 1) {}
                    continue;
                }
                if (text[i + 1] == '*') {
                    i += 2;
                    try out.append(allocator, ' ');
                    while (i < text.len) {
                        if (text[i] == '*' and i + 1 < text.len and text[i + 1] == '/') {
                            i += 2;
                            break;
                        }
                        if (text[i] == '\n') try out.append(allocator, '\n');
                        i += 1;
                    } else {
                        return error.UnterminatedComment;
                    }
                    continue;
                }
            }
            try out.append(allocator, c);
            i += 1;
        }
        return out.toOwnedSlice(allocator);
    }

    fn parseDisk(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(Disk) {
        const stripped = try stripJsonComments(allocator, text);
        defer allocator.free(stripped);
        return std.json.parseFromSlice(Disk, allocator, stripped, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
    }

    /// Parse a config and apply layers in order: root object first, then the
    /// requested variant on top (see `applyDisk`). Later layers win per field.
    /// A variant comes from the inline `variants` map if present, otherwise from
    /// a sidecar file named `<stem>.<variant><ext>` next to `file_path`.
    pub fn fromSlice(allocator: std.mem.Allocator, io_opt: ?std.Io, text: []const u8, file_path: ?[]const u8, variant: ?[]const u8) !Config {
        const parsed = try parseDisk(allocator, text);
        errdefer parsed.deinit();

        var c = Config{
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
                            const var_parsed = parseDisk(allocator, var_data) catch null;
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

    /// Merge a `permissions` block from JSON into `p`, one leaf at a time.
    ///
    /// Each `if (x) |v|` only overwrites when the key was present in the JSON.
    /// Missing keys keep whatever is already in `p`, so a variant that sets only
    /// `permissions.csp` does not wipe out the root's `functions` list or sandbox.
    ///
    /// Caveat: `functions` is replaced wholesale, not unioned. Also, a `null`
    /// `functions` means "allow every bridge function" (see
    /// `PermissionsConfig.isFunctionAllowed`), so omitting the key is permissive.
    fn applyPermissionsDisk(p: *PermissionsConfig, pd: PermissionsDisk) void {
        if (pd.functions) |fns| p.functions = fns;
        if (pd.strictOrigin) |so| p.strictOrigin = so;
        if (pd.csp) |c| p.csp = c;
        if (pd.sandbox) |sb| {
            if (sb.enabled) |e| p.sandbox.enabled = e;
            if (sb.allowSubprocess) |as| p.sandbox.allowSubprocess = as;
            if (sb.filesystem) |fs| {
                if (fs.allowRead) |ar| p.sandbox.filesystem.allowRead = ar;
                if (fs.allowWrite) |aw| p.sandbox.filesystem.allowWrite = aw;
            }
            if (sb.network) |net| {
                if (net.allowConnect) |ac| p.sandbox.network.allowConnect = ac;
                if (net.allowBind) |ab| p.sandbox.network.allowBind = ab;
            }
        }
    }

    /// Overlay one parsed JSON layer (the root object, or a variant) onto `c`.
    ///
    /// Background: `Disk` is the on-disk shape. Every field is optional, so
    /// "not in the file" is `null` and can be told apart from a real value.
    /// `Config` is the runtime shape, with defaults for everything. This function
    /// bridges them. It only copies fields that were actually present, so a null
    /// `Disk` field never clobbers a value that is already set.
    ///
    /// The loop is `inline for` over `Disk`'s fields at comptime, so it generates
    /// one copy per field. Adding a field to `Disk` with the same name in `Config`
    /// is enough for it to be picked up. Only the special cases below need code.
    ///
    /// Special cases:
    /// - `variants` is skipped. It is a map of nested layers, not a `Config` field.
    /// - `autoRun`: an empty string means "explicitly off", stored as `null`. This
    ///   is how a variant turns off a root-level `autoRun`, because a plain `null`
    ///   would mean "not specified" and leave the root value in place.
    /// - `permissions` is a nested struct, so it is merged field by field via
    ///   `applyPermissionsDisk` instead of replaced wholesale.
    ///
    /// Lists such as `loadLibrary` and `allowedPaths` are replaced, not merged. A
    /// variant that sets them overrides the root's list entirely.
    fn applyDisk(c: *Config, d: Disk) void {
        inline for (@typeInfo(Disk).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "variants")) continue;
            if (@field(d, name)) |val| {
                if (comptime std.mem.eql(u8, name, "autoRun")) {
                    c.autoRun = if (val.len == 0) null else val;
                } else if (comptime std.mem.eql(u8, name, "permissions")) {
                    applyPermissionsDisk(&c.permissions, val);
                } else if (comptime std.mem.eql(u8, name, "launch")) {
                    if (val.grantArgFiles) |g| c.launch.grantArgFiles = g;
                } else {
                    @field(c, name) = val;
                }
            }
        }
    }

    pub fn validate(self: *const Config) !void {
        if (!std.mem.eql(u8, self.browser, "auto") and
            !std.mem.eql(u8, self.browser, "chrome"))
        {
            return error.InvalidBrowser;
        }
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
        return platform.process.userDataDir(allocator, environ, &.{ "aerogel", "browser" });
    }

    /// Optional helper: write current config back to JSON (typed, no Value)
    pub fn toJson(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        var d: Disk = .{};
        inline for (@typeInfo(Disk).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "variants")) continue;
            if (comptime std.mem.eql(u8, name, "permissions")) {
                // PermissionsDisk is omitted in minimal toJson roundtrip unless configured
                if (self.permissions.functions != null or self.permissions.csp != null or self.permissions.sandbox.enabled) {
                    d.permissions = .{
                        .functions = self.permissions.functions,
                        .strictOrigin = self.permissions.strictOrigin,
                        .csp = self.permissions.csp,
                    };
                }
            } else if (comptime std.mem.eql(u8, name, "launch")) {
                if (self.launch.grantArgFiles != .none) {
                    d.launch = .{ .grantArgFiles = self.launch.grantArgFiles };
                }
            } else {
                @field(d, name) = @field(self, name);
            }
        }
        return std.json.Stringify.valueAlloc(allocator, d, .{ .whitespace = .indent_2 });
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

test "config: launch.grantArgFiles defaults to none and merges variants" {
    const alloc = std.testing.allocator;
    {
        var cfg = try Config.fromSlice(alloc, null, "{}", null, null);
        defer cfg.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.none, cfg.launch.grantArgFiles);
    }
    {
        const json =
            \\{"appId":"demo","launch":{"grantArgFiles":"read"},"variants":{"rw":{"launch":{"grantArgFiles":"read_write"}}}}
        ;
        var cfg = try Config.fromSlice(alloc, null, json, null, null);
        defer cfg.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.read, cfg.launch.grantArgFiles);
        const out = try cfg.toJson(alloc);
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"grantArgFiles\": \"read\"") != null);

        var rw = try Config.fromSlice(alloc, null, json, null, "rw");
        defer rw.deinit();
        try std.testing.expectEqual(LaunchGrantArgFiles.read_write, rw.launch.grantArgFiles);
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
        try std.testing.expectEqual(@import("files/builtin_fs.zig").Access.read, roots[0].access);
        try std.testing.expectEqual(@import("files/builtin_fs.zig").Access.read_write, roots[1].access);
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
