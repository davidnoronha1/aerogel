//! Pure Wayland message translator (bytes in, bytes out, no I/O).
//!
//! Turns matching xdg_toplevel windows into zwlr_layer_surface_v1 panels by
//! reusing the client's own object IDs (A = xdg_surface -> zwlr_layer_shell_v1,
//! B = xdg_toplevel -> zwlr_layer_surface_v1, D = decoration -> wl_region).
//! Every other object and protocol passes through untouched.

const std = @import("std");
const wire = @import("wire.zig");
const layer = @import("layer");
const config_mod = @import("config.zig");
const Keyer = @import("keyer.zig").Keyer;

const hold_timeout_ms: u64 = 100;
const max_synth_serials: usize = 64;
const synth_serial_base: u32 = 0xF000_0001;
/// Larger than any output; the compositor clips input regions to the surface.
const region_huge: i32 = 1 << 20;
const max_surface_height: u32 = 4096;

const Rect = layer.Surface.Rect;

const LogFn = *const fn (ctx: ?*anyopaque, msg: []const u8) void;

const Global = struct {
    name: u32,
    version: u32,
};

const WidgetState = struct {
    shell_id: u32, // client's A (xdg_surface -> zwlr_layer_shell_v1)
    surface_id: u32, // client's B (xdg_toplevel -> zwlr_layer_surface_v1)
    wl_surface_id: u32,
    ls_version: u32,
    rule: *const config_mod.Rule,
    ref_count: u8 = 2, // 1 each for A, B and the wl_surface; freed on delete_id when 0
    /// The wl_region standing in for the decoration, reused to hold the input region.
    region_id: ?u32 = null,
    /// Buffer attached since the last commit (0 detaches).
    pending_buffer: ?u32 = null,
    mapped: bool = false,
    /// A frame with a key colour has been seen, so the page has painted.
    painted: bool = false,
    input_region_set: bool = false,
    configured: bool = false,
    last_w: u32 = 0,
    last_h: u32 = 0,
    synth_buf: [max_synth_serials]u32 = undefined,
    /// Unanswered synthetic configure serials, oldest first; backed by `synth_buf`.
    synth_serials: std.ArrayList(u32) = .empty,

    fn addSynthSerial(self: *WidgetState, serial: u32) void {
        // Drop the oldest entry when full.
        if (self.synth_serials.items.len == max_synth_serials) _ = self.synth_serials.orderedRemove(0);
        self.synth_serials.appendAssumeCapacity(serial);
    }

    fn takeSynthSerial(self: *WidgetState, serial: u32) bool {
        const i = std.mem.findScalar(u32, self.synth_serials.items, serial) orelse return false;
        _ = self.synth_serials.orderedRemove(i);
        return true;
    }
};

const Toplevel = struct {
    wl_surface_id: u32,
    has_app_id: bool = false,
};

const ObjectInfo = union(enum) {
    wl_registry,
    wl_compositor,
    wl_output,
    wl_seat,
    wl_shm,
    wl_shm_pool,
    wl_buffer,
    wl_surface: *WidgetState, // a widget's surface
    hidden_surface, // the wl_surface of a window that `hide` took off the screen
    wl_keyboard,
    wl_pointer,
    xdg_wm_base,
    xdg_surface: u32, // its wl_surface
    xdg_toplevel: Toplevel,
    dialog, // a toplevel held at the size its app_id gives
    xdg_popup,
    decoration_manager,
    layer_shell: *WidgetState, // A
    layer_surface: *WidgetState, // B
    fake_decoration, // D (backed by wl_region)
};

const OutputEntry = struct {
    id: u32,
    name: []u8,
};

const Decision = union(enum) {
    normal,
    widget: *const config_mod.Rule,
};

const HoldState = struct {
    start_ms: u64,
    xdg_surface_id: u32,
    wl_surface_id: u32,
    toplevel_id: ?u32 = null,
    get_toplevel_offset: usize = 0,
};

pub const Error = wire.Error || error{OutOfMemory};

