//! Widget configuration: reads the JSON file described by aerogel's layer.zig and turns it into the
//! rules the translator applies.

const std = @import("std");
const wire = @import("wire.zig");
const schema = @import("layer");

pub const Layer = schema.Layer;

pub const Keyboard = enum(u32) {
    none = wire.zwlr_layer_surface_v1.kb_none,
    exclusive = wire.zwlr_layer_surface_v1.kb_exclusive,
    on_demand = wire.zwlr_layer_surface_v1.kb_on_demand,
};

/// One key colour, as little-endian ARGB8888 words; `to` has premultiplied alpha.
pub const Key = struct { from: u32, to: u32 };

fn parseKey(key: schema.Key) !Key {
    var from: [3]u8 = undefined;
    var to: [4]u8 = undefined;
    if (key.from.len != 2 * from.len or key.to.len != 2 * to.len) return error.InvalidKey;
    _ = try std.fmt.hexToBytes(&from, key.from);
    _ = try std.fmt.hexToBytes(&to, key.to);
    const a: u32 = to[3];
    var out: u32 = a << 24;
    for (to[0..3], [_]u5{ 16, 8, 0 }) |channel, shift| {
        out |= ((channel * a + 127) / 255) << shift;
    }
    return .{ .from = 0xff00_0000 | @as(u32, std.mem.readInt(u24, &from, .big)), .to = out };
}

pub const Rule = struct {
    registration: ?*Registration = null,
    pattern: []const u8,
    is_prefix: bool,
    layer: Layer,
    anchor: u32,
    width: u32,
    height: u32,
    margin_top: i32,
    margin_right: i32,
    margin_bottom: i32,
    margin_left: i32,
    exclusive: i32,
    keyboard: Keyboard,
    output: ?[]const u8,
    /// Path of the datagram socket that resizes this widget (see translator.Request).
    control: ?[]const u8,
    keys: []const Key,

    fn matches(self: *const Rule, app_id: []const u8) bool {
        if (self.is_prefix) {
            return std.mem.startsWith(u8, app_id, self.pattern);
        }
        return std.mem.eql(u8, app_id, self.pattern);
    }

    pub fn stretchedX(self: *const Rule) bool {
        const both = wire.zwlr_layer_surface_v1.anchor_left | wire.zwlr_layer_surface_v1.anchor_right;
        return (self.anchor & both) == both;
    }

    pub fn stretchedY(self: *const Rule) bool {
        const both = wire.zwlr_layer_surface_v1.anchor_top | wire.zwlr_layer_surface_v1.anchor_bottom;
        return (self.anchor & both) == both;
    }
};

pub const DialogSize = struct { width: u31, height: u31 };

pub const max_datagram = 8192;
const max_registrations = 256;

pub const Command = union(schema.Method) {
    register: schema.Register,
    unregister: schema.Unregister,
    resize: schema.Resize,

    /// Its strings live in `arena`.
    pub fn parse(arena: std.mem.Allocator, request: Request) !Command {
        const method = std.meta.stringToEnum(schema.Method, request.method) orelse return error.UnknownMethod;
        switch (method) {
            inline else => |m| return @unionInit(Command, @tagName(m), try std.json.parseFromValueLeaky(
                @FieldType(Command, @tagName(m)),
                arena,
                request.params,
                .{},
            )),
        }
    }
};
pub const Request = schema.message.Request(std.json.Value);

/// The registry owns one reference. Each converted widget holds another until
/// Wayland releases its final object, even if its launch was unregistered.
pub const Registration = struct {
    id: []const u8,
    app_id: []const u8,
    request: []const u8,
    role: union(enum) { widget: Rule, dialog: DialogSize },
    arena: std.heap.ArenaAllocator,
    active: bool = true,
    refs: usize = 1,

    pub fn release(self: *Registration) void {
        self.refs -= 1;
        if (self.refs == 0) {
            var arena = self.arena;
            arena.deinit();
        }
    }
};

