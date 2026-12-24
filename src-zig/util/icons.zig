const std = @import("std");
const Allocator = std.mem.Allocator;

const max_file_bytes = 512 * 1024;

/// Best first: the bar shows icons at 18 to 24 px, on screens of up to twice the density.
const sizes = [_][]const u8{
    "scalable", "48x48", "36x36", "32x32", "24x24", "22x22", "64x64", "96x96", "128x128", "256x256", "16x16",
};
const categories = [_][]const u8{
    "apps", "status", "panel", "devices", "actions", "categories", "emblems", "places", "mimetypes",
};

/// Finds icon files by name. Never changes after `init`, so any thread may use it.
pub const Icons = struct {
    io: std.Io,
    /// Where `.desktop` files are.
    app_dirs: []const []const u8,
    /// Folders of themes; some also hold icons themselves.
    icon_dirs: []const []const u8,
    themes: []const []const u8,

    /// Everything lives in `arena`.
    pub fn init(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Icons {
        var app_dirs: std.ArrayList([]const u8) = .empty;
        var icon_dirs: std.ArrayList([]const u8) = .empty;
        const data_home = setting(env, "XDG_DATA_HOME") orelse try underHome(arena, env, ".local/share");
        const data_dirs = setting(env, "XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
        var bases = std.mem.tokenizeScalar(u8, try std.mem.join(arena, ":", &.{ data_home, data_dirs }), ':');
        while (bases.next()) |base| {
            try app_dirs.append(arena, try std.fs.path.join(arena, &.{ base, "applications" }));
            try icon_dirs.append(arena, try std.fs.path.join(arena, &.{ base, "icons" }));
        }
        try icon_dirs.append(arena, "/usr/share/pixmaps");

        var themes: std.ArrayList([]const u8) = .empty;
        if (try gtkTheme(arena, io, env)) |theme| try themes.append(arena, theme);
        try themes.appendSlice(arena, &.{ "Papirus", "Papirus-Dark", "Adwaita", "breeze", "breeze-dark", "Yaru", "hicolor" });

        return .{ .io = io, .app_dirs = app_dirs.items, .icon_dirs = icon_dirs.items, .themes = themes.items };
    }

    /// The icon called `name`, or in the file `name`, as a `data:` URL. `own_dir` is an
    /// application's own icon folder, searched first; it can be empty.
    pub fn find(self: *const Icons, allocator: Allocator, name: []const u8, own_dir: []const u8) ?[]u8 {
        if (name.len == 0 or std.mem.indexOf(u8, name, "..") != null) return null;
        if (std.fs.path.isAbsolute(name)) return self.load(allocator, .cwd(), name);
        if (own_dir.len > 0) {
            if (self.inTheme(allocator, own_dir, "", name)) |url| return url;
            if (self.inFolders(allocator, &.{own_dir}, name)) |url| return url;
        }
        return self.inFolders(allocator, self.icon_dirs, name);
    }

    /// In the themes in `dirs`, or else directly in one of those.
    fn inFolders(self: *const Icons, allocator: Allocator, dirs: []const []const u8, name: []const u8) ?[]u8 {
        for (self.themes) |theme| {
            for (dirs) |dir| if (self.inTheme(allocator, dir, theme, name)) |url| return url;
        }
        for (dirs) |path| {
            var dir = std.Io.Dir.cwd().openDir(self.io, path, .{}) catch continue;
            defer dir.close(self.io);
            if (self.inDir(allocator, dir, name)) |url| return url;
        }
        return null;
    }

    /// In the folders `<size>/<category>` of a theme. Most of those don't exist, which opening them
    /// one level at a time finds out early.
    fn inTheme(self: *const Icons, allocator: Allocator, dir: []const u8, theme: []const u8, name: []const u8) ?[]u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, theme }) catch return null;
        var theme_dir = std.Io.Dir.cwd().openDir(self.io, path, .{}) catch return null;
        defer theme_dir.close(self.io);
        for (sizes) |size| {
            var size_dir = theme_dir.openDir(self.io, size, .{}) catch continue;
            defer size_dir.close(self.io);
            for (categories) |category| {
                var category_dir = size_dir.openDir(self.io, category, .{}) catch continue;
                defer category_dir.close(self.io);
                if (self.inDir(allocator, category_dir, name)) |url| return url;
            }
        }
        return null;
    }

    /// `name` may have its extension already.
    fn inDir(self: *const Icons, allocator: Allocator, dir: std.Io.Dir, name: []const u8) ?[]u8 {
        for ([_][]const u8{ ".svg", ".png", "" }) |extension| {
            var buf: [std.fs.max_name_bytes]u8 = undefined;
            const file = std.fmt.bufPrint(&buf, "{s}{s}", .{ name, extension }) catch return null;
            if (self.load(allocator, dir, file)) |url| return url;
        }
        return null;
    }

    /// Null if it can't be read, is empty or too large, or isn't an image.
    fn load(self: *const Icons, allocator: Allocator, dir: std.Io.Dir, path: []const u8) ?[]u8 {
        const mime = mimeForIconPath(path) orelse return null;
        const bytes = dir.readFileAlloc(self.io, path, allocator, .limited(max_file_bytes)) catch return null;
        defer allocator.free(bytes);
        return if (bytes.len == 0) null else encodeDataUrl(allocator, mime, bytes) catch null;
    }

    /// What the `.desktop` file of the application `app_id` calls its icon.
    fn desktopIcon(self: *const Icons, arena: Allocator, app_id: []const u8) !?[]const u8 {
        const exact = try std.fmt.allocPrint(arena, "{s}.desktop", .{app_id});
        const lower = try std.ascii.allocLowerString(arena, exact);
        for (self.app_dirs) |dir| {
            for ([_][]const u8{ exact, lower }) |file| {
                const text = self.desktopFile(arena, dir, file) orelse continue;
                const icon = parseIniValue(text, "Desktop Entry", "Icon") orelse continue;
                if (icon.len > 0) return icon;
            }
        }
        // Any other file may say that its windows have this app_id.
        for (self.app_dirs) |path| {
            var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var it = dir.iterate();
            while (it.next(self.io) catch null) |entry| {
                if (!std.mem.endsWith(u8, entry.name, ".desktop")) continue;
                const text = self.desktopFile(arena, path, entry.name) orelse continue;
                if (parseDesktopEntry(text, app_id)) |icon| return icon;
            }
        }
        return null;
    }

    fn desktopFile(self: *const Icons, arena: Allocator, dir: []const u8, name: []const u8) ?[]u8 {
        const path = std.fs.path.join(arena, &.{ dir, name }) catch return null;
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(64 * 1024)) catch null;
    }
};

