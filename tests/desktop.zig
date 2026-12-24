const std = @import("std");
const Window = @import("../src-zig/desktop.zig");
const t = std.testing;

test "window roles and identity must be unambiguous" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rule: Window.Rule = .{ .fixed_size = .{ .width = 400, .height = 205 } };
    const dialog = try rule.message(a, "ask-123");
    try t.expect(std.mem.find(u8, dialog, "chrome-localhost__ask-123-Default") != null);
    try t.expectError(error.InvalidWindowName, rule.message(a, "bad/path"));
    rule.widget = .{ .width = 0, .height = 34, .anchor = &.{.top} };
    try t.expectError(error.ConflictingRoles, rule.message(a, "bar"));
    rule.fixed_size = null;
    try t.expectError(error.InvalidWidth, rule.message(a, "bar"));
    rule.widget.?.anchor = &.{ .left, .right, .left };
    try t.expectError(error.DuplicateAnchor, rule.message(a, "bar"));
    rule.widget.?.anchor = &.{ .left, .right };
    const widget = try rule.message(a, "bar");
    try t.expect(std.mem.find(u8, widget, "010302") == null);
    try t.expect(std.mem.find(u8, widget, "control") == null);
}

test "popout updates target one window and require complete rectangles" {
    var buf: [256]u8 = undefined;
    var surface: Window.Surface = .{ .height = 34, .keyboard = 0 };
    try t.expectEqualStrings("@one 34 0", try surface.formatUpdate(&buf, "one"));
    surface.x = 1;
    try t.expectError(error.InvalidRegion, surface.formatUpdate(&buf, "one"));
    surface = .{ .height = 560, .keyboard = 1, .x = 1, .y = 34, .w = 300, .h = 200 };
    try t.expectEqualStrings("@two 560 1 1 34 300 200", try surface.formatUpdate(&buf, "two"));
    surface.w = 0;
    try t.expectError(error.InvalidRegion, surface.formatUpdate(&buf, "two"));
}

test "the registration of a widget matches the layer proxy's schema" {
    const schema = @import("../wlproxy/src/schema.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const rule: Window.Rule = .{ .widget = .{
        .anchor = &.{ .top, .left, .right },
        .width = 0,
        .height = 34,
        .exclusive = 34,
        .transparent = true,
        .popouts = true,
    } };
    const text = try rule.message(arena.allocator(), "bar-123");
    const Request = struct { op: []const u8, id: []const u8, widget: schema.Widget };
    const req = try std.json.parseFromSliceLeaky(Request, arena.allocator(), text, .{});
    try t.expectEqualStrings("register", req.op);
    try t.expectEqualStrings("bar-123", req.id);
    const bar = req.widget;
    try t.expectEqualStrings("chrome-localhost__bar-123-Default", bar.app_id);
    try t.expectEqualSlices(schema.Edge, &.{ .top, .left, .right }, bar.anchor);
    try t.expectEqual(schema.Size{ .width = 0, .height = 34 }, bar.size);
    try t.expectEqual(@as(i32, 34), bar.exclusive);
    try t.expectEqualStrings("popout", bar.control.?);
    try t.expectEqualStrings("010302", bar.keys[0].from);
    try t.expectEqualStrings("00000000", bar.keys[0].to);
}
