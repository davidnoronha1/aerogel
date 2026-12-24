//! A localhost app window. All per-launch strings live in the process arena.
const std = @import("std");
const platform = @import("platform/platform.zig");
const client = @import("daemon/client.zig");
const wrapper = @import("browser/wrapper.zig");
const log_mod = @import("util/log.zig");
const Self = @This();
const Allocator = std.mem.Allocator;

pub const Size = struct { width: u31, height: u31 };
pub const Edge = enum { top, bottom, left, right };
pub const Widget = struct {
    width: u31,
    height: u31,
    layer: enum { background, bottom, top, overlay } = .top,
    anchor: []const Edge = &.{},
    margin: struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 } = .{},
    exclusive: i32 = 0,
    keyboard: enum { none, on_demand, exclusive } = .none,
    output: ?[]const u8 = null,
    transparent: bool = false,
    popouts: bool = false,
};
pub const Rule = struct {
    widget: ?Widget = null,
    fixed_size: ?Size = null,

    fn validate(rule: Rule) !void {
        if (rule.widget) |w| {
            if (rule.fixed_size != null) return error.ConflictingRoles;
            if (w.output) |output| if (output.len == 0) return error.InvalidOutput;
            var edges: std.EnumSet(Edge) = .{};
            for (w.anchor) |edge| {
                if (edges.contains(edge)) return error.DuplicateAnchor;
                edges.insert(edge);
            }
            if (w.width == 0 and !(edges.contains(.left) and edges.contains(.right))) return error.InvalidWidth;
            if (w.height == 0 and (!(edges.contains(.top) and edges.contains(.bottom)) or w.popouts)) return error.InvalidHeight;
        } else if (rule.fixed_size) |s| {
            if (s.width == 0 or s.height == 0) return error.InvalidSize;
        } else return error.MissingRole;
    }

    pub fn message(rule: Rule, arena: Allocator, id: []const u8) ![]const u8 {
        try rule.validate();
        try validateName(id, 100);
        const app_id = try std.fmt.allocPrint(arena, "chrome-localhost__{s}-Default", .{id});
        if (rule.widget) |w| {
            const Key = struct { from: []const u8, to: []const u8 };
            const keys: []const Key = if (w.transparent) &.{.{ .from = "010302", .to = "00000000" }} else &.{};
            const control: ?[]const u8 = if (w.popouts) "popout" else null;
            return std.json.Stringify.valueAlloc(arena, .{ .op = "register", .id = id, .widget = .{
                .app_id = app_id,
                .layer = w.layer,
                .anchor = w.anchor,
                .size = Size{ .width = w.width, .height = w.height },
                .margin = w.margin,
                .exclusive = w.exclusive,
                .keyboard = w.keyboard,
                .output = w.output,
                .control = control,
                .keys = keys,
            } }, .{ .emit_null_optional_fields = false });
        }
        const s = rule.fixed_size.?;
        return std.json.Stringify.valueAlloc(arena, .{ .op = "register", .id = id, .dialog = .{ .app_id = app_id, .width = s.width, .height = s.height } }, .{});
    }
};

pub const Options = struct {
    name: []const u8,
    widget: ?Widget = null,
    fixed_size: ?Size = null,
    proxy: ?[]const u8 = null,
    allow_fallback: bool = false,
};

arena: Allocator,
path: []const u8,
rule: ?Rule = null,
socket: ?[]const u8 = null,
browser_wrapper: ?[]const u8 = null,

fn validateName(name: []const u8, max: usize) !void {
    if (name.len == 0 or name.len > max) return error.InvalidWindowName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidWindowName;
}

fn findProxy(process: std.process.Init, override: ?[]const u8) ![]const u8 {
    const arena = process.arena.allocator();
    const env = process.environ_map;
    const name = "md-layer-proxy";
    if (override orelse env.get("AEROGEL_LAYER_PROXY")) |p| return platform.process.findProgram(arena, process.io, env.get("PATH"), p);
    const dir = try std.process.executableDirPathAlloc(process.io, arena);
    for ([_][]const u8{ try std.fs.path.join(arena, &.{ dir, name }), name, try std.fs.path.join(arena, &.{ env.get("HOME") orelse "", ".local", "bin", name }) }) |p| {
        return platform.process.findProgram(arena, process.io, env.get("PATH"), p) catch continue;
    }
    return error.ProxyNotFound;
}