/// The icons of applications, each looked up once. For one thread.
pub const AppIcons = struct {
    allocator: Allocator,
    icons: *const Icons,
    /// Null: it has none.
    known: std.StringHashMapUnmanaged(?[]u8) = .empty,

    pub fn deinit(self: *AppIcons) void {
        var it = self.known.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |url| self.allocator.free(url);
        }
        self.known.deinit(self.allocator);
    }

    /// As a `data:` URL, valid until `deinit`.
    pub fn get(self: *AppIcons, app_id: []const u8) ?[]const u8 {
        if (app_id.len == 0) return null;
        if (self.known.get(app_id)) |url| return url;
        const url = self.lookUp(app_id) catch null;
        self.remember(app_id, url) catch {
            if (url) |u| self.allocator.free(u);
            return null;
        };
        return url;
    }

    fn remember(self: *AppIcons, app_id: []const u8, url: ?[]u8) !void {
        const key = try self.allocator.dupe(u8, app_id);
        errdefer self.allocator.free(key);
        try self.known.put(self.allocator, key, url);
    }

    fn lookUp(self: *AppIcons, app_id: []const u8) !?[]u8 {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        if (try self.icons.desktopIcon(arena.allocator(), app_id)) |name| {
            if (self.icons.find(self.allocator, name, "")) |url| return url;
        }
        return self.icons.find(self.allocator, app_id, "");
    }
};

/// A variable that is set and not empty.
fn setting(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = env.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

/// Empty if there is no home.
fn underHome(arena: Allocator, env: *const std.process.Environ.Map, sub_path: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ setting(env, "HOME") orelse return "", sub_path });
}

fn gtkTheme(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[]const u8 {
    const config = setting(env, "XDG_CONFIG_HOME") orelse try underHome(arena, env, ".config");
    const path = try std.fs.path.join(arena, &.{ config, "gtk-3.0", "settings.ini" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024)) catch return null;
    const name = parseIniValue(text, "Settings", "gtk-icon-theme-name") orelse return null;
    return if (name.len > 0) name else null;
}

pub fn parseIniValue(text: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            in_section = std.mem.eql(u8, line[1 .. line.len - 1], section);
            continue;
        }
        if (!in_section) continue;
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const k = std.mem.trim(u8, line[0..eq], " \t");
            if (std.mem.eql(u8, k, key)) {
                return std.mem.trim(u8, line[eq + 1 ..], " \t");
            }
        }
    }
    return null;
}

/// If `text` has StartupWMClass matching `app_id` (case-insensitive), return its Icon= slice.
pub fn parseDesktopEntry(text: []const u8, app_id: []const u8) ?[]const u8 {
    const wm_class = parseIniValue(text, "Desktop Entry", "StartupWMClass") orelse return null;
    if (!std.ascii.eqlIgnoreCase(wm_class, app_id)) return null;
    const icon = parseIniValue(text, "Desktop Entry", "Icon") orelse return null;
    return if (icon.len > 0) icon else null;
}

fn mimeForIconPath(path: []const u8) ?[]const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".svg")) return "image/svg+xml";
    if (std.ascii.endsWithIgnoreCase(path, ".png")) return "image/png";
    if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg")) return "image/jpeg";
    if (std.ascii.endsWithIgnoreCase(path, ".webp")) return "image/webp";
    return null;
}

pub fn encodeDataUrl(allocator: Allocator, mime: []const u8, bytes: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(bytes.len);
    const prefix = try std.fmt.allocPrint(allocator, "data:{s};base64,", .{mime});
    defer allocator.free(prefix);
    const out = try allocator.alloc(u8, prefix.len + b64_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = enc.encode(out[prefix.len..], bytes);
    return out;
}
