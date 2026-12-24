//! Tests for BridgeServer, manifest filtering, callback slots, and built-in
//! `fs_*` permission rules.

const std = @import("std");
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

    var bridge = try BridgeServer.init(alloc, std.testing.io, null, perms);
    defer bridge.deinit();

    try std.testing.expect(bridge.permissions.isFunctionAllowed("allowed_fn"));
    try std.testing.expect(!bridge.permissions.isFunctionAllowed("blocked_fn"));

    const manifest_json = try manifest_mod.build(bridge);
    defer alloc.free(manifest_json);
    try std.testing.expect(manifest_json.len > 0);
}

test "bridge: the manifest says whether page messages have a listener" {
    const alloc = std.testing.allocator;
    const br = try BridgeServer.init(alloc, std.testing.io, null, null);
    defer br.deinit();

    const silent = try manifest_mod.build(br);
    defer alloc.free(silent);
    try std.testing.expect(std.mem.indexOf(u8, silent, "\"listens\":{\"native\":false,\"installer\":false}") != null);

    const Hook = struct {
        fn run(ctx: *anyopaque) void {
            _ = ctx;
        }
    };
    br.setInstallHandler(br, Hook.run);
    const hooked = try manifest_mod.build(br);
    defer alloc.free(hooked);
    try std.testing.expect(std.mem.indexOf(u8, hooked, "\"native\":false,\"installer\":true") != null);
}

test "bridge: host_api ctx isolates messages across multiple bridges" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br_a = try BridgeServer.init(alloc, io, null, null);
    defer br_a.deinit();
    const br_b = try BridgeServer.init(alloc, io, null, null);
    defer br_b.deinit();

    host_api.sendMessageCb(br_a, "topic_a", "hello_a", 7);
    host_api.sendMessageCb(br_b, "topic_b", "hello_b", 7);

    br_a.outbox.messages_lock.lockUncancelable(br_a.io);
    const a_len = br_a.outbox.messages.items.len;
    const a_topic = if (a_len > 0) br_a.outbox.messages.items[0].topic else "";
    br_a.outbox.messages_lock.unlock(br_a.io);

    br_b.outbox.messages_lock.lockUncancelable(br_b.io);
    const b_len = br_b.outbox.messages.items.len;
    const b_topic = if (b_len > 0) br_b.outbox.messages.items[0].topic else "";
    br_b.outbox.messages_lock.unlock(br_b.io);

    try std.testing.expectEqual(@as(usize, 1), a_len);
    try std.testing.expectEqualStrings("topic_a", a_topic);
    try std.testing.expectEqual(@as(usize, 1), b_len);
    try std.testing.expectEqualStrings("topic_b", b_topic);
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
    var bridge = try BridgeServer.init(alloc, io, null, .{});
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
    const list = try caller.listFunctions(alloc, bridge.native, bridge.builtin);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, builtin_fs_mod.function_names.len), list.len);
    try std.testing.expectEqualStrings("fs_roots", list[0].name);
    const manifest = try manifest_mod.build(bridge);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_stat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_open\"") == null);
}

test "popout messages are scoped to the opted-in host and cannot override its target" {
    const DesktopWindow = @import("../../src-zig/desktop.zig");
    const wire = @import("../../src-zig/bridge/wire.zig");
    const alloc = std.testing.allocator;
    const br = try BridgeServer.init(alloc, std.testing.io, null, null);
    defer br.deinit();
    const topic = "_aerogel/popout";
    const window: DesktopWindow = .{
        .arena = alloc,
        .path = "/bar",
        .rule = .{ .widget = .{ .width = 300, .height = 42, .popouts = true } },
    };
    for ([_][]const u8{
        \\{"height":42,"keyboard":0}
        ,
        \\{"height":200,"keyboard":1,"id":"another"}
        ,
        \\{"height":10,"keyboard":0}
    }, [_][]const u8{ "PopoutsDisabled", "UnknownField", "InvalidHeight" }, 0..) |body, expected, i| {
        if (i == 1) br.popout_window = &window;
        const frame = try alloc.alloc(u8, 10 + topic.len + body.len);
        const header = wire.BridgeFrameHeader{ .token = 10, .status_or_id = 0, .flags = wire.FlagMessage };
        @memcpy(frame[0..8], std.mem.asBytes(&header));
        std.mem.writeInt(u16, frame[8..10], topic.len, .little);
        @memcpy(frame[10..][0..topic.len], topic);
        @memcpy(frame[10 + topic.len ..], body);
        br.handleFrame(1, frame);
        const reply = br.outbox.frames.items[i].data;
        try std.testing.expectEqual(wire.StatusError, std.mem.readInt(u16, reply[4..6], .little));
        try std.testing.expectEqualStrings(expected, reply[8..]);
    }
    const manifest = try manifest_mod.build(br);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.find(u8, manifest, "\"popoutHeight\":42") != null);
}
