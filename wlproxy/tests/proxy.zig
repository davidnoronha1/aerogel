const std = @import("std");
const linux = std.os.linux;
const wire = @import("../src/wire.zig");
const config_mod = @import("../src/config.zig");
const translator_mod = @import("../src/translator.zig");
const io = @import("../src/io.zig");
const socket = @import("../src/socket.zig");

/// Handle a control message the way the proxy's loop does, for one client.
fn command(cfg: *config_mod.Config, t: ?*translator_mod.Translator, text: []const u8, can_reply: bool, out: ?*std.ArrayList(u8)) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const request = try std.json.parseFromSliceLeaky(config_mod.Request, arena.allocator(), text, .{});
    switch (try config_mod.Command.parse(arena.allocator(), request)) {
        .register => |r| try cfg.register(r, can_reply),
        .unregister => |u| cfg.unregister(u.window),
        .resize => |r| try t.?.resize(r, out.?),
    }
}

const Msg = struct {
    header: wire.Header,
    bytes: []const u8,
};

fn parseAll(alloc: std.mem.Allocator, data: []const u8) ![]Msg {
    var list: std.ArrayList(Msg) = .empty;
    var off: usize = 0;
    while (off < data.len) {
        const hdr = try wire.parseHeader(data[off..]);
        try std.testing.expect(data.len - off >= hdr.size);
        try list.append(alloc, .{
            .header = hdr,
            .bytes = data[off .. off + hdr.size],
        });
        off += hdr.size;
    }
    return list.toOwnedSlice(alloc);
}

fn appendGlobal(out: *std.ArrayList(u8), alloc: std.mem.Allocator, reg_id: u32, name: u32, iface: []const u8, ver: u32) !void {
    const s = try wire.beginMessage(out, alloc, reg_id, wire.wl_registry.ev_global);
    try wire.writeU32(out, alloc, name);
    try wire.writeString(out, alloc, iface);
    try wire.writeU32(out, alloc, ver);
    wire.endMessage(out, s);
}

fn appendBind(out: *std.ArrayList(u8), alloc: std.mem.Allocator, reg_id: u32, name: u32, iface: []const u8, ver: u32, new_id: u32) !void {
    const s = try wire.beginMessage(out, alloc, reg_id, wire.wl_registry.req_bind);
    try wire.writeU32(out, alloc, name);
    try wire.writeString(out, alloc, iface);
    try wire.writeU32(out, alloc, ver);
    try wire.writeU32(out, alloc, new_id);
    wire.endMessage(out, s);
}

fn appendGetXdgSurface(out: *std.ArrayList(u8), alloc: std.mem.Allocator, wm: u32, id: u32, wl_surf: u32) !void {
    try wire.writeMessage(out, alloc, wm, wire.xdg_wm_base.req_get_xdg_surface, &.{ id, wl_surf });
}

fn appendGetToplevel(out: *std.ArrayList(u8), alloc: std.mem.Allocator, xdg_surf: u32, id: u32) !void {
    try wire.writeMessage(out, alloc, xdg_surf, wire.xdg_surface.req_get_toplevel, &.{id});
}

fn appendGetToplevelDecoration(out: *std.ArrayList(u8), alloc: std.mem.Allocator, mgr: u32, id: u32, toplevel: u32) !void {
    try wire.writeMessage(out, alloc, mgr, wire.zxdg_decoration_manager_v1.req_get_toplevel_decoration, &.{ id, toplevel });
}

fn appendSetAppId(out: *std.ArrayList(u8), alloc: std.mem.Allocator, toplevel: u32, app_id: []const u8) !void {
    const s = try wire.beginMessage(out, alloc, toplevel, wire.xdg_toplevel.req_set_app_id);
    try wire.writeString(out, alloc, app_id);
    wire.endMessage(out, s);
}

fn appendSetTitle(out: *std.ArrayList(u8), alloc: std.mem.Allocator, toplevel: u32, title: []const u8) !void {
    const s = try wire.beginMessage(out, alloc, toplevel, wire.xdg_toplevel.req_set_title);
    try wire.writeString(out, alloc, title);
    wire.endMessage(out, s);
}

fn setupGlobals(t: *translator_mod.Translator, alloc: std.mem.Allocator, with_layer_shell: bool) !void {
    var c2s: std.ArrayList(u8) = .empty;
    defer c2s.deinit(alloc);
    var s2c: std.ArrayList(u8) = .empty;
    defer s2c.deinit(alloc);

    var init_c2s: std.ArrayList(u8) = .empty;
    defer init_c2s.deinit(alloc);
    try wire.writeMessage(&init_c2s, alloc, wire.wl_display_id, wire.wl_display.req_get_registry, &.{2});
    try appendBind(&init_c2s, alloc, 2, 1, "wl_compositor", 6, 4);
    try appendBind(&init_c2s, alloc, 2, 2, "xdg_wm_base", 7, 6);
    try appendBind(&init_c2s, alloc, 2, 3, "zxdg_decoration_manager_v1", 1, 7);
    try t.feedClient(init_c2s.items, 0, &c2s, &s2c);

    var init_s2c: std.ArrayList(u8) = .empty;
    defer init_s2c.deinit(alloc);
    if (with_layer_shell) {
        try appendGlobal(&init_s2c, alloc, 2, 42, "zwlr_layer_shell_v1", 5);
    }
    try t.feedServer(init_s2c.items, &s2c);
}

test "config parse and wildcard matching" {
    const alloc = std.testing.allocator;
    const text =
        \\{"widgets": [
        \\  {
        \\    "app_id": "chrome-exact-Default",
        \\    "layer": "overlay",
        \\    "anchor": ["top", "right"],
        \\    "size": {"width": 400, "height": 300},
        \\    "margin": {"top": 8, "right": 12},
        \\    "exclusive": 30,
        \\    "keyboard": "on_demand",
        \\    "output": "eDP-1"
        \\  },
        \\  {"app_id": "chrome-pref*", "layer": "bottom", "anchor": ["left", "right", "bottom"], "size": {"width": 0, "height": 48}}
        \\]}
    ;
    var cfg = try config_mod.Config.parse(alloc, text, null);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 2), cfg.rules.len);

    const r1 = cfg.match("chrome-exact-Default").?;
    try std.testing.expectEqual(config_mod.Layer.overlay, r1.layer);
    try std.testing.expectEqual(@as(u32, 9), r1.anchor);
    try std.testing.expectEqual(@as(u32, 400), r1.width);
    try std.testing.expectEqual(@as(u32, 300), r1.height);
    try std.testing.expectEqual(@as(i32, 8), r1.margin_top);
    try std.testing.expectEqual(@as(i32, 12), r1.margin_right);
    try std.testing.expectEqual(@as(i32, 0), r1.margin_bottom);
    try std.testing.expectEqual(@as(i32, 0), r1.margin_left);
    try std.testing.expectEqual(@as(i32, 30), r1.exclusive);
    try std.testing.expectEqual(config_mod.Keyboard.on_demand, r1.keyboard);
    try std.testing.expectEqualStrings("eDP-1", r1.output.?);

    const r2 = cfg.match("chrome-prefix-12345").?;
    try std.testing.expectEqual(config_mod.Layer.bottom, r2.layer);
    try std.testing.expect(r2.stretchedX());
    try std.testing.expect(!r2.stretchedY());
    try std.testing.expect(cfg.match("other-app") == null);
}

