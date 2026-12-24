const std = @import("std");
const Window = @import("../src-zig/desktop.zig");
const t = std.testing;

test "window roles and identity must be unambiguous" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rule: Window.Rule = .{ .fixed_size = .{ .width = 400, .height = 205 } };
    const dialog = try rule.register(a, "ask-123");
    try t.expectEqualStrings("chrome-localhost__ask-123-Default", dialog.dialog.?.app_id);
    try t.expectError(error.InvalidWindowName, rule.register(a, "bad/path"));
    rule.widget = .{ .width = 0, .height = 34, .anchor = &.{.top} };
    try t.expectError(error.ConflictingRoles, rule.register(a, "bar"));
    rule.fixed_size = null;
    try t.expectError(error.InvalidWidth, rule.register(a, "bar"));
    rule.widget.?.anchor = &.{ .left, .right, .left };
    try t.expectError(error.DuplicateAnchor, rule.register(a, "bar"));
    rule.widget.?.anchor = &.{ .left, .right };
    const widget = try rule.register(a, "bar");
    try t.expectEqual(0, widget.widget.?.keys.len);
    try t.expectEqual(null, widget.widget.?.control);
}

test "a surface needs a complete rectangle" {
    var surface: Window.Surface = .{ .height = 34, .keyboard = 0 };
    try t.expectEqual(null, try surface.area());
    surface.x = 1;
    try t.expectError(error.InvalidRegion, surface.area());
    surface = .{ .height = 560, .keyboard = 1, .x = 1, .y = 34, .w = 300, .h = 200 };
    try t.expectEqual(Window.Surface.Rect{ .x = 1, .y = 34, .w = 300, .h = 200 }, (try surface.area()).?);
    surface.w = 0;
    try t.expectError(error.InvalidRegion, surface.area());
}
