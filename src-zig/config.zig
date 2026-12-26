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
    requireDaemon: ?bool = null,
    preferLayerProxy: ?bool = null,
};

pub const LaunchConfig = struct {
    grantArgFiles: LaunchGrantArgFiles = .none,
    /// Fail rather than starting a standalone browser when the daemon is unavailable.
    requireDaemon: bool = false,
    /// Use md-layer-proxy when autostarting on Wayland, if available.
    preferLayerProxy: bool = false,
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
    requirePwa: ?bool = null,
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
    /// Daemon launches must open a standalone PWA or report an error.
    requirePwa: bool = false,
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
    pub fn stripJsonComments(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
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
                    if (val.requireDaemon) |v| c.launch.requireDaemon = v;
                    if (val.preferLayerProxy) |v| c.launch.preferLayerProxy = v;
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
                const launch = self.launch;
                if (launch.grantArgFiles != .none or launch.requireDaemon or launch.preferLayerProxy) {
                    d.launch = .{
                        .grantArgFiles = if (launch.grantArgFiles == .none) null else launch.grantArgFiles,
                        .requireDaemon = if (launch.requireDaemon) true else null,
                        .preferLayerProxy = if (launch.preferLayerProxy) true else null,
                    };
                }
            } else {
                @field(d, name) = @field(self, name);
            }
        }
        return std.json.Stringify.valueAlloc(allocator, d, .{ .whitespace = .indent_2 });
    }
};
