//! A localhost app window. All per-launch strings live in the process arena.
const std = @import("std");
const platform = @import("platform/platform.zig");
const client = @import("daemon/client.zig");
const wrapper = @import("browser/wrapper.zig");
const layer = @import("protocol/layer.zig");
const message = layer.message;
const log_mod = @import("util/log.zig");
const Self = @This();
const Allocator = std.mem.Allocator;

pub const Size = struct { width: u31, height: u31 };
pub const Edge = layer.Edge;
pub const Surface = layer.Surface;
pub const Widget = struct {
    width: u31,
    height: u31,
    layer: layer.Layer = .top,
    anchor: []const Edge = &.{},
    margin: layer.Margin = .{},
    exclusive: i32 = 0,
    keyboard: layer.Keyboard = .none,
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

    /// The window's `chrome-...` app_id follows from its URL, which `id` is the path of.
    pub fn register(rule: Rule, arena: Allocator, id: []const u8) !layer.Register {
        try rule.validate();
        try validateName(id, 100);
        const app_id = try std.fmt.allocPrint(arena, "chrome-localhost__{s}-Default", .{id});
        if (rule.widget) |w| return .{ .window = id, .widget = .{
            .app_id = app_id,
            .layer = w.layer,
            .anchor = w.anchor,
            .size = .{ .width = w.width, .height = w.height },
            .margin = w.margin,
            .exclusive = w.exclusive,
            .keyboard = w.keyboard,
            .output = w.output,
            .control = if (w.popouts) "popout" else null,
            .keys = if (w.transparent) &.{.{ .from = "010302", .to = "00000000" }} else &.{},
        } };
        const s = rule.fixed_size.?;
        return .{ .window = id, .dialog = .{ .app_id = app_id, .width = s.width, .height = s.height } };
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

pub fn popoutHeight(self: Self) ?u31 {
    const rule = self.rule orelse return null;
    const widget = rule.widget orelse return null;
    return if (widget.popouts) widget.height else null;
}

pub fn setPopout(self: Self, surface: Surface) !void {
    const height = self.popoutHeight() orelse return error.PopoutsDisabled;
    if (surface.height < height) return error.InvalidHeight;
    _ = try surface.area();
    try sendEvent(self.socket.?, "resize", layer.Resize{ .window = self.path[1..], .surface = surface });
}

fn sendEvent(socket: []const u8, method: []const u8, params: anytype) !void {
    var buf: [512]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    try platform.ipc.sendWindow(socket, try message.request(fixed.allocator(), null, method, params));
}

// The wrapper path lives until daemon shutdown. The request URL expires after launch.
// Keep the ID inline so cleanup can run even on allocation failure.
pub const Registration = struct {
    socket: []const u8,
    id: [100]u8 = undefined,
    len: usize,

    pub fn release(reg: *const Registration) void {
        sendEvent(reg.socket, "unregister", layer.Unregister{ .window = reg.id[0..reg.len] }) catch {};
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
    const a = arena.allocator();
    const msg = try message.request(a, 1, "register", try rule.register(a, id));
    var reg: Registration = .{ .socket = args[2], .len = id.len };
    @memcpy(reg.id[0..id.len], id);
    const reply = try platform.ipc.registerWindow(a, io, reg.socket, msg);
    const parsed = std.json.parseFromSliceLeaky(message.Reply(message.Empty), a, reply, .{ .ignore_unknown_fields = true }) catch
        return error.WindowProxyVersionMismatch;
    if (parsed.@"error") |e| {
        log_mod.logger.err("md-layer-proxy refused window {s}: {s}", .{ id, e.code });
        return error.WindowRegistrationRejected;
    }
    return reg;
}