pub const Config = struct {
    control_path: ?[]const u8 = null,
    registrations: std.ArrayList(*Registration) = .empty,
    rules: []Rule,
    /// See layer.zig's File.dialogs.
    dialogs: []const []const u8 = (schema.File{}).dialogs,
    arena: std.heap.ArenaAllocator,

    pub fn empty(alloc: std.mem.Allocator) Config {
        return .{
            .rules = &.{},
            .arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *Config) void {
        for (self.registrations.items) |reg| reg.release();
        self.registrations.deinit(self.arena.child_allocator);
        self.arena.deinit();
    }

    pub fn dynamic(alloc: std.mem.Allocator, path: []const u8) Config {
        var cfg = empty(alloc);
        cfg.control_path = path;
        cfg.dialogs = &.{};
        return cfg;
    }

    /// `can_reply` says whether the sender has an address: a launch must wait for its reply.
    pub fn register(self: *Config, wanted: schema.Register, can_reply: bool) !void {
        if (self.control_path == null) return error.StaticConfig;
        if (!can_reply) return error.NoReplyAddress;
        if ((wanted.widget == null) == (wanted.dialog == null)) return error.InvalidRole;
        if (wanted.window.len == 0 or wanted.window.len > 128) return error.InvalidId;
        for (wanted.window) |c| if (c < 33 or c > 126) return error.InvalidId;
        const wanted_app_id = if (wanted.widget) |w| w.app_id else wanted.dialog.?.app_id;
        if (wanted_app_id.len == 0 or wanted_app_id.len > 255 or std.mem.findAny(u8, wanted_app_id, "*\x00") != null)
            return error.InvalidAppId;

        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        var transferred = false;
        defer if (!transferred) arena.deinit();
        const aa = arena.allocator();
        // Kept as text, to compare with a repeated request and to own the strings.
        const request = try std.json.Stringify.valueAlloc(aa, wanted, .{});
        const cmd = try std.json.parseFromSliceLeaky(schema.Register, aa, request, .{});
        const app_id = if (cmd.widget) |w| w.app_id else cmd.dialog.?.app_id;
        for (self.registrations.items) |reg| {
            if (std.mem.eql(u8, reg.request, request)) return;
            if (std.mem.eql(u8, reg.id, cmd.window) or std.mem.eql(u8, reg.app_id, app_id))
                return error.ConflictingRegistration;
        }
        if (self.registrations.items.len >= max_registrations) return error.TooManyRegistrations;

        const reg = try aa.create(Registration);
        const role = if (cmd.widget) |w| blk: {
            if (w.size.width > std.math.maxInt(i32) or w.size.height > std.math.maxInt(i32)) return error.InvalidSize;
            var rule = try compile(aa, w, 0, null);
            rule.registration = reg;
            break :blk @TypeOf(reg.role){ .widget = rule };
        } else blk: {
            const d = cmd.dialog.?;
            if (d.width == 0 or d.height == 0) return error.InvalidSize;
            break :blk @TypeOf(reg.role){ .dialog = .{ .width = d.width, .height = d.height } };
        };
        reg.* = .{ .id = cmd.window, .app_id = app_id, .request = request, .role = role, .arena = arena };
        try self.registrations.append(self.arena.child_allocator, reg);
        transferred = true;
    }

    pub fn unregister(self: *Config, id: []const u8) void {
        for (self.registrations.items, 0..) |reg, i| {
            if (!std.mem.eql(u8, reg.id, id)) continue;
            _ = self.registrations.swapRemove(i);
            reg.active = false;
            reg.release();
            return;
        }
    }

    pub fn hasKeys(self: *const Config) bool {
        // A keyed widget might register after Chromium has bound wl_shm.
        if (self.control_path != null) return true;
        for (self.rules) |r| {
            if (r.keys.len > 0) return true;
        }
        return false;
    }

    /// The control socket to create. All rules that have one share it.
    pub fn controlPath(self: *const Config) ?[]const u8 {
        if (self.control_path) |path| return path;
        for (self.rules) |r| {
            if (r.control) |path| return path;
        }
        return null;
    }

    /// One dynamic registration names one live surface. The registry owns
    /// the only reference while the widget is waiting for that surface.
    pub fn expectsWidget(self: *const Config) bool {
        if (self.rules.len != 0) return true;
        for (self.registrations.items) |reg| {
            if (reg.role == .widget and reg.refs == 1) return true;
        }
        return false;
    }

    pub fn match(self: *const Config, app_id: []const u8) ?*const Rule {
        for (self.registrations.items) |reg| {
            if (reg.role == .widget and reg.refs == 1 and std.mem.eql(u8, reg.app_id, app_id)) return &reg.role.widget;
        }
        for (self.rules) |*r| {
            if (r.matches(app_id)) return r;
        }
        return null;
    }

    /// The size to hold a dialog window at, or null if `app_id` names no dialog.
    pub fn dialogSize(self: *const Config, app_id: []const u8) ?DialogSize {
        for (self.registrations.items) |reg| {
            if (reg.role == .dialog and std.mem.eql(u8, reg.app_id, app_id)) return reg.role.dialog;
        }
        for (self.dialogs) |prefix| {
            const rest = std.mem.cutPrefix(u8, app_id, prefix) orelse continue;
            const size = rest[0 .. std.mem.findScalar(u8, rest, '-') orelse rest.len];
            const width, const height = std.mem.cutScalar(u8, size, 'x') orelse continue;
            const w = std.fmt.parseInt(u31, width, 10) catch continue;
            const h = std.fmt.parseInt(u31, height, 10) catch continue;
            if (w > 0 and h > 0) return .{ .width = w, .height = h };
        }
        return null;
    }

    pub const ErrBuf = struct {
        buf: [256]u8 = @splat(0),
        len: usize = 0,

        pub fn slice(self: *const ErrBuf) []const u8 {
            return self.buf[0..self.len];
        }

        fn set(self: *ErrBuf, comptime fmt: []const u8, args: anytype) void {
            const s = std.fmt.bufPrint(&self.buf, fmt, args) catch return;
            self.len = s.len;
        }
    };

    pub fn parse(alloc: std.mem.Allocator, text: []const u8, err_out: ?*ErrBuf) !Config {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var scanner = std.json.Scanner.initCompleteInput(aa, text);
        var diag: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&diag);
        const file = std.json.parseFromTokenSourceLeaky(schema.File, aa, &scanner, .{
            .allocate = .alloc_always,
        }) catch |err| {
            if (err_out) |eb| describe(eb, err, text, &diag);
            return err;
        };

        const rules = try aa.alloc(Rule, file.widgets.len);
        for (rules, file.widgets, 0..) |*rule, widget, i| {
            // Preserve file validation. Runtime callers can explicitly request
            // an unanchored, centered layer surface with a fixed size.
            if (widget.anchor.len == 0) {
                if (err_out) |eb| eb.set("widgets[{d}]: anchor cannot be empty", .{i});
                return error.InvalidConfig;
            }
            rule.* = try compile(aa, widget, i, err_out);
        }
        return .{ .rules = rules, .dialogs = file.dialogs, .arena = arena };
    }

    /// Say where the JSON is wrong, quoting the last string read: the unknown field, the bad
    /// value, or the name of the field holding it.
    fn describe(eb: *ErrBuf, err: anyerror, text: []const u8, diag: *const std.json.Diagnostics) void {
        const line = diag.getLine();
        const column = diag.getColumn();
        if (err == error.MissingField) {
            eb.set("line {d}, column {d}: missing required field (a widget's app_id, or a key's from or to)", .{ line, column });
            return;
        }
        const read = text[0..@min(text.len, diag.getByteOffset())];
        if (std.mem.findScalarLast(u8, read, '"')) |end| {
            if (std.mem.findScalarLast(u8, read[0..end], '"')) |start| {
                eb.set("line {d}, column {d}: {s} at \"{s}\"", .{ line, column, @errorName(err), read[start + 1 .. end] });
                return;
            }
        }
        eb.set("line {d}, column {d}: {s}", .{ line, column, @errorName(err) });
    }

    /// Check what the types can't, and convert to protocol values.
    fn compile(arena: std.mem.Allocator, w: schema.Widget, index: usize, err_out: ?*ErrBuf) !Rule {
        const fail = struct {
            fn fail(eb: ?*ErrBuf, i: usize, comptime message: []const u8, err: anyerror) anyerror {
                if (eb) |e| e.set("widgets[{d}]: " ++ message, .{i});
                return err;
            }
        }.fail;

        if (w.app_id.len == 0) return fail(err_out, index, "app_id cannot be empty", error.InvalidConfig);
        if (w.output) |o| {
            if (o.len == 0) return fail(err_out, index, "output cannot be empty", error.InvalidConfig);
        }
        if (w.control) |c| {
            if (c.len == 0) return fail(err_out, index, "control cannot be empty", error.InvalidConfig);
        }
        if (w.keys.len > schema.max_keys) return fail(err_out, index, "too many keys", error.InvalidConfig);

        const is_prefix = std.mem.endsWith(u8, w.app_id, "*");
        const ls = wire.zwlr_layer_surface_v1;
        var anchor: u32 = 0;
        for (w.anchor) |edge| {
            anchor |= switch (edge) {
                .top => ls.anchor_top,
                .bottom => ls.anchor_bottom,
                .left => ls.anchor_left,
                .right => ls.anchor_right,
            };
        }

        const keys = try arena.alloc(Key, w.keys.len);
        for (keys, w.keys) |*out, key| {
            out.* = parseKey(key) catch
                return fail(err_out, index, "invalid key colour (from is RRGGBB, to is RRGGBBAA)", error.InvalidConfig);
        }

        const rule: Rule = .{
            .pattern = if (is_prefix) w.app_id[0 .. w.app_id.len - 1] else w.app_id,
            .is_prefix = is_prefix,
            .layer = w.layer,
            .anchor = anchor,
            .width = w.size.width,
            .height = w.size.height,
            .margin_top = w.margin.top,
            .margin_right = w.margin.right,
            .margin_bottom = w.margin.bottom,
            .margin_left = w.margin.left,
            .exclusive = w.exclusive,
            .keyboard = switch (w.keyboard) {
                .none => .none,
                .on_demand => .on_demand,
                .exclusive => .exclusive,
            },
            .output = w.output,
            .control = w.control,
            .keys = keys,
        };

        if (rule.width == 0 and !rule.stretchedX()) {
            return fail(err_out, index, "size width cannot be 0 unless anchor includes both left and right", error.UnstretchedZeroWidth);
        }
        if (rule.height == 0 and !rule.stretchedY()) {
            return fail(err_out, index, "size height cannot be 0 unless anchor includes both top and bottom", error.UnstretchedZeroHeight);
        }
        return rule;
    }
};
