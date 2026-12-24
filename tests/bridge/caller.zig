const subject = @import("../../src-zig/bridge/caller.zig");
const std = @import("std");
const builtin_fs_mod = @import("../../src-zig/files/builtin_fs.zig");
const OutputOwner = subject.OutputOwner;
const resolve = subject.resolve;
const call = subject.call;
const freeOutput = subject.freeOutput;

test "caller: resolve distinguishes missing capabilities and unknown ids" {
    try std.testing.expectError(error.NoCapabilities, resolve(null, null, 0));

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const files = try @import("../../src-zig/files/grants.zig").FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]builtin_fs_mod.Root{.{ .path = "." }};
    const b = (try builtin_fs_mod.BuiltinFs.init(alloc, root, .{ .roots = &roots }, files, null)).?;
    defer b.deinit();

    const first = try resolve(null, b, 0);
    try std.testing.expectEqualStrings(builtin_fs_mod.function_names[0], first.name);
    try std.testing.expect(!first.is_async);

    try std.testing.expectError(error.UnknownFunction, resolve(null, b, @intCast(builtin_fs_mod.function_names.len)));

    const res = call(alloc, null, b, 0, false, 1, "{}");
    switch (res) {
        .output => |out| {
            defer freeOutput(alloc, null, out);
            try std.testing.expectEqual(OutputOwner.allocator, out.owner);
            try std.testing.expect(out.bytes.len > 0);
        },
        else => return error.TestUnexpectedResult,
    }

    const bad = call(alloc, null, b, 0, true, 1, "{}");
    switch (bad) {
        .err => |msg| try std.testing.expectEqualStrings("Async function not found", msg),
        else => return error.TestUnexpectedResult,
    }
}