pub fn init(process: std.process.Init, opts: Options) !Self {
    try validateName(opts.name, 60);
    const arena = process.arena.allocator();
    var self: Self = .{ .arena = arena, .path = try std.fmt.allocPrint(arena, "/{s}-{s}", .{ opts.name, platform.random.hex16() }) };
    const rule: Rule = .{ .widget = opts.widget, .fixed_size = opts.fixed_size };
    const has_role = opts.widget != null or opts.fixed_size != null;
    if (has_role) try rule.validate();
    const optional = opts.allow_fallback or !has_role;
    if (optional and process.environ_map.get("WAYLAND_DISPLAY") == null) return self;
    const proxy = findProxy(process, opts.proxy) catch |err| {
        if (optional) return self;
        log_mod.logger.err("md-layer-proxy not found (set AEROGEL_LAYER_PROXY or install it next to this program)", .{});
        return err;
    };
    const dir = try platform.ipc.defaultRuntimeDir(arena, process.environ_map);
    self.socket = try std.fs.path.join(arena, &.{ dir, "layer.sock" });
    self.browser_wrapper = try wrapper.formatArgv(arena, &.{ proxy, "--control", self.socket.?, "--" });
    if (has_role) self.rule = rule;
    return self;
}

pub fn options(self: Self, port: u16, token: ?[]const u8) !client.WindowOptions {
    return .{
        .url = try std.fmt.allocPrint(self.arena, "http://localhost:{d}{s}{s}{s}", .{ port, self.path, if (token != null) @as([]const u8, "?k=") else "", token orelse "" }),
        .desktop = self.rule,
        .browser_wrapper = self.browser_wrapper,
        .browser_args = if (self.socket != null) "--disable-gpu" else null,
    };
}

pub const Surface = struct {
    height: u31,
    keyboard: u1,
    x: ?u31 = null,
    y: ?u31 = null,
    w: ?u31 = null,
    h: ?u31 = null,
    pub fn formatUpdate(s: Surface, buf: []u8, id: []const u8) ![]const u8 {
        try validateName(id, 100);
        if (s.height == 0) return error.InvalidHeight;
        if (s.x == null and s.y == null and s.w == null and s.h == null)
            return std.fmt.bufPrint(buf, "@{s} {d} {d}", .{ id, s.height, s.keyboard });
        if (s.x == null or s.y == null or s.w == null or s.h == null or s.w.? == 0 or s.h.? == 0) return error.InvalidRegion;
        return std.fmt.bufPrint(buf, "@{s} {d} {d} {d} {d} {d} {d}", .{ id, s.height, s.keyboard, s.x.?, s.y.?, s.w.?, s.h.? });
    }
};

pub fn popoutHeight(self: Self) ?u31 {
    const rule = self.rule orelse return null;
    const widget = rule.widget orelse return null;
    return if (widget.popouts) widget.height else null;
}

pub fn setPopout(self: Self, surface: Surface) !void {
    const height = self.popoutHeight() orelse return error.PopoutsDisabled;
    if (surface.height < height) return error.InvalidHeight;
    var buf: [256]u8 = undefined;
    try platform.ipc.sendWindow(self.socket.?, try surface.formatUpdate(&buf, self.path[1..]));
}

// The wrapper path lives until daemon shutdown. The request URL expires after launch.
// Keep the ID inline so cleanup can run even on allocation failure.
pub const Registration = struct {
    socket: []const u8,
    id: [100]u8 = undefined,
    len: usize,

    pub fn release(reg: *const Registration) void {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"op\":\"unregister\",\"id\":\"{s}\"}}", .{reg.id[0..reg.len]}) catch unreachable;
        platform.ipc.sendWindow(reg.socket, msg) catch {};
    }
};

pub fn register(allocator: Allocator, io: std.Io, argv: ?[]const []const u8, url: []const u8, rule: Rule) !Registration {
    const args = argv orelse return error.MissingWindowProxy;
    if (args.len != 4 or !std.mem.eql(u8, args[1], "--control") or !std.mem.eql(u8, args[3], "--")) return error.MissingWindowProxy;
    const uri = try std.Uri.parse(url);
    if (uri.host == null or !std.mem.eql(u8, uri.host.?.percent_encoded, "localhost") or uri.path.percent_encoded.len < 2) return error.InvalidDesktopUrl;
    const id = uri.path.percent_encoded[1..];
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const msg = try rule.message(arena.allocator(), id);
    var reg: Registration = .{ .socket = args[2], .len = id.len };
    @memcpy(reg.id[0..id.len], id);
    try platform.ipc.registerWindow(allocator, io, reg.socket, msg);
    return reg;
}
