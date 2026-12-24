const subject = @import("../runtime/aerogel.zig");
const std = @import("std");
const blobBuf = subject.blobBuf;
const __aerogel_free_ptr = subject.__aerogel_free_ptr;
const Arena = subject.Arena;
const exportLibrary = subject.exportLibrary;

const TestOut = extern struct { value: i32 };

fn testAnswer(arena: *Arena) !TestOut {
    _ = arena;
    return .{ .value = 42 };
}

fn testNothing() !void {}

// One test, because a binary can only export one library.
test "exportLibrary: names from the fields, and what each kind of function returns" {
    const exports = exportLibrary(.{ .functions = .{ .answer = testAnswer, .nothing = testNothing, .fails = testFails } });
    const defs = exports.__aerogel_export_functions().?;
    try std.testing.expectEqualStrings("answer", std.mem.span(defs[0].name.?));
    try std.testing.expectEqualStrings("nothing", std.mem.span(defs[1].name.?));
    try std.testing.expect(defs[3].name == null);
    try std.testing.expectEqualStrings("TestOut", std.mem.span(defs[0].outputType.?));

    var out: ?*anyopaque = null;
    var len: u32 = 0;
    const call: *const fn ([*]const u8, u32, *?*anyopaque, *u32) callconv(.c) void = @ptrCast(@alignCast(defs[0].funcPtr.?));
    call("", 0, &out, &len);
    defer __aerogel_free_ptr(out);
    const got: *const TestOut = @ptrCast(@alignCast(out.?));
    try std.testing.expectEqual(@as(i32, 42), got.value);

    // A void function returns an empty buffer, and null only when it fails.
    for (defs[1..3], [_]bool{ true, false }) |def, succeeds| {
        var void_out: ?*anyopaque = null;
        const void_call: @TypeOf(call) = @ptrCast(@alignCast(def.funcPtr.?));
        void_call("", 0, &void_out, &len);
        defer __aerogel_free_ptr(void_out);
        try std.testing.expectEqual(succeeds, void_out != null);
        try std.testing.expectEqual(@as(u32, 0), len);
    }
}

fn testFails() !void {
    return error.Failed;
}

test "blobBuf payloads are freed by __aerogel_free_ptr" {
    const buf = blobBuf(64) orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(usize, 64), buf.len);
    @memset(buf, 7);
    __aerogel_free_ptr(buf.ptr);
}