test "normal window passes through byte-identical" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-widget-Default\",\"size\":{\"width\":300,\"height\":200}}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendGetToplevelDecoration(&req, alloc, 7, 46, 45);
    try appendSetAppId(&req, alloc, 45, "chromium");
    try appendSetTitle(&req, alloc, 45, "Normal");
    try wire.writeMessage(&req, alloc, 46, wire.zxdg_toplevel_decoration_v1.req_set_mode, &.{1});
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);
    try t.feedClient(req.items, 10, &c2s_out, &s2c_out);

    try std.testing.expectEqualSlices(u8, req.items, c2s_out.items);
    try std.testing.expectEqual(@as(usize, 0), s2c_out.items.len);
}

test "a dialog window is held at the size in its app_id" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{}", null);
    defer cfg.deinit();
    try std.testing.expect(cfg.dialogSize("chrome-localhost__md-dialog-Default") == null);
    try std.testing.expect(cfg.dialogSize("chrome-localhost__md-dialog-0x200-Default") == null);

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    const app_id = "chrome-localhost__md-dialog-400x205-Default";
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendSetAppId(&req, alloc, 45, app_id);
    try want.appendSlice(alloc, req.items);
    try wire.writeMessage(&want, alloc, 45, wire.xdg_toplevel.req_set_min_size, &.{ 400, 205 });
    try wire.writeMessage(&want, alloc, 45, wire.xdg_toplevel.req_set_max_size, &.{ 400, 205 });
    // The client's own limits are dropped; everything else still passes.
    try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_min_size, &.{ 100, 100 });
    try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_max_size, &.{ 0, 0 });
    const tail = req.items.len;
    try appendSetTitle(&req, alloc, 45, "Question");
    try want.appendSlice(alloc, req.items[tail..]);

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);
    try t.feedClient(req.items, 10, &c2s_out, &s2c_out);

    try std.testing.expectEqualSlices(u8, want.items, c2s_out.items);
}

test "minimizing hides a window without an app_id, and no other" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{}", null);
    defer cfg.deinit();

    for ([_][]const u8{ "", "chromium" }) |app_id| {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(alloc);
        try appendGetXdgSurface(&req, alloc, 6, 44, 39);
        try appendGetToplevel(&req, alloc, 44, 45);
        try appendSetAppId(&req, alloc, 45, app_id);
        try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_attach, &.{ 50, 0, 0 });
        try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});
        const shown = req.items.len;
        try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_minimized, &.{});
        try wire.writeMessage(&req, alloc, 44, wire.xdg_surface.req_ack_configure, &.{9});
        try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_attach, &.{ 51, 0, 0 });
        try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});
        const closing = req.items.len;
        try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_destroy, &.{});
        try wire.writeMessage(&req, alloc, 44, wire.xdg_surface.req_destroy, &.{});

        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(alloc);
        if (app_id.len == 0) {
            try want.appendSlice(alloc, req.items[0..shown]);
            try wire.writeMessage(&want, alloc, 39, wire.wl_surface.req_attach, &.{ 0, 0, 0 });
            try wire.writeMessage(&want, alloc, 39, wire.wl_surface.req_commit, &.{});
            try want.appendSlice(alloc, req.items[closing..]);
        } else {
            try want.appendSlice(alloc, req.items);
        }

        var c2s_out: std.ArrayList(u8) = .empty;
        defer c2s_out.deinit(alloc);
        var s2c_out: std.ArrayList(u8) = .empty;
        defer s2c_out.deinit(alloc);
        try t.feedClient(req.items, 10, &c2s_out, &s2c_out);
        try std.testing.expectEqualSlices(u8, want.items, c2s_out.items);
    }
}

test "widget stays normal window without layer-shell global" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-widget-Default\",\"size\":{\"width\":300,\"height\":200}}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, false);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendSetAppId(&req, alloc, 45, "chrome-widget-Default");
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);
    try t.feedClient(req.items, 10, &c2s_out, &s2c_out);

    try std.testing.expectEqualSlices(u8, req.items, c2s_out.items);
}