pub const Translator = struct {
    alloc: std.mem.Allocator,
    config: *const config_mod.Config,
    log_fn: ?LogFn = null,
    log_ctx: ?*anyopaque = null,

    // Stream reassembly buffers (partial trailing message bytes only).
    c2s_partial: std.ArrayList(u8) = .empty,
    s2c_partial: std.ArrayList(u8) = .empty,

    // Held client messages while deciding whether a new xdg_surface is a widget.
    hold: ?HoldState = null,
    hold_buf: std.ArrayList(u8) = .empty,

    // Tracked globals and objects.
    layer_shell_global: ?Global = null,
    wl_registry_id: ?u32 = null,
    wl_compositor_id: ?u32 = null,
    objects: std.AutoHashMapUnmanaged(u32, ObjectInfo) = .empty,
    outputs: std.ArrayList(OutputEntry) = .empty,

    // Synthetic configure serial generator.
    next_synth_serial: u32 = synth_serial_base,

    /// Fed from startup in dynamic mode because a later widget can request key colours.
    keyer: Keyer,

    pub fn init(alloc: std.mem.Allocator, config: *const config_mod.Config) Translator {
        return .{
            .alloc = alloc,
            .config = config,
            .keyer = .init(alloc),
        };
    }

    pub fn deinit(self: *Translator) void {
        self.keyer.deinit();
        self.c2s_partial.deinit(self.alloc);
        self.s2c_partial.deinit(self.alloc);
        self.hold_buf.deinit(self.alloc);
        var it = self.objects.valueIterator();
        while (it.next()) |val| {
            self.releaseWidgetRef(val.*);
        }
        self.objects.deinit(self.alloc);
        for (self.outputs.items) |o| {
            self.alloc.free(o.name);
        }
        self.outputs.deinit(self.alloc);
    }

    fn log(self: *const Translator, comptime fmt: []const u8, args: anytype) void {
        const f = self.log_fn orelse return;
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        f(self.log_ctx, s);
    }

    fn releaseWidgetRef(self: *Translator, info: ObjectInfo) void {
        const ws = switch (info) {
            .layer_shell, .layer_surface, .wl_surface => |w| w,
            else => return,
        };
        ws.ref_count -= 1;
        if (ws.ref_count == 0) {
            if (ws.rule.registration) |reg| reg.release();
            self.alloc.destroy(ws);
        }
    }

    fn putObject(self: *Translator, id: u32, info: ObjectInfo) !void {
        if (self.objects.fetchRemove(id)) |old| {
            self.releaseWidgetRef(old.value);
        }
        try self.objects.put(self.alloc, id, info);
    }

    fn removeObject(self: *Translator, id: u32) void {
        if (self.objects.fetchRemove(id)) |old| {
            if (old.value == .wl_output) {
                self.removeOutputName(id);
            }
            if (self.wl_registry_id == id) self.wl_registry_id = null;
            if (self.wl_compositor_id == id) self.wl_compositor_id = null;
            self.releaseWidgetRef(old.value);
        }
    }

    fn removeOutputName(self: *Translator, id: u32) void {
        var i: usize = 0;
        while (i < self.outputs.items.len) {
            if (self.outputs.items[i].id == id) {
                self.alloc.free(self.outputs.items[i].name);
                _ = self.outputs.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn setOutputName(self: *Translator, id: u32, name: []const u8) !void {
        for (self.outputs.items) |*o| {
            if (o.id == id) {
                const dup = try self.alloc.dupe(u8, name);
                self.alloc.free(o.name);
                o.name = dup;
                return;
            }
        }
        const dup = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(dup);
        try self.outputs.append(self.alloc, .{ .id = id, .name = dup });
    }

    fn findOutputId(self: *const Translator, name: ?[]const u8) u32 {
        const want = name orelse return 0;
        for (self.outputs.items) |o| {
            if (std.mem.eql(u8, o.name, want)) return o.id;
        }
        return 0;
    }

    /// Returns milliseconds remaining until the active hold times out, or null
    /// if not holding. Returns 0 when already expired.
    pub fn holdRemainingMs(self: *const Translator, now_ms: u64) ?u64 {
        const h = self.hold orelse return null;
        if (now_ms >= h.start_ms and now_ms - h.start_ms >= hold_timeout_ms) return 0;
        if (now_ms < h.start_ms) return hold_timeout_ms;
        return hold_timeout_ms - (now_ms - h.start_ms);
    }

    /// Release an active hold as a normal window (used on timeout or client EOF).
    pub fn expireHold(
        self: *Translator,
        now_ms: u64,
        c2s_out: *std.ArrayList(u8),
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        if (self.hold == null) return;
        self.log("hold timeout/eof -> normal window", .{});
        try self.resolveHold(.normal, now_ms, c2s_out, s2c_out);
    }

    /// Feed raw bytes from client -> server. Translated client requests are
    /// appended to `c2s_out`; any synthetic server events (e.g. decoration
    /// configure, repeated maximize/fullscreen configure) are appended to
    /// `s2c_out`.
    pub fn feedClient(
        self: *Translator,
        data: []const u8,
        now_ms: u64,
        c2s_out: *std.ArrayList(u8),
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        // If a hold timed out before new bytes arrived, flush it first.
        if (self.hold) |h| {
            if (now_ms >= h.start_ms and now_ms - h.start_ms >= hold_timeout_ms) {
                try self.resolveHold(.normal, now_ms, c2s_out, s2c_out);
            }
        }

        try self.forEachMessage(&self.c2s_partial, data, ingestClientMsg, .{ now_ms, c2s_out, s2c_out });
    }

    /// Feed raw bytes from server -> client. Translated events are appended to
    /// `s2c_out`.
    pub fn feedServer(
        self: *Translator,
        data: []const u8,
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        try self.forEachMessage(&self.s2c_partial, data, processServerMsg, .{s2c_out});
    }

    /// Call `handle(self, msg, header, args...)` for each whole message of the stream,
    /// keeping a trailing partial one in `partial` for the next call.
    fn forEachMessage(
        self: *Translator,
        partial: *std.ArrayList(u8),
        data: []const u8,
        comptime handle: anytype,
        args: anytype,
    ) Error!void {
        // Fast path: nothing buffered, process directly from `data`.
        const buffered = partial.items.len > 0;
        if (buffered) try partial.appendSlice(self.alloc, data);
        const src: []const u8 = if (buffered) partial.items else data;

        var messages: wire.Messages = .{ .buf = src };
        while (try messages.next()) |m| try @call(.auto, handle, .{ self, m.bytes, m.header } ++ args);

        if (buffered) {
            partial.replaceRangeAssumeCapacity(0, messages.pos, &.{});
        } else {
            try partial.appendSlice(self.alloc, src[messages.pos..]);
        }
    }

    fn ingestClientMsg(
        self: *Translator,
        msg: []const u8,
        hdr: wire.Header,
        now_ms: u64,
        c2s_out: *std.ArrayList(u8),
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        if (self.hold != null) {
            const msg_off = self.hold_buf.items.len;
            try self.hold_buf.appendSlice(self.alloc, msg);
            const decision = try self.inspectHeldMsg(msg, hdr, msg_off);
            if (decision) |d| {
                try self.resolveHold(d, now_ms, c2s_out, s2c_out);
            }
            return;
        }

        if (try self.maybeStartHold(msg, hdr, now_ms)) return;
        try self.processClientMsg(msg, hdr, c2s_out, s2c_out);
    }

    fn canConvertWidgets(self: *const Translator) bool {
        return self.layer_shell_global != null and
            self.wl_registry_id != null;
    }

    fn maybeStartHold(self: *Translator, msg: []const u8, hdr: wire.Header, now_ms: u64) Error!bool {
        if (hdr.opcode != wire.xdg_wm_base.req_get_xdg_surface) return false;
        const obj = self.objects.get(hdr.object_id) orelse return false;
        if (obj != .xdg_wm_base or !self.canConvertWidgets() or !self.config.expectsWidget()) return false;

        var r = try wire.Reader.init(msg);
        const xdg_surface_id = try r.readU32();
        const wl_surface_id = try r.readU32();

        // hold_buf is empty here, so get_xdg_surface is at offset 0.
        try self.hold_buf.appendSlice(self.alloc, msg);
        self.hold = .{
            .start_ms = now_ms,
            .xdg_surface_id = xdg_surface_id,
            .wl_surface_id = wl_surface_id,
        };
        self.log("hold xdg_surface#{d} (wl_surface#{d})", .{ xdg_surface_id, wl_surface_id });
        return true;
    }

    fn inspectHeldMsg(self: *Translator, msg: []const u8, hdr: wire.Header, msg_off: usize) Error!?Decision {
        var h = &self.hold.?;

        // Track get_toplevel on the held xdg_surface; get_popup resolves to normal.
        if (hdr.object_id == h.xdg_surface_id) {
            if (hdr.opcode == wire.xdg_surface.req_get_toplevel) {
                var r = try wire.Reader.init(msg);
                h.toplevel_id = try r.readU32();
                h.get_toplevel_offset = msg_off;
                return null;
            }
            if (hdr.opcode == wire.xdg_surface.req_get_popup) {
                self.log("xdg_surface#{d} -> normal popup", .{h.xdg_surface_id});
                return .normal;
            }
        }

        // set_app_id decides widget vs normal window.
        if (h.toplevel_id) |tid| {
            if (hdr.object_id == tid and hdr.opcode == wire.xdg_toplevel.req_set_app_id) {
                var r = try wire.Reader.init(msg);
                const app_id = (try r.readString()) orelse "";
                if (self.config.match(app_id)) |rule| {
                    if (self.canConvertWidgets()) {
                        self.log("app_id '{s}' matched -> widget (A={d} B={d})", .{ app_id, h.xdg_surface_id, tid });
                        return .{ .widget = rule };
                    }
                }
                self.log("app_id '{s}' -> normal window", .{app_id});
                return .normal;
            }
        }

        // First commit of that surface releases as normal window.
        if (hdr.object_id == h.wl_surface_id and hdr.opcode == wire.wl_surface.req_commit) {
            self.log("wl_surface#{d} commit before app_id -> normal", .{h.wl_surface_id});
            return .normal;
        }

        // wl_display.sync releases immediately to prevent deadlock.
        if (hdr.object_id == wire.wl_display_id and hdr.opcode == wire.wl_display.req_sync) {
            self.log("wl_display.sync while holding -> normal", .{});
            return .normal;
        }

        return null;
    }

    fn resolveHold(
        self: *Translator,
        decision: Decision,
        now_ms: u64,
        c2s_out: *std.ArrayList(u8),
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        const h = self.hold.?;
        self.hold = null;

        // Swap out hold_buf so replay can cleanly start a new hold for a
        // subsequent xdg_surface appearing later in the same buffer.
        var saved = self.hold_buf;
        self.hold_buf = .empty;
        defer saved.deinit(self.alloc);

        switch (decision) {
            .widget => |rule| {
                const tid = h.toplevel_id orelse return error.MalformedMessage;
                const ls = self.layer_shell_global orelse return error.MalformedMessage;
                const reg_id = self.wl_registry_id orelse return error.MalformedMessage;
                const ls_ver = @min(ls.version, wire.zwlr_layer_shell_v1.max_version);

                const ws = try self.alloc.create(WidgetState);
                ws.* = .{
                    .shell_id = h.xdg_surface_id,
                    .surface_id = tid,
                    .wl_surface_id = h.wl_surface_id,
                    .ls_version = ls_ver,
                    .rule = rule,
                    .ref_count = 0,
                };
                ws.synth_serials = .initBuffer(&ws.synth_buf);
                var owns_ws = true;
                errdefer if (owns_ws) self.alloc.destroy(ws);
                try self.putObject(h.xdg_surface_id, .{ .layer_shell = ws });
                if (rule.registration) |reg| reg.refs += 1;
                ws.ref_count = 1;
                owns_ws = false;
                try self.putObject(tid, .{ .layer_surface = ws });
                ws.ref_count = 2;
                if (rule.control != null or rule.keys.len > 0) {
                    try self.putObject(h.wl_surface_id, .{ .wl_surface = ws });
                    ws.ref_count = 3;
                }

                // wl_registry.bind(layer_shell_name, "zwlr_layer_shell_v1", ls_ver, A)
                {
                    const s = try wire.beginMessage(c2s_out, self.alloc, reg_id, wire.wl_registry.req_bind);
                    try wire.writeU32(c2s_out, self.alloc, ls.name);
                    try wire.writeString(c2s_out, self.alloc, wire.zwlr_layer_shell_v1.interface_name);
                    try wire.writeU32(c2s_out, self.alloc, ls_ver);
                    try wire.writeU32(c2s_out, self.alloc, h.xdg_surface_id);
                    wire.endMessage(c2s_out, s);
                }
                // A.get_layer_surface(B, wl_surface, output or null, layer, "md-widget")
                {
                    const out_id = self.findOutputId(rule.output);
                    const s = try wire.beginMessage(c2s_out, self.alloc, h.xdg_surface_id, wire.zwlr_layer_shell_v1.req_get_layer_surface);
                    try wire.writeU32(c2s_out, self.alloc, tid);
                    try wire.writeU32(c2s_out, self.alloc, h.wl_surface_id);
                    try wire.writeU32(c2s_out, self.alloc, out_id);
                    try wire.writeU32(c2s_out, self.alloc, @backingInt(rule.layer));
                    try wire.writeString(c2s_out, self.alloc, "md-widget");
                    wire.endMessage(c2s_out, s);
                }
                const ls_surface = wire.zwlr_layer_surface_v1;
                try wire.writeMessage(c2s_out, self.alloc, tid, ls_surface.req_set_size, &.{ rule.width, rule.height });
                try wire.writeMessage(c2s_out, self.alloc, tid, ls_surface.req_set_anchor, &.{rule.anchor});
                try wire.writeMessage(c2s_out, self.alloc, tid, ls_surface.req_set_margin, &.{
                    @bitCast(rule.margin_top),
                    @bitCast(rule.margin_right),
                    @bitCast(rule.margin_bottom),
                    @bitCast(rule.margin_left),
                });
                try wire.writeMessage(c2s_out, self.alloc, tid, ls_surface.req_set_exclusive_zone, &.{@bitCast(rule.exclusive)});
                const keyboard: u32 = if (rule.keyboard == .on_demand and ls_ver < 4)
                    ls_surface.kb_none
                else
                    @backingInt(rule.keyboard);
                try wire.writeMessage(c2s_out, self.alloc, tid, ls_surface.req_set_keyboard_interactivity, &.{keyboard});
            },
            .normal => {},
        }

        // Replay saved messages. The first is the held get_xdg_surface: a widget's was replaced
        // above, as was its get_toplevel; a normal window's is emitted without re-holding.
        var off: usize = 0;
        while (off < saved.items.len) {
            const hdr = try wire.parseHeader(saved.items[off..]);
            const msg = saved.items[off .. off + hdr.size];
            if (off == 0) {
                if (decision == .normal) try self.processClientMsg(msg, hdr, c2s_out, s2c_out);
            } else if (decision != .widget or off != h.get_toplevel_offset) {
                try self.ingestClientMsg(msg, hdr, now_ms, c2s_out, s2c_out);
            }
            off += hdr.size;
        }
    }

    fn writeRect(self: *Translator, out: *std.ArrayList(u8), region: u32, opcode: u16, rect: Rect) Error!void {
        try wire.writeMessage(out, self.alloc, region, opcode, &.{ @bitCast(rect.x), @bitCast(rect.y), @bitCast(rect.w), @bitCast(rect.h) });
    }

    /// Fill the widget's input region: the rule's strip at the top, plus `area`. The rest of a
    /// grown surface lets clicks through.
    fn writeInputRegion(self: *Translator, ws: *const WidgetState, area: ?Rect, c2s_out: *std.ArrayList(u8)) Error!void {
        const region = ws.region_id orelse return;
        try self.writeRect(c2s_out, region, wire.wl_region.req_subtract, .{ .x = 0, .y = 0, .w = region_huge, .h = region_huge });
        try self.writeRect(c2s_out, region, wire.wl_region.req_add, .{ .x = 0, .y = 0, .w = region_huge, .h = @intCast(@min(ws.rule.height, max_surface_height)) });
        if (area) |a| try self.writeRect(c2s_out, region, wire.wl_region.req_add, a);
    }

    /// Resize the widget named in a control message, or every controlled one of a config file.
    pub fn resize(self: *Translator, req: layer.Resize, c2s_out: *std.ArrayList(u8)) (Error || error{InvalidRegion})!void {
        const area = try req.surface.area();
        var it = self.objects.valueIterator();
        while (it.next()) |info| {
            if (info.* != .layer_surface) continue;
            const rule = info.layer_surface.rule;
            if (rule.registration) |reg| {
                if (!reg.active or !std.mem.eql(u8, req.window orelse continue, reg.id)) continue;
            } else if (rule.control == null or req.window != null) continue;
            try self.applySurface(info.layer_surface, req.surface, area, c2s_out);
        }
    }

    fn applySurface(self: *Translator, ws: *WidgetState, surface: layer.Surface, area: ?Rect, c2s_out: *std.ArrayList(u8)) Error!void {
        const height = std.math.clamp(@as(u32, surface.height), ws.rule.height, @max(ws.rule.height, max_surface_height));
        const keyboard: u32 = if (surface.keyboard == 1 and ws.ls_version >= 4)
            wire.zwlr_layer_surface_v1.kb_on_demand
        else
            @backingInt(ws.rule.keyboard);
        try wire.writeMessage(c2s_out, self.alloc, ws.surface_id, wire.zwlr_layer_surface_v1.req_set_size, &.{ ws.rule.width, height });
        try wire.writeMessage(c2s_out, self.alloc, ws.surface_id, wire.zwlr_layer_surface_v1.req_set_keyboard_interactivity, &.{keyboard});
        try self.writeInputRegion(ws, if (height > ws.rule.height) area else null, c2s_out);
        if (ws.region_id) |region| {
            try wire.writeMessage(c2s_out, self.alloc, ws.wl_surface_id, wire.wl_surface.req_set_input_region, &.{region});
            ws.input_region_set = true;
        }
        // The client may not repaint, so commit now; unless that would apply a half-sent frame.
        if (ws.mapped and ws.pending_buffer == null) {
            try wire.writeMessage(c2s_out, self.alloc, ws.wl_surface_id, wire.wl_surface.req_commit, &.{});
        }
        self.log("widget B={d} asked for height {d}, keyboard {d}", .{ ws.surface_id, height, keyboard });
    }

    fn processSurfaceMsg(self: *Translator, ws: *WidgetState, msg: []const u8, hdr: wire.Header, c2s_out: *std.ArrayList(u8)) Error!void {
        const keyed = ws.rule.keys.len > 0;
        switch (hdr.opcode) {
            wire.wl_surface.req_attach => {
                var r = try wire.Reader.init(msg);
                ws.pending_buffer = try r.readU32();
            },
            // Chromium declares the whole window opaque, which keyed pixels aren't.
            wire.wl_surface.req_set_opaque_region => if (keyed) return,
            wire.wl_surface.req_set_input_region => if (ws.rule.control != null) {
                if (ws.region_id) |region| {
                    try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, hdr.opcode, &.{region});
                    ws.input_region_set = true;
                    return;
                }
            },
            wire.wl_surface.req_commit => {
                if (ws.pending_buffer) |buffer| {
                    if (buffer != 0) {
                        if (keyed) {
                            // Until the page has painted, the window is Chromium's blank white.
                            if (self.keyer.apply(buffer, ws.rule.keys)) {
                                ws.painted = true;
                            } else if (!ws.painted) {
                                self.keyer.clear(buffer);
                            }
                            // Also undoes an opaque region set before this was known to be a widget.
                            if (!ws.mapped) try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.wl_surface.req_set_opaque_region, &.{0});
                        }
                        if (ws.rule.control != null and !ws.input_region_set) {
                            if (ws.region_id) |region| {
                                try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.wl_surface.req_set_input_region, &.{region});
                                ws.input_region_set = true;
                            }
                        }
                    }
                    ws.mapped = buffer != 0;
                    ws.pending_buffer = null;
                }
            },
            else => {},
        }
        try c2s_out.appendSlice(self.alloc, msg);
    }

    /// Takes a window off the screen for good, by detaching its buffer. What it draws later is dropped.
    fn hide(self: *Translator, wl_surface_id: u32, c2s_out: *std.ArrayList(u8)) Error!void {
        try wire.writeMessage(c2s_out, self.alloc, wl_surface_id, wire.wl_surface.req_attach, &.{ 0, 0, 0 });
        try wire.writeMessage(c2s_out, self.alloc, wl_surface_id, wire.wl_surface.req_commit, &.{});
        try self.putObject(wl_surface_id, .hidden_surface);
    }

    /// Follow the shm objects, to know the memory behind a widget's buffers.
    fn trackShm(self: *Translator, obj: ObjectInfo, msg: []const u8, hdr: wire.Header) Error!void {
        var r = try wire.Reader.init(msg);
        switch (obj) {
            .wl_shm => if (hdr.opcode == wire.wl_shm.req_create_pool) {
                const id = try r.readU32();
                const size = try r.readU32();
                try self.putObject(id, .wl_shm_pool);
                try self.keyer.createPool(id, size);
            },
            .wl_shm_pool => switch (hdr.opcode) {
                wire.wl_shm_pool.req_create_buffer => {
                    var v: [6]u32 = undefined;
                    for (&v) |*x| x.* = try r.readU32();
                    try self.putObject(v[0], .wl_buffer);
                    try self.keyer.createBuffer(v[0], hdr.object_id, v[1], v[2], v[3], v[4], v[5]);
                },
                wire.wl_shm_pool.req_destroy => self.keyer.destroyPool(hdr.object_id),
                wire.wl_shm_pool.req_resize => self.keyer.resizePool(hdr.object_id, try r.readU32()),
                else => {},
            },
            .wl_buffer => if (hdr.opcode == wire.wl_buffer.req_destroy) self.keyer.destroyBuffer(hdr.object_id),
            else => unreachable,
        }
    }

    fn emitSynthConfigure(self: *Translator, ws: *WidgetState, s2c_out: *std.ArrayList(u8)) Error!void {
        if (!ws.configured) return;
        const serial = self.next_synth_serial;
        self.next_synth_serial +%= 1;
        if (self.next_synth_serial < synth_serial_base) self.next_synth_serial = synth_serial_base;
        ws.addSynthSerial(serial);
        try self.emitToplevelAndSurfaceConfigure(ws, serial, ws.last_w, ws.last_h, s2c_out);
        self.log("synth configure widget B={d} serial={d} {d}x{d}", .{ ws.surface_id, serial, ws.last_w, ws.last_h });
    }

    fn emitToplevelAndSurfaceConfigure(
        self: *Translator,
        ws: *const WidgetState,
        serial: u32,
        w: u32,
        h: u32,
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        const states = [_]u32{
            wire.xdg_toplevel.state_activated,
            wire.xdg_toplevel.state_tiled_left,
            wire.xdg_toplevel.state_tiled_right,
            wire.xdg_toplevel.state_tiled_top,
            wire.xdg_toplevel.state_tiled_bottom,
        };
        {
            const s = try wire.beginMessage(s2c_out, self.alloc, ws.surface_id, wire.xdg_toplevel.ev_configure);
            try wire.writeU32(s2c_out, self.alloc, w);
            try wire.writeU32(s2c_out, self.alloc, h);
            try wire.writeArrayU32(s2c_out, self.alloc, &states);
            wire.endMessage(s2c_out, s);
        }
        try wire.writeMessage(s2c_out, self.alloc, ws.shell_id, wire.xdg_surface.ev_configure, &.{serial});
    }

    fn processClientMsg(
        self: *Translator,
        msg: []const u8,
        hdr: wire.Header,
        c2s_out: *std.ArrayList(u8),
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        // Track wl_display.get_registry.
        if (hdr.object_id == wire.wl_display_id and hdr.opcode == wire.wl_display.req_get_registry) {
            var r = try wire.Reader.init(msg);
            const reg_id = try r.readU32();
            self.wl_registry_id = reg_id;
            try self.putObject(reg_id, .wl_registry);
            try c2s_out.appendSlice(self.alloc, msg);
            return;
        }

        const obj = self.objects.get(hdr.object_id) orelse {
            try c2s_out.appendSlice(self.alloc, msg);
            return;
        };

        switch (obj) {
            .wl_registry => {
                if (hdr.opcode == wire.wl_registry.req_bind) {
                    var r = try wire.Reader.init(msg);
                    _ = try r.readU32(); // global name
                    const iface = (try r.readString()) orelse "";
                    _ = try r.readU32(); // version
                    const new_id = try r.readU32();
                    if (std.mem.eql(u8, iface, "wl_compositor")) {
                        self.wl_compositor_id = new_id;
                        try self.putObject(new_id, .wl_compositor);
                    } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
                        try self.putObject(new_id, .xdg_wm_base);
                    } else if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) {
                        try self.putObject(new_id, .decoration_manager);
                    } else if (std.mem.eql(u8, iface, "wl_output")) {
                        try self.putObject(new_id, .wl_output);
                    } else if (std.mem.eql(u8, iface, "wl_seat")) {
                        try self.putObject(new_id, .wl_seat);
                    } else if (std.mem.eql(u8, iface, "wl_shm") and self.config.hasKeys()) {
                        try self.putObject(new_id, .wl_shm);
                    }
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .wl_seat => {
                if (hdr.opcode == wire.wl_seat.req_get_pointer) {
                    var r = try wire.Reader.init(msg);
                    const id = try r.readU32();
                    try self.putObject(id, .wl_pointer);
                } else if (hdr.opcode == wire.wl_seat.req_get_keyboard) {
                    var r = try wire.Reader.init(msg);
                    const id = try r.readU32();
                    try self.putObject(id, .wl_keyboard);
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .wl_shm, .wl_shm_pool, .wl_buffer => {
                try self.trackShm(obj, msg, hdr);
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .wl_surface => |ws| try self.processSurfaceMsg(ws, msg, hdr, c2s_out),
            .hidden_surface => switch (hdr.opcode) {
                wire.wl_surface.req_attach, wire.wl_surface.req_commit => {},
                else => try c2s_out.appendSlice(self.alloc, msg),
            },
            .wl_compositor, .wl_output, .wl_keyboard, .wl_pointer => {
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .xdg_popup => {
                if (self.log_fn != null) {
                    switch (hdr.opcode) {
                        wire.xdg_popup.req_destroy => {
                            self.log("xdg_popup#{d}.destroy()", .{hdr.object_id});
                        },
                        wire.xdg_popup.req_grab => {
                            var r = try wire.Reader.init(msg);
                            const seat = try r.readU32();
                            const serial = try r.readU32();
                            self.log("xdg_popup#{d}.grab(seat={d}, serial={d})", .{ hdr.object_id, seat, serial });
                        },
                        wire.xdg_popup.req_reposition => {
                            var r = try wire.Reader.init(msg);
                            const pos = try r.readU32();
                            const token = try r.readU32();
                            self.log("xdg_popup#{d}.reposition(pos={d}, token={d})", .{ hdr.object_id, pos, token });
                        },
                        else => {},
                    }
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .xdg_wm_base => {
                if (hdr.opcode == wire.xdg_wm_base.req_get_xdg_surface) {
                    var r = try wire.Reader.init(msg);
                    const id = try r.readU32();
                    try self.putObject(id, .{ .xdg_surface = try r.readU32() });
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .xdg_surface => |wl_surface_id| {
                if (hdr.opcode == wire.xdg_surface.req_ack_configure) {
                    // Hiding reset the window, so a configure sent before that can't be acknowledged.
                    if (self.objects.get(wl_surface_id)) |surface| if (surface == .hidden_surface) return;
                }
                if (hdr.opcode == wire.xdg_surface.req_get_toplevel) {
                    var r = try wire.Reader.init(msg);
                    const id = try r.readU32();
                    try self.putObject(id, .{ .xdg_toplevel = .{ .wl_surface_id = wl_surface_id } });
                    try c2s_out.appendSlice(self.alloc, msg);
                } else if (hdr.opcode == wire.xdg_surface.req_get_popup) {
                    var r = try wire.Reader.init(msg);
                    const popup_id = try r.readU32();
                    const parent_id = try r.readU32();
                    const positioner_id = try r.readU32();
                    try self.putObject(popup_id, .xdg_popup);
                    if (parent_id != 0) {
                        if (self.objects.get(parent_id)) |pobj| {
                            if (pobj == .layer_shell) {
                                const ws = pobj.layer_shell;
                                // Rewrite parent to null, then attach popup to layer_surface B.
                                try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.xdg_surface.req_get_popup, &.{ popup_id, 0, positioner_id });
                                try wire.writeMessage(c2s_out, self.alloc, ws.surface_id, wire.zwlr_layer_surface_v1.req_get_popup, &.{popup_id});
                                self.log("xdg_surface#{d}.get_popup(popup#{d}, parent=A#{d}, pos={d}) -> parent=0, B#{d}.get_popup({d})", .{ hdr.object_id, popup_id, parent_id, positioner_id, ws.surface_id, popup_id });
                                return;
                            }
                        }
                    }
                    self.log("xdg_surface#{d}.get_popup(popup#{d}, parent={d}, pos={d})", .{ hdr.object_id, popup_id, parent_id, positioner_id });
                    try c2s_out.appendSlice(self.alloc, msg);
                } else {
                    try c2s_out.appendSlice(self.alloc, msg);
                }
            },
            .dialog => switch (hdr.opcode) {
                // The client's own limits would undo the fixed size.
                wire.xdg_toplevel.req_set_min_size, wire.xdg_toplevel.req_set_max_size => {},
                else => try c2s_out.appendSlice(self.alloc, msg),
            },
            .xdg_toplevel => |toplevel| {
                // Chromium's "is sharing your screen" bar has a Hide button that minimizes it, which
                // tiling compositors ignore. It is the window without an app_id. Others are left alone,
                // since nothing could bring them back.
                if (hdr.opcode == wire.xdg_toplevel.req_set_minimized and !toplevel.has_app_id) {
                    self.log("toplevel#{d} minimized -> hidden", .{hdr.object_id});
                    return self.hide(toplevel.wl_surface_id, c2s_out);
                }
                if (hdr.opcode == wire.xdg_toplevel.req_set_app_id) {
                    var r = try wire.Reader.init(msg);
                    const app_id = (try r.readString()) orelse "";
                    try self.putObject(hdr.object_id, .{ .xdg_toplevel = .{
                        .wl_surface_id = toplevel.wl_surface_id,
                        .has_app_id = app_id.len > 0,
                    } });
                    if (self.config.dialogSize(app_id)) |size| {
                        try self.putObject(hdr.object_id, .dialog);
                        try c2s_out.appendSlice(self.alloc, msg);
                        for ([_]u16{ wire.xdg_toplevel.req_set_min_size, wire.xdg_toplevel.req_set_max_size }) |request| {
                            try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, request, &.{ size.width, size.height });
                        }
                        self.log("toplevel#{d} is a dialog, fixed at {d}x{d}", .{ hdr.object_id, size.width, size.height });
                        return;
                    }
                }
                if (hdr.opcode == wire.xdg_toplevel.req_set_parent) {
                    var r = try wire.Reader.init(msg);
                    const parent_id = try r.readU32();
                    if (parent_id != 0) {
                        if (self.objects.get(parent_id)) |pobj| {
                            if (pobj == .layer_surface) {
                                try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.xdg_toplevel.req_set_parent, &.{0});
                                self.log("toplevel#{d} set_parent(widget {d}) -> null", .{ hdr.object_id, parent_id });
                                return;
                            }
                        }
                    }
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .decoration_manager => {
                if (hdr.opcode == wire.zxdg_decoration_manager_v1.req_get_toplevel_decoration) {
                    var r = try wire.Reader.init(msg);
                    const dec_id = try r.readU32();
                    const toplevel_id = try r.readU32();
                    if (self.objects.get(toplevel_id)) |tobj| {
                        if (tobj == .layer_surface) {
                            const comp_id = self.wl_compositor_id orelse return error.MalformedMessage;
                            const ws = tobj.layer_surface;
                            try self.putObject(dec_id, .fake_decoration);
                            // Create a harmless wl_region with ID D to keep ID numbering intact.
                            try wire.writeMessage(c2s_out, self.alloc, comp_id, wire.wl_compositor.req_create_region, &.{dec_id});
                            if (ws.rule.control != null) {
                                ws.region_id = dec_id;
                                try self.writeInputRegion(ws, null, c2s_out);
                            }
                            // Reply with server-side decorations.
                            const decoration = wire.zxdg_toplevel_decoration_v1;
                            try wire.writeMessage(s2c_out, self.alloc, dec_id, decoration.ev_configure, &.{decoration.mode_server_side});
                            self.log("decoration#{d} for widget B={d} -> wl_region + SSD", .{ dec_id, toplevel_id });
                            return;
                        }
                    }
                }
                try c2s_out.appendSlice(self.alloc, msg);
            },
            .layer_shell => |ws| {
                switch (hdr.opcode) {
                    wire.xdg_surface.req_destroy => {
                        if (ws.ls_version >= 3) {
                            try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.zwlr_layer_shell_v1.req_destroy, &.{});
                        }
                    },
                    wire.xdg_surface.req_set_window_geometry => {
                        // Configured size is authoritative; forwarding set_window_geometry
                        // would let the client resize the panel, which can loop with the compositor.
                        if (self.log_fn != null) {
                            var r = try wire.Reader.init(msg);
                            const x = try r.readI32();
                            const y = try r.readI32();
                            const w = try r.readI32();
                            const h = try r.readI32();
                            self.log("widget B={d} dropped set_window_geometry({d}, {d}, {d}, {d})", .{ ws.surface_id, x, y, w, h });
                        }
                    },
                    wire.xdg_surface.req_ack_configure => {
                        var r = try wire.Reader.init(msg);
                        const serial = try r.readU32();
                        if (ws.takeSynthSerial(serial)) {
                            self.log("swallowed synth ack_configure serial={d}", .{serial});
                            return;
                        }
                        try wire.writeMessage(c2s_out, self.alloc, ws.surface_id, wire.zwlr_layer_surface_v1.req_ack_configure, &.{serial});
                    },
                    // get_toplevel was consumed during widget creation, get_popup is invalid on a
                    // toplevel, and unknown future requests would be a protocol error: drop.
                    else => {},
                }
            },
            .layer_surface => |ws| {
                switch (hdr.opcode) {
                    wire.xdg_toplevel.req_destroy => {
                        try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.zwlr_layer_surface_v1.req_destroy, &.{});
                    },
                    wire.xdg_toplevel.req_set_maximized,
                    wire.xdg_toplevel.req_unset_maximized,
                    wire.xdg_toplevel.req_set_fullscreen,
                    wire.xdg_toplevel.req_unset_fullscreen,
                    => {
                        if (self.log_fn != null) {
                            const req_name = switch (hdr.opcode) {
                                wire.xdg_toplevel.req_set_maximized => "set_maximized",
                                wire.xdg_toplevel.req_unset_maximized => "unset_maximized",
                                wire.xdg_toplevel.req_set_fullscreen => "set_fullscreen",
                                wire.xdg_toplevel.req_unset_fullscreen => "unset_fullscreen",
                                else => unreachable,
                            };
                            self.log("widget B={d} {s} -> synth configure", .{ ws.surface_id, req_name });
                        }
                        try self.emitSynthConfigure(ws, s2c_out);
                    },
                    // Everything else (title, app_id, move, sizes...) is dropped for layer surfaces.
                    else => {},
                }
            },
            // Everything but destroy (set_mode, unset_mode) is dropped.
            .fake_decoration => if (hdr.opcode == wire.zxdg_toplevel_decoration_v1.req_destroy) {
                try wire.writeMessage(c2s_out, self.alloc, hdr.object_id, wire.wl_region.req_destroy, &.{});
                var it = self.objects.valueIterator();
                while (it.next()) |info| {
                    if (info.* == .layer_surface and info.layer_surface.region_id == hdr.object_id) {
                        info.layer_surface.region_id = null;
                    }
                }
            },
        }
    }

    /// Log an enter or leave event: both start with (serial, wl_surface).
    fn logFocus(self: *const Translator, event: []const u8, msg: []const u8) Error!void {
        var r = try wire.Reader.init(msg);
        const serial = try r.readU32();
        const surf = try r.readU32();
        self.log("{s}(serial={d}, wl_surface#{d})", .{ event, serial, surf });
    }

    fn processServerMsg(
        self: *Translator,
        msg: []const u8,
        hdr: wire.Header,
        s2c_out: *std.ArrayList(u8),
    ) Error!void {
        // wl_display.delete_id
        if (hdr.object_id == wire.wl_display_id and hdr.opcode == wire.wl_display.ev_delete_id) {
            var r = try wire.Reader.init(msg);
            const id = try r.readU32();
            if (self.log_fn != null) {
                if (self.objects.get(id)) |o| {
                    switch (o) {
                        .xdg_popup, .layer_shell, .layer_surface, .fake_decoration => {
                            self.log("delete_id({d}) [{s}]", .{ id, @tagName(o) });
                        },
                        else => {},
                    }
                }
            }
            self.removeObject(id);
            try s2c_out.appendSlice(self.alloc, msg);
            return;
        }

        const obj = self.objects.get(hdr.object_id) orelse {
            try s2c_out.appendSlice(self.alloc, msg);
            return;
        };

        switch (obj) {
            .wl_registry => {
                if (hdr.opcode == wire.wl_registry.ev_global) {
                    var r = try wire.Reader.init(msg);
                    const name = try r.readU32();
                    const iface = (try r.readString()) orelse "";
                    const version = try r.readU32();
                    if (std.mem.eql(u8, iface, wire.zwlr_layer_shell_v1.interface_name)) {
                        self.layer_shell_global = .{ .name = name, .version = version };
                        self.log("saw {s} global name={d} version={d}", .{ iface, name, version });
                    }
                } else if (hdr.opcode == wire.wl_registry.ev_global_remove) {
                    var r = try wire.Reader.init(msg);
                    const name = try r.readU32();
                    if (self.layer_shell_global) |g| {
                        if (g.name == name) self.layer_shell_global = null;
                    }
                }
                try s2c_out.appendSlice(self.alloc, msg);
            },
            .wl_output => {
                if (hdr.opcode == wire.wl_output.ev_name) {
                    var r = try wire.Reader.init(msg);
                    if (try r.readString()) |name| {
                        try self.setOutputName(hdr.object_id, name);
                    }
                }
                try s2c_out.appendSlice(self.alloc, msg);
            },
            .layer_surface => |ws| {
                switch (hdr.opcode) {
                    wire.zwlr_layer_surface_v1.ev_configure => {
                        var r = try wire.Reader.init(msg);
                        const serial = try r.readU32();
                        const w = try r.readU32();
                        const h = try r.readU32();
                        ws.configured = true;
                        ws.last_w = w;
                        ws.last_h = h;
                        self.log("layer_surface#{d} configure serial={d} {d}x{d}", .{ hdr.object_id, serial, w, h });
                        try self.emitToplevelAndSurfaceConfigure(ws, serial, w, h, s2c_out);
                    },
                    wire.zwlr_layer_surface_v1.ev_closed => {
                        try wire.writeMessage(s2c_out, self.alloc, ws.surface_id, wire.xdg_toplevel.ev_close, &.{});
                        self.log("layer_surface#{d} closed -> xdg_toplevel.close", .{hdr.object_id});
                    },
                    else => {},
                }
            },
            .xdg_popup => {
                if (self.log_fn != null) {
                    switch (hdr.opcode) {
                        wire.xdg_popup.ev_configure => {
                            var r = try wire.Reader.init(msg);
                            const x = try r.readI32();
                            const y = try r.readI32();
                            const w = try r.readI32();
                            const h = try r.readI32();
                            self.log("xdg_popup#{d}.configure({d}, {d}, {d}, {d})", .{ hdr.object_id, x, y, w, h });
                        },
                        wire.xdg_popup.ev_popup_done => {
                            self.log("xdg_popup#{d}.popup_done()", .{hdr.object_id});
                        },
                        wire.xdg_popup.ev_repositioned => {
                            var r = try wire.Reader.init(msg);
                            const token = try r.readU32();
                            self.log("xdg_popup#{d}.repositioned(token={d})", .{ hdr.object_id, token });
                        },
                        else => {},
                    }
                }
                try s2c_out.appendSlice(self.alloc, msg);
            },
            .wl_keyboard => {
                if (self.log_fn != null) {
                    switch (hdr.opcode) {
                        wire.wl_keyboard.ev_enter => try self.logFocus("wl_keyboard.enter", msg),
                        wire.wl_keyboard.ev_leave => try self.logFocus("wl_keyboard.leave", msg),
                        else => {},
                    }
                }
                try s2c_out.appendSlice(self.alloc, msg);
            },
            .wl_pointer => {
                if (self.log_fn != null) {
                    switch (hdr.opcode) {
                        wire.wl_pointer.ev_enter => try self.logFocus("wl_pointer.enter", msg),
                        wire.wl_pointer.ev_leave => try self.logFocus("wl_pointer.leave", msg),
                        wire.wl_pointer.ev_button => {
                            var r = try wire.Reader.init(msg);
                            const serial = try r.readU32();
                            const time = try r.readU32();
                            const btn = try r.readU32();
                            const state = try r.readU32();
                            self.log("wl_pointer.button(serial={d}, time={d}, btn=0x{x}, state={d})", .{ serial, time, btn, state });
                        },
                        else => {},
                    }
                }
                try s2c_out.appendSlice(self.alloc, msg);
            },
            else => {
                try s2c_out.appendSlice(self.alloc, msg);
            },
        }
    }
};
