//! Tests for BridgeServer, manifest filtering, callback slots, and built-in
//! `fs_*` permission rules.

const std = @import("std");
const message = @import("../../src-zig/protocol/message.zig");
const builtin_fs_mod = @import("../../src-zig/files/builtin_fs.zig");
const host_api = @import("../../src-zig/bridge/host_api.zig");
const manifest_mod = @import("../../src-zig/bridge/manifest.zig");
const caller = @import("../../src-zig/bridge/caller.zig");
const BridgeServer = @import("../../src-zig/bridge/bridge.zig").BridgeServer;
const FileGrants = @import("../../src-zig/files/grants.zig").FileGrants;
const PermissionsConfig = @import("../../src-zig/config.zig").PermissionsConfig;

test "bridge: manifest filtering based on permissions" {
    const alloc = std.testing.allocator;
    const allowed = [_][]const u8{"allowed_fn"};
    const perms = PermissionsConfig{
        .functions = &allowed,
        .strictOrigin = true,
    };

    var bridge = try BridgeServer.init(alloc, std.testing.io, &.{}, perms);
    defer bridge.deinit();

    try std.testing.expect(bridge.permissions.isFunctionAllowed("allowed_fn"));
    try std.testing.expect(!bridge.permissions.isFunctionAllowed("blocked_fn"));

    const manifest_json = try manifest_mod.build(bridge, 1);
    defer alloc.free(manifest_json);
    try std.testing.expect(manifest_json.len > 0);
}

test "bridge: the manifest says whether the library listens, and install requests reach the app" {
    const alloc = std.testing.allocator;
    const br = try BridgeServer.init(alloc, std.testing.io, &.{}, null);
    defer br.deinit();

    const silent = try manifest_mod.build(br, 1);
    defer alloc.free(silent);
    try std.testing.expect(std.mem.indexOf(u8, silent, "\"listens\":false") != null);

    var installs: usize = 0;
    br.setInstallHandler(&installs, struct {
        fn run(ctx: *anyopaque) void {
            @as(*usize, @ptrCast(@alignCast(ctx))).* += 1;
        }
    }.run);
    br.handleJson(1, "{\"id\":2,\"method\":\"aerogel.install\",\"params\":{}}");
    try std.testing.expectEqual(1, installs);
    try std.testing.expectEqualStrings("{\"id\":2,\"result\":null}", br.outbox.frames.items[0].data);
}

test "bridge: host_api ctx isolates messages across multiple bridges" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br_a = try BridgeServer.init(alloc, io, &.{}, null);
    defer br_a.deinit();
    const br_b = try BridgeServer.init(alloc, io, &.{}, null);
    defer br_b.deinit();

    var ctx_a: host_api.HostCtx = .{ .bridge = br_a, .lib_idx = 0 };
    var ctx_b: host_api.HostCtx = .{ .bridge = br_b, .lib_idx = 0 };
    host_api.sendMessageCb(&ctx_a, "topic_a", "hello_a", 7);
    host_api.sendMessageCb(&ctx_b, "topic_b", "hello_b", 7);

    for ([_]*BridgeServer{ br_a, br_b }, [_][]const u8{ "\x07\x00topic_ahello_a", "\x07\x00topic_bhello_b" }) |br, expected| {
        const frames = br.outbox.frames.items;
        try std.testing.expectEqual(1, frames.len);
        try std.testing.expectEqual(.binary, frames[0].kind);
        try std.testing.expectEqualStrings(expected, frames[0].data[8..]);
    }
}