test "widget conversion message-by-message, decoration, synthetic configure, close" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-fbbkopgjaekcadfebacnkpddbfoglabg-Default\",\"anchor\":[\"top\",\"right\"],\"size\":{\"width\":320,\"height\":240},\"margin\":{\"top\":10,\"right\":12},\"keyboard\":\"on_demand\"}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendGetToplevelDecoration(&req, alloc, 7, 46, 45);
    try appendSetAppId(&req, alloc, 45, "chrome-fbbkopgjaekcadfebacnkpddbfoglabg-Default");
    try appendSetTitle(&req, alloc, 45, "LayerProbe");
    try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_min_size, &.{ 500, 53 });
    try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_max_size, &.{ 0, 0 });
    try wire.writeMessage(&req, alloc, 46, wire.zxdg_toplevel_decoration_v1.req_set_mode, &.{1});
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);
    try t.feedClient(req.items, 100, &c2s_out, &s2c_out);

    const msgs = try parseAll(alloc, c2s_out.items);
    defer alloc.free(msgs);
    // Expect: bind, get_layer_surface, set_size, set_anchor, set_margin,
    //         set_exclusive_zone, set_keyboard_interactivity, create_region, commit
    try std.testing.expectEqual(@as(usize, 9), msgs.len);

    // 0: wl_registry#2.bind(42, "zwlr_layer_shell_v1", 5, 44)
    {
        try std.testing.expectEqual(@as(u32, 2), msgs[0].header.object_id);
        try std.testing.expectEqual(wire.wl_registry.req_bind, msgs[0].header.opcode);
        var r = try wire.Reader.init(msgs[0].bytes);
        try std.testing.expectEqual(@as(u32, 42), try r.readU32());
        try std.testing.expectEqualStrings("zwlr_layer_shell_v1", (try r.readString()).?);
        try std.testing.expectEqual(@as(u32, 5), try r.readU32());
        try std.testing.expectEqual(@as(u32, 44), try r.readU32());
    }
    // 1: layer_shell#44.get_layer_surface(45, 39, 0, top=2, "md-widget")
    {
        try std.testing.expectEqual(@as(u32, 44), msgs[1].header.object_id);
        try std.testing.expectEqual(wire.zwlr_layer_shell_v1.req_get_layer_surface, msgs[1].header.opcode);
        var r = try wire.Reader.init(msgs[1].bytes);
        try std.testing.expectEqual(@as(u32, 45), try r.readU32());
        try std.testing.expectEqual(@as(u32, 39), try r.readU32());
        try std.testing.expectEqual(@as(u32, 0), try r.readU32());
        try std.testing.expectEqual(@as(u32, 2), try r.readU32());
        try std.testing.expectEqualStrings("md-widget", (try r.readString()).?);
    }
    // 2: layer_surface#45.set_size(320, 240)
    {
        try std.testing.expectEqual(@as(u32, 45), msgs[2].header.object_id);
        try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_set_size, msgs[2].header.opcode);
        var r = try wire.Reader.init(msgs[2].bytes);
        try std.testing.expectEqual(@as(u32, 320), try r.readU32());
        try std.testing.expectEqual(@as(u32, 240), try r.readU32());
    }
    // 3: set_anchor(top|right = 9)
    {
        try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_set_anchor, msgs[3].header.opcode);
        var r = try wire.Reader.init(msgs[3].bytes);
        try std.testing.expectEqual(@as(u32, 9), try r.readU32());
    }
    // 4: set_margin(10, 12, 0, 0)
    {
        try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_set_margin, msgs[4].header.opcode);
        var r = try wire.Reader.init(msgs[4].bytes);
        try std.testing.expectEqual(@as(i32, 10), try r.readI32());
        try std.testing.expectEqual(@as(i32, 12), try r.readI32());
        try std.testing.expectEqual(@as(i32, 0), try r.readI32());
        try std.testing.expectEqual(@as(i32, 0), try r.readI32());
    }
    // 5: set_exclusive_zone(0)
    try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_set_exclusive_zone, msgs[5].header.opcode);
    // 6: set_keyboard_interactivity(on_demand=2)
    {
        try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_set_keyboard_interactivity, msgs[6].header.opcode);
        var r = try wire.Reader.init(msgs[6].bytes);
        try std.testing.expectEqual(@as(u32, 2), try r.readU32());
    }
    // 7: wl_compositor#4.create_region(46)
    {
        try std.testing.expectEqual(@as(u32, 4), msgs[7].header.object_id);
        try std.testing.expectEqual(wire.wl_compositor.req_create_region, msgs[7].header.opcode);
        var r = try wire.Reader.init(msgs[7].bytes);
        try std.testing.expectEqual(@as(u32, 46), try r.readU32());
    }
    // 8: wl_surface#39.commit()
    try std.testing.expectEqual(@as(u32, 39), msgs[8].header.object_id);
    try std.testing.expectEqual(wire.wl_surface.req_commit, msgs[8].header.opcode);

    // Check synthetic SSD decoration configure event.
    const s_msgs = try parseAll(alloc, s2c_out.items);
    defer alloc.free(s_msgs);
    try std.testing.expectEqual(@as(usize, 1), s_msgs.len);
    try std.testing.expectEqual(@as(u32, 46), s_msgs[0].header.object_id);
    try std.testing.expectEqual(wire.zxdg_toplevel_decoration_v1.ev_configure, s_msgs[0].header.opcode);
    {
        var r = try wire.Reader.init(s_msgs[0].bytes);
        try std.testing.expectEqual(wire.zxdg_toplevel_decoration_v1.mode_server_side, try r.readU32());
    }

    // Now simulate server layer_surface#45.configure(77, 320, 240)
    s2c_out.clearRetainingCapacity();
    var srv: std.ArrayList(u8) = .empty;
    defer srv.deinit(alloc);
    try wire.writeMessage(&srv, alloc, 45, wire.zwlr_layer_surface_v1.ev_configure, &.{ 77, 320, 240 });
    try t.feedServer(srv.items, &s2c_out);
    const cfg_msgs = try parseAll(alloc, s2c_out.items);
    defer alloc.free(cfg_msgs);
    try std.testing.expectEqual(@as(usize, 2), cfg_msgs.len);
    try std.testing.expectEqual(@as(u32, 45), cfg_msgs[0].header.object_id);
    try std.testing.expectEqual(wire.xdg_toplevel.ev_configure, cfg_msgs[0].header.opcode);
    {
        var r = try wire.Reader.init(cfg_msgs[0].bytes);
        try std.testing.expectEqual(@as(i32, 320), try r.readI32());
        try std.testing.expectEqual(@as(i32, 240), try r.readI32());
        const arr = try r.readArray();
        const want = [_]u32{ wire.xdg_toplevel.state_activated, 5, 6, 7, 8 }; // tiled on all edges
        try std.testing.expectEqual(want.len * 4, arr.len);
        for (want, 0..) |w, idx| {
            try std.testing.expectEqual(w, std.mem.readInt(u32, arr[idx * 4 ..][0..4], .little));
        }
    }
    try std.testing.expectEqual(@as(u32, 44), cfg_msgs[1].header.object_id);
    try std.testing.expectEqual(wire.xdg_surface.ev_configure, cfg_msgs[1].header.opcode);
    {
        var r = try wire.Reader.init(cfg_msgs[1].bytes);
        try std.testing.expectEqual(@as(u32, 77), try r.readU32());
    }

    // set_maximized triggers synthetic configure; ack_configure swallows synthetic serial.
    c2s_out.clearRetainingCapacity();
    s2c_out.clearRetainingCapacity();
    var max_req: std.ArrayList(u8) = .empty;
    defer max_req.deinit(alloc);
    try wire.writeMessage(&max_req, alloc, 45, wire.xdg_toplevel.req_set_maximized, &.{});
    try t.feedClient(max_req.items, 110, &c2s_out, &s2c_out);
    try std.testing.expectEqual(@as(usize, 0), c2s_out.items.len);

    const synth_msgs = try parseAll(alloc, s2c_out.items);
    defer alloc.free(synth_msgs);
    try std.testing.expectEqual(@as(usize, 2), synth_msgs.len);
    var sr = try wire.Reader.init(synth_msgs[1].bytes);
    const synth_serial = try sr.readU32();

    var ack_req: std.ArrayList(u8) = .empty;
    defer ack_req.deinit(alloc);
    try wire.writeMessage(&ack_req, alloc, 44, wire.xdg_surface.req_ack_configure, &.{synth_serial});
    try wire.writeMessage(&ack_req, alloc, 44, wire.xdg_surface.req_ack_configure, &.{77});
    try t.feedClient(ack_req.items, 111, &c2s_out, &s2c_out);

    const ack_msgs = try parseAll(alloc, c2s_out.items);
    defer alloc.free(ack_msgs);
    try std.testing.expectEqual(@as(usize, 1), ack_msgs.len);
    try std.testing.expectEqual(@as(u32, 45), ack_msgs[0].header.object_id);
    try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_ack_configure, ack_msgs[0].header.opcode);
    var ar = try wire.Reader.init(ack_msgs[0].bytes);
    try std.testing.expectEqual(@as(u32, 77), try ar.readU32());

    // Destroy decoration, toplevel, xdg_surface.
    c2s_out.clearRetainingCapacity();
    var dest: std.ArrayList(u8) = .empty;
    defer dest.deinit(alloc);
    try wire.writeMessage(&dest, alloc, 46, wire.zxdg_toplevel_decoration_v1.req_destroy, &.{});
    try wire.writeMessage(&dest, alloc, 45, wire.xdg_toplevel.req_destroy, &.{});
    try wire.writeMessage(&dest, alloc, 44, wire.xdg_surface.req_destroy, &.{});
    try t.feedClient(dest.items, 120, &c2s_out, &s2c_out);

    const d_msgs = try parseAll(alloc, c2s_out.items);
    defer alloc.free(d_msgs);
    try std.testing.expectEqual(@as(usize, 3), d_msgs.len);
    try std.testing.expectEqual(@as(u32, 46), d_msgs[0].header.object_id);
    try std.testing.expectEqual(wire.wl_region.req_destroy, d_msgs[0].header.opcode);
    try std.testing.expectEqual(@as(u32, 45), d_msgs[1].header.object_id);
    try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_destroy, d_msgs[1].header.opcode);
    try std.testing.expectEqual(@as(u32, 44), d_msgs[2].header.object_id);
    try std.testing.expectEqual(wire.zwlr_layer_shell_v1.req_destroy, d_msgs[2].header.opcode);
}

test "popup with widget parent rewrites parent to null and calls layer_surface.get_popup" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"size\":{\"width\":300,\"height\":200}}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);

    // Create widget A=44, B=45.
    var wreq: std.ArrayList(u8) = .empty;
    defer wreq.deinit(alloc);
    try appendGetXdgSurface(&wreq, alloc, 6, 44, 39);
    try appendGetToplevel(&wreq, alloc, 44, 45);
    try appendSetAppId(&wreq, alloc, 45, "chrome-widget1");
    try t.feedClient(wreq.items, 10, &c2s_out, &s2c_out);
    c2s_out.clearRetainingCapacity();

    // Create popup P=50, popup_id=51 with parent=44, positioner=9.
    var preq: std.ArrayList(u8) = .empty;
    defer preq.deinit(alloc);
    try appendGetXdgSurface(&preq, alloc, 6, 50, 49);
    try wire.writeMessage(&preq, alloc, 50, wire.xdg_surface.req_get_popup, &.{ 51, 44, 9 });
    try t.feedClient(preq.items, 20, &c2s_out, &s2c_out);

    const msgs = try parseAll(alloc, c2s_out.items);
    defer alloc.free(msgs);
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    // 0: get_xdg_surface(50, 49)
    try std.testing.expectEqual(wire.xdg_wm_base.req_get_xdg_surface, msgs[0].header.opcode);
    // 1: xdg_surface#50.get_popup(51, 0, 9)
    try std.testing.expectEqual(@as(u32, 50), msgs[1].header.object_id);
    try std.testing.expectEqual(wire.xdg_surface.req_get_popup, msgs[1].header.opcode);
    var r1 = try wire.Reader.init(msgs[1].bytes);
    try std.testing.expectEqual(@as(u32, 51), try r1.readU32());
    try std.testing.expectEqual(@as(u32, 0), try r1.readU32());
    try std.testing.expectEqual(@as(u32, 9), try r1.readU32());
    // 2: layer_surface#45.get_popup(51)
    try std.testing.expectEqual(@as(u32, 45), msgs[2].header.object_id);
    try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_get_popup, msgs[2].header.opcode);
    var r2 = try wire.Reader.init(msgs[2].bytes);
    try std.testing.expectEqual(@as(u32, 51), try r2.readU32());
}

test "hold released by sync and by timeout" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"size\":{\"width\":300,\"height\":200}}]}", null);
    defer cfg.deinit();

    // Release by sync
    {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(alloc);
        try appendGetXdgSurface(&req, alloc, 6, 44, 39);
        try appendGetToplevel(&req, alloc, 44, 45);

        var c2s_out: std.ArrayList(u8) = .empty;
        defer c2s_out.deinit(alloc);
        var s2c_out: std.ArrayList(u8) = .empty;
        defer s2c_out.deinit(alloc);

        try t.feedClient(req.items, 1000, &c2s_out, &s2c_out);
        try std.testing.expect(t.hold != null);
        try std.testing.expectEqual(@as(usize, 0), c2s_out.items.len);

        var sync_req: std.ArrayList(u8) = .empty;
        defer sync_req.deinit(alloc);
        try wire.writeMessage(&sync_req, alloc, wire.wl_display_id, wire.wl_display.req_sync, &.{99});
        try t.feedClient(sync_req.items, 1010, &c2s_out, &s2c_out);
        try std.testing.expect(t.hold == null);
        try std.testing.expectEqual(req.items.len + sync_req.items.len, c2s_out.items.len);
    }

    // Release by 100ms timeout
    {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(alloc);
        try appendGetXdgSurface(&req, alloc, 6, 44, 39);
        try appendGetToplevel(&req, alloc, 44, 45);

        var c2s_out: std.ArrayList(u8) = .empty;
        defer c2s_out.deinit(alloc);
        var s2c_out: std.ArrayList(u8) = .empty;
        defer s2c_out.deinit(alloc);

        try t.feedClient(req.items, 2000, &c2s_out, &s2c_out);
        try std.testing.expect(t.hold != null);
        try std.testing.expectEqual(@as(?u64, 50), t.holdRemainingMs(2050));
        try std.testing.expectEqual(@as(?u64, 0), t.holdRemainingMs(2100));

        try t.expireHold(2100, &c2s_out, &s2c_out);
        try std.testing.expect(t.hold == null);
        try std.testing.expectEqualSlices(u8, req.items, c2s_out.items);
    }
}

test "ID reuse after delete_id" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"size\":{\"width\":300,\"height\":200}}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);

    // Create widget with A=44, B=45, D=46.
    var req1: std.ArrayList(u8) = .empty;
    defer req1.deinit(alloc);
    try appendGetXdgSurface(&req1, alloc, 6, 44, 39);
    try appendGetToplevel(&req1, alloc, 44, 45);
    try appendGetToplevelDecoration(&req1, alloc, 7, 46, 45);
    try appendSetAppId(&req1, alloc, 45, "chrome-widget");
    try t.feedClient(req1.items, 10, &c2s_out, &s2c_out);

    // Server sends delete_id(44), delete_id(45), delete_id(46).
    var del: std.ArrayList(u8) = .empty;
    defer del.deinit(alloc);
    try wire.writeMessage(&del, alloc, wire.wl_display_id, wire.wl_display.ev_delete_id, &.{46});
    try wire.writeMessage(&del, alloc, wire.wl_display_id, wire.wl_display.ev_delete_id, &.{45});
    try wire.writeMessage(&del, alloc, wire.wl_display_id, wire.wl_display.ev_delete_id, &.{44});
    try t.feedServer(del.items, &s2c_out);

    // Reuse IDs 44, 45, 46 for a normal window — must pass through unchanged.
    c2s_out.clearRetainingCapacity();
    var req2: std.ArrayList(u8) = .empty;
    defer req2.deinit(alloc);
    try appendGetXdgSurface(&req2, alloc, 6, 44, 40);
    try appendGetToplevel(&req2, alloc, 44, 45);
    try appendGetToplevelDecoration(&req2, alloc, 7, 46, 45);
    try appendSetAppId(&req2, alloc, 45, "normal-app");
    try wire.writeMessage(&req2, alloc, 40, wire.wl_surface.req_commit, &.{});
    try t.feedClient(req2.items, 20, &c2s_out, &s2c_out);

    try std.testing.expectEqualSlices(u8, req2.items, c2s_out.items);
}

test "split at every byte offset produces identical output" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-fbbkopgjaekcadfebacnkpddbfoglabg-Default\",\"size\":{\"width\":400,\"height\":300}}]}", null);
    defer cfg.deinit();

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(alloc);
    try wire.writeMessage(&stream, alloc, wire.wl_display_id, wire.wl_display.req_get_registry, &.{2});
    try appendBind(&stream, alloc, 2, 1, "wl_compositor", 6, 4);
    try appendBind(&stream, alloc, 2, 2, "xdg_wm_base", 7, 6);
    try appendBind(&stream, alloc, 2, 3, "zxdg_decoration_manager_v1", 1, 7);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendGetToplevelDecoration(&req, alloc, 7, 46, 45);
    try appendSetAppId(&req, alloc, 45, "chrome-fbbkopgjaekcadfebacnkpddbfoglabg-Default");
    try appendSetTitle(&req, alloc, 45, "LayerProbe");
    try wire.writeMessage(&req, alloc, 45, wire.xdg_toplevel.req_set_min_size, &.{ 500, 53 });
    try wire.writeMessage(&req, alloc, 46, wire.zxdg_toplevel_decoration_v1.req_set_mode, &.{1});
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});

    // Reference output (whole buffer at once).
    var ref_c2s: std.ArrayList(u8) = .empty;
    defer ref_c2s.deinit(alloc);
    var ref_s2c: std.ArrayList(u8) = .empty;
    defer ref_s2c.deinit(alloc);
    {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);
        try t.feedClient(req.items, 0, &ref_c2s, &ref_s2c);
    }

    // Split at every single byte offset.
    var split: usize = 1;
    while (split < req.items.len) : (split += 1) {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);

        var c2s: std.ArrayList(u8) = .empty;
        defer c2s.deinit(alloc);
        var s2c: std.ArrayList(u8) = .empty;
        defer s2c.deinit(alloc);

        try t.feedClient(req.items[0..split], 0, &c2s, &s2c);
        try t.feedClient(req.items[split..], 0, &c2s, &s2c);

        try std.testing.expectEqualSlices(u8, ref_c2s.items, c2s.items);
        try std.testing.expectEqualSlices(u8, ref_s2c.items, s2c.items);
    }
}