test "bridge: built-in fs functions need an attached capability and an explicit permission" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const files = try FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]builtin_fs_mod.Root{.{ .path = "." }};
    const b = (try builtin_fs_mod.BuiltinFs.init(alloc, root, .{ .roots = &roots }, files, null)).?;
    // Owned by the test: the bridge only borrows it.
    defer b.deinit();

    // Permissions that allow everything else (`functions` null) do not imply fs_*.
    var bridge = try BridgeServer.init(alloc, io, &.{}, .{});
    defer bridge.deinit();
    try bridge.attachBuiltinFs(b);
    try std.testing.expect(!bridge.functionAllowed("fs_open"));

    const only_stat = [_][]const u8{"fs_stat"};
    bridge.permissions.functions = &only_stat;
    try std.testing.expect(bridge.functionAllowed("fs_stat"));
    try std.testing.expect(!bridge.functionAllowed("fs_open"));
    try std.testing.expect(!bridge.functionAllowed("fs_save_as"));

    const wildcard = [_][]const u8{"*"};
    bridge.permissions.functions = &wildcard;
    try std.testing.expect(bridge.functionAllowed("fs_save_as"));

    // The manifest lists exactly the permitted built-ins, with ids after natives.
    bridge.permissions.functions = &only_stat;
    const list = try caller.listFunctions(alloc, bridge.natives, bridge.builtin);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, builtin_fs_mod.function_names.len), list.len);
    try std.testing.expectEqualStrings("fs_roots", list[0].name);
    const manifest = try manifest_mod.build(bridge, 1);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_stat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_open\"") == null);
}

test "popout messages are scoped to the opted-in host and cannot override its target" {
    const DesktopWindow = @import("../../src-zig/desktop.zig");
    const alloc = std.testing.allocator;
    const br = try BridgeServer.init(alloc, std.testing.io, &.{}, null);
    defer br.deinit();
    const window: DesktopWindow = .{
        .arena = alloc,
        .path = "/bar",
        .rule = .{ .widget = .{ .width = 300, .height = 42, .popouts = true } },
    };
    for ([_][]const u8{
        \\{"id":10,"method":"aerogel.popout","params":{"height":42,"keyboard":0}}
        ,
        \\{"id":10,"method":"aerogel.popout","params":{"height":200,"keyboard":1,"window":"another"}}
        ,
        \\{"id":10,"method":"aerogel.popout","params":{"height":10,"keyboard":0}}
        ,
        \\not json
    }, [_][]const u8{ "PopoutsDisabled", "UnknownField", "InvalidHeight", "SyntaxError" }, 0..) |request, expected, i| {
        if (i == 1) br.popout_window = &window;
        br.handleJson(1, request);
        const reply = try std.json.parseFromSlice(message.Reply(message.Empty), alloc, br.outbox.frames.items[i].data, .{});
        defer reply.deinit();
        try std.testing.expectEqual(if (i < 3) @as(?u32, 10) else null, reply.value.id);
        try std.testing.expectEqualStrings(expected, reply.value.@"error".?.code);
    }
    const manifest = try manifest_mod.build(br, 1);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.find(u8, manifest, "\"popoutHeight\":42") != null);
}

test "bridge: only the right token gets the manifest, and JSON functions reply in order of their ids" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const files = try FileGrants.init(alloc, io);
    defer files.deinit();
    const fs = (try builtin_fs_mod.BuiltinFs.init(alloc, root, .{ .roots = &.{.{ .path = "." }} }, files, null)).?;
    defer fs.deinit();
    const br = try BridgeServer.init(alloc, io, &.{}, .{ .functions = &.{"*"} });
    defer br.deinit();
    try br.attachBuiltinFs(fs);

    for ([_][]const u8{ "", "short", "00000000000000000000000000000000" }) |token| {
        const hello = try message.request(alloc, 1, "aerogel.hello", .{ .token = token });
        defer alloc.free(hello);
        try std.testing.expectError(error.InvalidToken, br.greet(hello));
    }
    try std.testing.expectError(error.InvalidToken, br.greet(&br.secret));
    const hello = try message.request(alloc, 1, "aerogel.hello", .{ .token = @as([]const u8, &br.secret) });
    defer alloc.free(hello);
    const manifest = try br.greet(hello);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.startsWith(u8, manifest, "{\"id\":1,\"result\":{"));

    br.handleJson(1, "{\"id\":5,\"method\":\"fs_list\",\"params\":{\"path\":\"/nowhere\"}}");
    br.handleJson(1, "{\"id\":6,\"method\":\"fs_roots\",\"params\":{}}");
    br.executeNativeCall(br.queue.wait().?);
    br.executeNativeCall(br.queue.wait().?);
    const frames = br.outbox.frames.items;
    try std.testing.expect(std.mem.startsWith(u8, frames[0].data, "{\"id\":5,\"error\":{\"code\":"));
    try std.testing.expect(std.mem.startsWith(u8, frames[1].data, "{\"id\":6,\"result\":{\"roots\":["));
}