/// The opcodes sent to `object`, in order.
fn opcodesFor(msgs: []const Msg, object: u32, out: []u16) []u16 {
    var n: usize = 0;
    for (msgs) |m| {
        if (m.header.object_id != object) continue;
        out[n] = m.header.opcode;
        n += 1;
    }
    return out[0..n];
}

test "a control datagram resizes a widget, sets its input region and keyboard" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"bar\",\"anchor\":[\"top\",\"left\",\"right\"],\"size\":{\"width\":0,\"height\":34},\"exclusive\":34,\"control\":\"/run/bar.sock\",\"keys\":[{\"from\":\"010302\",\"to\":\"00000000\"},{\"from\":\"1d1e2f\",\"to\":\"ff000080\"}]}]}", null);
    defer cfg.deinit();
    try std.testing.expectEqualSlices(config_mod.Key, &.{ .{ .from = 0xff010302, .to = 0 }, .{ .from = 0xff1d1e2f, .to = 0x80800000 } }, cfg.rules[0].keys);

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendGetToplevelDecoration(&req, alloc, 7, 46, 45);
    try appendSetAppId(&req, alloc, 45, "bar");
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_set_opaque_region, &.{50}); // dropped
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_attach, &.{51});
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});
    try t.feedClient(req.items, 0, &out, &events);
    var buf: [16]u16 = undefined;
    {
        const msgs = try parseAll(alloc, out.items);
        defer alloc.free(msgs);
        // attach, then the proxy's own opaque and input regions, then the commit.
        try std.testing.expectEqualSlices(u16, &.{
            wire.wl_surface.req_attach,
            wire.wl_surface.req_set_opaque_region,
            wire.wl_surface.req_set_input_region,
            wire.wl_surface.req_commit,
        }, opcodesFor(msgs, 39, &buf));
    }

    out.clearRetainingCapacity();
    try t.resize(.{ .surface = .{ .height = 400, .keyboard = 1, .x = 500, .y = 34, .w = 360, .h = 366 } }, &out);
    {
        const msgs = try parseAll(alloc, out.items);
        defer alloc.free(msgs);
        try std.testing.expectEqualSlices(u16, &.{
            wire.zwlr_layer_surface_v1.req_set_size,
            wire.zwlr_layer_surface_v1.req_set_keyboard_interactivity,
        }, opcodesFor(msgs, 45, &buf));
        // The decoration's stand-in region: emptied, the bar's strip, the panel.
        try std.testing.expectEqualSlices(u16, &.{
            wire.wl_region.req_subtract,
            wire.wl_region.req_add,
            wire.wl_region.req_add,
        }, opcodesFor(msgs, 46, &buf));
        try std.testing.expectEqualSlices(u16, &.{
            wire.wl_surface.req_set_input_region,
            wire.wl_surface.req_commit,
        }, opcodesFor(msgs, 39, &buf));
    }

    // Between an attach and its commit, the proxy must not commit for the client.
    req.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_attach, &.{51});
    try t.feedClient(req.items, 0, &out, &events);
    try t.resize(.{ .surface = .{ .height = 34, .keyboard = 0 } }, &out);
    try std.testing.expectError(error.UnknownMethod, command(&cfg, &t,
        \\{"method":"nonsense","params":{}}
    , false, &out));
    {
        const msgs = try parseAll(alloc, out.items);
        defer alloc.free(msgs);
        try std.testing.expectEqualSlices(u16, &.{
            wire.wl_surface.req_attach,
            wire.wl_surface.req_set_input_region,
        }, opcodesFor(msgs, 39, &buf));
    }
}

test "config rejects zero size on unstretched axes" {
    const alloc = std.testing.allocator;
    var eb: config_mod.Config.ErrBuf = .{};

    try std.testing.expectError(
        error.UnstretchedZeroWidth,
        config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w\",\"size\":{\"width\":0,\"height\":260}}]}", &eb),
    );
    try std.testing.expect(std.mem.indexOf(u8, eb.slice(), "width") != null);

    eb = .{};
    try std.testing.expectError(
        error.UnstretchedZeroHeight,
        config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w\",\"size\":{\"width\":360,\"height\":0}}]}", &eb),
    );
    try std.testing.expect(std.mem.indexOf(u8, eb.slice(), "height") != null);

    eb = .{};
    try std.testing.expectError(
        error.UnstretchedZeroWidth,
        config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w\",\"anchor\":[\"left\"],\"size\":{\"width\":0,\"height\":0}}]}", &eb),
    );

    // Valid stretched configurations must pass.
    var c1 = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-a\",\"anchor\":[\"left\",\"right\",\"bottom\"],\"size\":{\"width\":0,\"height\":48}}]}", null);
    defer c1.deinit();
    var c2 = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-b\",\"anchor\":[\"top\",\"bottom\",\"right\"],\"size\":{\"width\":320,\"height\":0}}]}", null);
    defer c2.deinit();
    var c3 = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-c\",\"anchor\":[\"top\",\"bottom\",\"left\",\"right\"],\"size\":{\"width\":0,\"height\":0}}]}", null);
    defer c3.deinit();
}

test "config errors name the problem" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { text: []const u8, err: anyerror, says: []const u8 }{
        .{ .text = "{\"widgets\":[{\"app_id\":\"a\",\"sizes\":1}]}", .err = error.UnknownField, .says = "\"sizes\"" },
        .{ .text = "{\"widget\":[]}", .err = error.UnknownField, .says = "\"widget\"" },
        .{ .text = "{\"widgets\":[{\"app_id\":\"a\",\n\"layer\":\"middle\"}]}", .err = error.InvalidEnumTag, .says = "InvalidEnumTag at \"middle\"" },
        .{ .text = "{\"widgets\":[{\"layer\":\"top\"}]}", .err = error.MissingField, .says = "app_id" },
        .{ .text = "{\"widgets\":[{\"app_id\":\"a\",\"anchor\":[]}]}", .err = error.InvalidConfig, .says = "widgets[0]: anchor" },
        .{ .text = "{\"widgets\":[{\"app_id\":\"a\",\"keys\":[{\"from\":\"12345\",\"to\":\"00000000\"}]}]}", .err = error.InvalidConfig, .says = "key colour" },
        .{ .text = "a layer=top\n", .err = error.SyntaxError, .says = "line 1" },
    };
    for (cases) |case| {
        var eb: config_mod.Config.ErrBuf = .{};
        try std.testing.expectError(case.err, config_mod.Config.parse(alloc, case.text, &eb));
        try std.testing.expect(std.mem.indexOf(u8, eb.slice(), case.says) != null);
    }
}

test "no set_window_geometry sequence can ever cause a set_size" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"size\":{\"width\":360,\"height\":260}}]}",
        "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"anchor\":[\"left\",\"right\",\"top\"],\"size\":{\"width\":0,\"height\":260}}]}",
        "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"anchor\":[\"top\",\"bottom\",\"right\"],\"size\":{\"width\":360,\"height\":0}}]}",
        "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"anchor\":[\"top\",\"bottom\",\"left\",\"right\"],\"size\":{\"width\":0,\"height\":0}}]}",
    };

    for (cases) |cfg_text| {
        var cfg = try config_mod.Config.parse(alloc, cfg_text, null);
        defer cfg.deinit();

        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try setupGlobals(&t, alloc, true);

        var c2s_out: std.ArrayList(u8) = .empty;
        defer c2s_out.deinit(alloc);
        var s2c_out: std.ArrayList(u8) = .empty;
        defer s2c_out.deinit(alloc);

        // Create widget A=44, B=45 with an initial set_window_geometry before commit.
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(alloc);
        try appendGetXdgSurface(&req, alloc, 6, 44, 39);
        try appendGetToplevel(&req, alloc, 44, 45);
        try appendSetAppId(&req, alloc, 45, "chrome-widget");
        try wire.writeMessage(&req, alloc, 44, wire.xdg_surface.req_set_window_geometry, &.{ 16, 10, 884, 645 });
        try wire.writeMessage(&req, alloc, 39, wire.wl_surface.req_commit, &.{});
        try t.feedClient(req.items, 10, &c2s_out, &s2c_out);

        // Drop creation burst output before testing subsequent geometry requests.
        c2s_out.clearRetainingCapacity();

        // Deliver a compositor configure first.
        var srv: std.ArrayList(u8) = .empty;
        defer srv.deinit(alloc);
        try wire.writeMessage(&srv, alloc, 45, wire.zwlr_layer_surface_v1.ev_configure, &.{ 12, 360, 260 });
        try t.feedServer(srv.items, &s2c_out);

        // Throw a barrage of set_window_geometry requests at the widget.
        var geom: std.ArrayList(u8) = .empty;
        defer geom.deinit(alloc);
        const samples = [_][4]i32{
            .{ 16, 10, 913, 1018 },
            .{ 10, 10, 500, 260 },
            .{ 0, 0, 360, 260 },
            .{ 0, 0, 361, 261 },
            .{ 0, 0, 1, 1 },
            .{ 0, 0, 0, 0 },
            .{ -5, -5, 400, 300 },
            .{ 0, 0, 800, 600 },
        };
        for (samples) |g| {
            try wire.writeMessage(&geom, alloc, 44, wire.xdg_surface.req_set_window_geometry, &.{ @bitCast(g[0]), @bitCast(g[1]), @bitCast(g[2]), @bitCast(g[3]) });
        }
        try t.feedClient(geom.items, 20, &c2s_out, &s2c_out);

        // Zero bytes may be forwarded (in particular, zero set_size requests).
        try std.testing.expectEqual(@as(usize, 0), c2s_out.items.len);
    }
}

test "fullscreen requests are answered with a tiled configure and the ack is swallowed" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-w*\",\"size\":{\"width\":360,\"height\":260}}]}", null);
    defer cfg.deinit();

    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);

    var c2s_out: std.ArrayList(u8) = .empty;
    defer c2s_out.deinit(alloc);
    var s2c_out: std.ArrayList(u8) = .empty;
    defer s2c_out.deinit(alloc);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try appendGetXdgSurface(&req, alloc, 6, 44, 39);
    try appendGetToplevel(&req, alloc, 44, 45);
    try appendSetAppId(&req, alloc, 45, "chrome-widget");
    try t.feedClient(req.items, 10, &c2s_out, &s2c_out);

    // Server sends initial configure(50, 360, 260).
    var srv: std.ArrayList(u8) = .empty;
    defer srv.deinit(alloc);
    try wire.writeMessage(&srv, alloc, 45, wire.zwlr_layer_surface_v1.ev_configure, &.{ 50, 360, 260 });
    try t.feedServer(srv.items, &s2c_out);

    const ops = [_]u16{
        wire.xdg_toplevel.req_unset_fullscreen,
        wire.xdg_toplevel.req_set_fullscreen,
        wire.xdg_toplevel.req_set_maximized,
        wire.xdg_toplevel.req_unset_maximized,
    };
    for (ops) |op| {
        c2s_out.clearRetainingCapacity();
        s2c_out.clearRetainingCapacity();

        var state_req: std.ArrayList(u8) = .empty;
        defer state_req.deinit(alloc);
        if (op == wire.xdg_toplevel.req_set_fullscreen) {
            try wire.writeMessage(&state_req, alloc, 45, op, &.{0});
        } else {
            try wire.writeMessage(&state_req, alloc, 45, op, &.{});
        }
        try t.feedClient(state_req.items, 20, &c2s_out, &s2c_out);
        try std.testing.expectEqual(@as(usize, 0), c2s_out.items.len);

        const evs = try parseAll(alloc, s2c_out.items);
        defer alloc.free(evs);
        try std.testing.expectEqual(@as(usize, 2), evs.len);
        try std.testing.expectEqual(wire.xdg_toplevel.ev_configure, evs[0].header.opcode);
        var tr = try wire.Reader.init(evs[0].bytes);
        try std.testing.expectEqual(@as(i32, 360), try tr.readI32());
        try std.testing.expectEqual(@as(i32, 260), try tr.readI32());
        const arr = try tr.readArray();
        // Never reports fullscreen, whatever the client asked for.
        const want = [_]u32{ wire.xdg_toplevel.state_activated, 5, 6, 7, 8 };
        try std.testing.expectEqual(want.len * 4, arr.len);
        for (want, 0..) |w, idx| {
            try std.testing.expectEqual(w, std.mem.readInt(u32, arr[idx * 4 ..][0..4], .little));
        }

        var sr = try wire.Reader.init(evs[1].bytes);
        const synth_serial = try sr.readU32();
        try std.testing.expect(synth_serial != 50);

        var ack: std.ArrayList(u8) = .empty;
        defer ack.deinit(alloc);
        try wire.writeMessage(&ack, alloc, 44, wire.xdg_surface.req_ack_configure, &.{synth_serial});
        try t.feedClient(ack.items, 21, &c2s_out, &s2c_out);
        try std.testing.expectEqual(@as(usize, 0), c2s_out.items.len);
    }

    // A real configure serial must still be forwarded.
    c2s_out.clearRetainingCapacity();
    var real_ack: std.ArrayList(u8) = .empty;
    defer real_ack.deinit(alloc);
    try wire.writeMessage(&real_ack, alloc, 44, wire.xdg_surface.req_ack_configure, &.{50});
    try t.feedClient(real_ack.items, 22, &c2s_out, &s2c_out);
    const forwarded = try parseAll(alloc, c2s_out.items);
    defer alloc.free(forwarded);
    try std.testing.expectEqual(@as(usize, 1), forwarded.len);
    try std.testing.expectEqual(wire.zwlr_layer_surface_v1.req_ack_configure, forwarded[0].header.opcode);
    var ar = try wire.Reader.init(forwarded[0].bytes);
    try std.testing.expectEqual(@as(u32, 50), try ar.readU32());
}

test "malformed wire messages return MalformedMessage" {
    const alloc = std.testing.allocator;
    const cfg = config_mod.Config.empty(alloc);

    // size < 8
    {
        var buf: [8]u8 = @splat(0);
        std.mem.writeInt(u32, buf[4..8], 4 << 16, .little);
        try std.testing.expectError(error.MalformedMessage, wire.parseHeader(&buf));
    }
    // size not multiple of 4
    {
        var buf: [8]u8 = @splat(0);
        std.mem.writeInt(u32, buf[4..8], 10 << 16, .little);
        try std.testing.expectError(error.MalformedMessage, wire.parseHeader(&buf));
    }
    // string overrunning message
    {
        var msg: [12]u8 = @splat(0);
        std.mem.writeInt(u32, msg[4..8], 12 << 16, .little);
        std.mem.writeInt(u32, msg[8..12], 100, .little);
        var r = try wire.Reader.init(&msg);
        try std.testing.expectError(error.MalformedMessage, r.readString());
    }
    // translator returns error on malformed stream without crashing
    {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        var c2s: std.ArrayList(u8) = .empty;
        defer c2s.deinit(alloc);
        var s2c: std.ArrayList(u8) = .empty;
        defer s2c.deinit(alloc);
        var bad: [8]u8 = @splat(0);
        std.mem.writeInt(u32, bad[4..8], 11 << 16, .little);
        try std.testing.expectError(error.MalformedMessage, t.feedClient(&bad, 0, &c2s, &s2c));
    }
}

test "SCM_RIGHTS descriptor order over socketpair" {
    var sv: [2]linux.fd_t = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sv);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    defer _ = linux.close(sv[0]);
    defer _ = linux.close(sv[1]);

    // Create 3 distinct pipes and write markers so we can verify exact order.
    var send_fds: [3]linux.fd_t = undefined;
    var write_ends: [3]linux.fd_t = undefined;
    for (0..3) |i| {
        var p: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })));
        send_fds[i] = p[0];
        write_ends[i] = p[1];
        const marker = [1]u8{@intCast('A' + i)};
        _ = linux.write(p[1], &marker, 1);
    }
    defer for (send_fds) |f| {
        _ = linux.close(f);
    };
    defer for (write_ends) |f| {
        _ = linux.close(f);
    };

    const sr = socket.sendWithFds(sv[0], "hello", &send_fds);
    switch (sr) {
        .sent => |s| {
            try std.testing.expectEqual(@as(usize, 5), s.nbytes);
            try std.testing.expectEqual(@as(usize, 3), s.nfds);
        },
        else => return error.UnexpectedSendResult,
    }

    var rbuf: [64]u8 = undefined;
    var rfds: [8]linux.fd_t = undefined;
    const rr = socket.recvWithFds(sv[1], &rbuf, &rfds);
    switch (rr) {
        .data => |d| {
            try std.testing.expectEqualStrings("hello", rbuf[0..d.nbytes]);
            try std.testing.expectEqual(@as(usize, 3), d.nfds);
            defer for (rfds[0..d.nfds]) |f| {
                _ = linux.close(f);
            };
            for (0..3) |i| {
                var b: [1]u8 = undefined;
                const n = linux.read(rfds[i], &b, 1);
                try std.testing.expectEqual(@as(usize, 1), n);
                try std.testing.expectEqual(@as(u8, @intCast('A' + i)), b[0]);
            }
        },
        else => return error.UnexpectedRecvResult,
    }
}

fn findPrefixEndForGlobal(s2c: []const u8) !usize {
    var off: usize = 0;
    while (off + wire.header_size <= s2c.len) {
        const hdr = try wire.parseHeader(s2c[off..]);
        if (s2c.len - off < hdr.size) break;
        const msg = s2c[off .. off + hdr.size];
        off += hdr.size;
        if (hdr.object_id == 2 and hdr.opcode == wire.wl_registry.ev_global) {
            var r = try wire.Reader.init(msg);
            _ = try r.readU32();
            const iface = (try r.readString()) orelse "";
            if (std.mem.eql(u8, iface, wire.zwlr_layer_shell_v1.interface_name)) {
                return off;
            }
        }
    }
    return error.LayerShellGlobalNotFound;
}

test "recorded Chromium fixture replay split at every byte offset" {
    const alloc = std.testing.allocator;
    const raw_c2s = @embedFile("fixture_c2s");
    const raw_s2c = @embedFile("fixture_s2c");

    var cfg = try config_mod.Config.parse(alloc, "{\"widgets\":[{\"app_id\":\"chrome-*\",\"size\":{\"width\":360,\"height\":260},\"margin\":{\"top\":12,\"right\":12},\"keyboard\":\"on_demand\"}]}", null);
    defer cfg.deinit();

    // Split after wl_display.get_registry so wl_registry#2 is tracked before
    // feeding the initial wl_registry.global burst from s2c.
    const first_hdr = try wire.parseHeader(raw_c2s);
    const reg_end: usize = first_hdr.size;
    const s2c_prefix_end = try findPrefixEndForGlobal(raw_s2c);
    const rest_c2s = raw_c2s[reg_end..];

    var ref_c2s: std.ArrayList(u8) = .empty;
    defer ref_c2s.deinit(alloc);
    var ref_s2c: std.ArrayList(u8) = .empty;
    defer ref_s2c.deinit(alloc);
    {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();
        try t.feedClient(raw_c2s[0..reg_end], 0, &ref_c2s, &ref_s2c);
        try t.feedServer(raw_s2c[0..s2c_prefix_end], &ref_s2c);
        try t.feedClient(rest_c2s, 10, &ref_c2s, &ref_s2c);
    }

    // Verify key translations happened on the real Chromium trace.
    const out_c2s = try parseAll(alloc, ref_c2s.items);
    defer alloc.free(out_c2s);
    var saw_ls_bind = false;
    var saw_get_ls = false;
    var saw_fake_region = false;
    var saw_ls_destroy = false;
    var saw_shell_destroy = false;
    var saw_normal_xdg_45 = false;
    var widget_set_size_count: usize = 0;
    for (out_c2s) |m| {
        if (m.header.object_id == 2 and m.header.opcode == wire.wl_registry.req_bind) {
            var r = try wire.Reader.init(m.bytes);
            _ = try r.readU32();
            const iface = (try r.readString()) orelse "";
            if (std.mem.eql(u8, iface, wire.zwlr_layer_shell_v1.interface_name)) {
                saw_ls_bind = true;
            }
        } else if (m.header.object_id == 57 and m.header.opcode == wire.zwlr_layer_shell_v1.req_get_layer_surface) {
            saw_get_ls = true;
        } else if (m.header.object_id == 58 and m.header.opcode == wire.zwlr_layer_surface_v1.req_set_size) {
            widget_set_size_count += 1;
            var r = try wire.Reader.init(m.bytes);
            try std.testing.expectEqual(@as(u32, 360), try r.readU32());
            try std.testing.expectEqual(@as(u32, 260), try r.readU32());
        } else if (m.header.object_id == 4 and m.header.opcode == wire.wl_compositor.req_create_region) {
            var r = try wire.Reader.init(m.bytes);
            if ((try r.readU32()) == 59) saw_fake_region = true;
        } else if (m.header.object_id == 58 and m.header.opcode == wire.zwlr_layer_surface_v1.req_destroy) {
            saw_ls_destroy = true;
        } else if (m.header.object_id == 57 and m.header.opcode == wire.zwlr_layer_shell_v1.req_destroy) {
            saw_shell_destroy = true;
        } else if (m.header.object_id == 6 and m.header.opcode == wire.xdg_wm_base.req_get_xdg_surface) {
            var r = try wire.Reader.init(m.bytes);
            if ((try r.readU32()) == 45) saw_normal_xdg_45 = true;
        }
    }
    try std.testing.expect(saw_ls_bind);
    try std.testing.expect(saw_get_ls);
    try std.testing.expect(saw_fake_region);
    try std.testing.expect(saw_ls_destroy);
    try std.testing.expect(saw_shell_destroy);
    try std.testing.expect(saw_normal_xdg_45);
    // Exactly one set_size from the initial creation burst; set_window_geometry dropped.
    try std.testing.expectEqual(@as(usize, 1), widget_set_size_count);

    const out_s2c = try parseAll(alloc, ref_s2c.items);
    defer alloc.free(out_s2c);
    var saw_ssd = false;
    for (out_s2c) |m| {
        if (m.header.object_id == 59 and m.header.opcode == wire.zxdg_toplevel_decoration_v1.ev_configure) {
            var r = try wire.Reader.init(m.bytes);
            if ((try r.readU32()) == wire.zxdg_toplevel_decoration_v1.mode_server_side) saw_ssd = true;
        }
    }
    try std.testing.expect(saw_ssd);

    // Split the entire recorded Chromium c2s stream at every single byte offset.
    var split: usize = 1;
    while (split < rest_c2s.len) : (split += 1) {
        var t = translator_mod.Translator.init(alloc, &cfg);
        defer t.deinit();

        var c2s: std.ArrayList(u8) = .empty;
        defer c2s.deinit(alloc);
        var s2c: std.ArrayList(u8) = .empty;
        defer s2c.deinit(alloc);

        try t.feedClient(raw_c2s[0..reg_end], 0, &c2s, &s2c);
        try t.feedServer(raw_s2c[0..s2c_prefix_end], &s2c);
        try t.feedClient(rest_c2s[0..split], 10, &c2s, &s2c);
        try t.feedClient(rest_c2s[split..], 10, &c2s, &s2c);

        try std.testing.expectEqualSlices(u8, ref_c2s.items, c2s.items);
        try std.testing.expectEqualSlices(u8, ref_s2c.items, s2c.items);
    }
}

test "dynamic exact registration rejects conflicts, anonymous registration and bad sizes" {
    var cfg = config_mod.Config.dynamic(std.testing.allocator, "control");
    defer cfg.deinit();
    try std.testing.expect(cfg.dialogSize("chrome-localhost__md-dialog-400x205-Default") == null);
    const dialog =
        \\{"id":1,"method":"register","params":{"window":"d","dialog":{"app_id":"file","width":300,"height":200}}}
    ;
    try std.testing.expectError(error.NoReplyAddress, command(&cfg, null, dialog, false, null));
    try command(&cfg, null, dialog, true, null);
    try command(&cfg, null, dialog, true, null);
    try std.testing.expectEqual(1, cfg.registrations.items.len);
    try std.testing.expectEqual(config_mod.DialogSize{ .width = 300, .height = 200 }, cfg.dialogSize("file").?);
    try std.testing.expect(cfg.dialogSize("file-other") == null);
    try std.testing.expectError(error.ConflictingRegistration, command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"d","widget":{"app_id":"another"}}}
    , true, null));
    try std.testing.expectError(error.ConflictingRegistration, command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"other","widget":{"app_id":"file"}}}
    , true, null));
    try std.testing.expectError(error.InvalidAppId, command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"a","widget":{"app_id":"file*"}}}
    , true, null));
    try std.testing.expectError(error.InvalidSize, command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"a","dialog":{"app_id":"other","width":0,"height":200}}}
    , true, null));
    try command(&cfg, null,
        \\{"method":"unregister","params":{"window":"d"}}
    , false, null);
    try std.testing.expect(cfg.dialogSize("file") == null);
}

test "late widget registrations isolate updates and unregister safely with live surfaces" {
    const alloc = std.testing.allocator;
    var cfg = config_mod.Config.dynamic(alloc, "control");
    defer cfg.deinit();
    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);
    try std.testing.expect(cfg.hasKeys());

    const first =
        \\{"id":1,"method":"register","params":{"window":"one","widget":{"app_id":"bar","control":"popout","keys":[{"from":"010302","to":"00000000"}]}}}
    ;
    try command(&cfg, null, first, true, null);
    try command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"two","widget":{"app_id":"panel","anchor":[],"control":"popout"}}}
    , true, null);
    try std.testing.expectEqual(0, cfg.match("panel").?.anchor);
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(alloc);
    for ([_]u32{ 45, 55 }, [_][]const u8{ "bar", "panel" }) |tid, name| {
        try appendGetXdgSurface(&req, alloc, 6, tid - 1, tid - 2);
        try appendGetToplevel(&req, alloc, tid - 1, tid);
        try appendGetToplevelDecoration(&req, alloc, 7, tid + 1, tid);
        try appendSetAppId(&req, alloc, tid, name);
    }
    try t.feedClient(req.items, 0, &out, &events);
    out.clearRetainingCapacity();
    try t.resize(.{ .surface = .{ .height = 400, .keyboard = 1 } }, &out);
    try std.testing.expectError(error.Overflow, command(&cfg, &t,
        \\{"method":"resize","params":{"window":"one","surface":{"height":400,"keyboard":2}}}
    , false, &out));
    try std.testing.expectError(error.InvalidRegion, t.resize(.{ .window = "one", .surface = .{ .height = 400, .keyboard = 1, .x = 0, .y = 0, .w = 0, .h = 2 } }, &out));
    try std.testing.expectEqual(0, out.items.len);
    try t.resize(.{ .window = "one", .surface = .{ .height = 400, .keyboard = 1, .x = 20, .y = 300, .w = 200, .h = 100 } }, &out);
    var buf: [16]u16 = undefined;
    const msgs = try parseAll(alloc, out.items);
    defer alloc.free(msgs);
    try std.testing.expectEqual(2, opcodesFor(msgs, 45, &buf).len);
    try std.testing.expectEqual(0, opcodesFor(msgs, 55, &buf).len);

    try command(&cfg, null,
        \\{"method":"unregister","params":{"window":"one"}}
    , false, null);
    try std.testing.expect(cfg.match("bar") == null);
    try command(&cfg, null, first, true, null);
    out.clearRetainingCapacity();
    try t.resize(.{ .window = "one", .surface = .{ .height = 400, .keyboard = 1 } }, &out);
    try std.testing.expectEqual(0, out.items.len);
    try t.resize(.{ .window = "two", .surface = .{ .height = 400, .keyboard = 1 } }, &out);
    try std.testing.expect(out.items.len > 0);
}

test "only unclaimed widgets need a hold and unrelated windows cannot consume one" {
    const alloc = std.testing.allocator;
    var cfg = config_mod.Config.dynamic(alloc, "control");
    defer cfg.deinit();
    var t = translator_mod.Translator.init(alloc, &cfg);
    defer t.deinit();
    try setupGlobals(&t, alloc, true);
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(alloc);

    try command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"dialog","dialog":{"app_id":"ask","width":400,"height":205}}}
    , true, null);
    try appendGetXdgSurface(&req, alloc, 6, 44, 43);
    try t.feedClient(req.items, 0, &out, &events);
    try std.testing.expect(t.hold == null);
    try std.testing.expectEqualSlices(u8, req.items, out.items);

    try command(&cfg, null,
        \\{"id":1,"method":"register","params":{"window":"one","widget":{"app_id":"bar"}}}
    , true, null);
    for ([_]u32{ 55, 65 }, [_][]const u8{ "other", "bar" }) |tid, id| {
        req.clearRetainingCapacity();
        try appendGetXdgSurface(&req, alloc, 6, tid - 1, tid - 2);
        try appendGetToplevel(&req, alloc, tid - 1, tid);
        try t.feedClient(req.items, 1, &out, &events);
        try std.testing.expect(t.hold != null);
        req.clearRetainingCapacity();
        try appendSetAppId(&req, alloc, tid, id);
        try t.feedClient(req.items, 2, &out, &events);
        try std.testing.expect(t.hold == null);
    }
    try std.testing.expect(!cfg.expectsWidget());
    try std.testing.expect(cfg.match("bar") == null);
    req.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try appendGetXdgSurface(&req, alloc, 6, 74, 73);
    try t.feedClient(req.items, 3, &out, &events);
    try std.testing.expect(t.hold == null);
    try std.testing.expectEqualSlices(u8, req.items, out.items);
}
