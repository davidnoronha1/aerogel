//! Compiled-in capabilities: calls from pages, and the channels pages follow.

const std = @import("std");
const capability = @import("../src-zig/capability.zig");
const manifest_mod = @import("../src-zig/bridge/manifest.zig");
const channels_mod = @import("../src-zig/bridge/channels.zig");
const wire = @import("../src-zig/bridge/wire.zig");
const BridgeServer = @import("../src-zig/bridge/bridge.zig").BridgeServer;
const Tasks = @import("../src-zig/server/tasks.zig").Tasks;
const Capability = capability.Capability;
const Capabilities = capability.Capabilities;

const alloc = std.testing.allocator;
const io = std.testing.io;

const Lamp = struct {
    host: capability.Host = undefined,
    fails: bool = false,
    stopped: bool = false,

    pub const Command = union(enum) { level: struct { percent: i32 }, off };

    pub fn start(self: *Lamp, host: capability.Host) !void {
        if (self.fails) return error.NoLamp;
        self.host = host;
        host.publish("level", 10);
    }

    pub fn stop(self: *Lamp) void {
        self.stopped = true;
    }

    pub fn run(self: *Lamp, command: Command) !void {
        switch (command) {
            .level => |l| if (l.percent > 100) return error.TooBright else self.host.publish("level", l.percent),
            .off => self.host.publish("level", 0),
        }
    }
};

/// A bridge and a loop without an app around them.
const Fixture = struct {
    loop: Tasks,
    bridge: *BridgeServer,
    env: std.process.Environ.Map,

    fn init(self: *Fixture, list: []const Capability) !void {
        self.loop = try .init(alloc, io);
        self.env = .init(alloc);
        self.bridge = try .init(alloc, io, null, null);
        self.bridge.capabilities = try .start(alloc, io, list, .{
            .environ_map = &self.env,
            .loop = &self.loop,
            .outbox = &self.bridge.outbox,
        });
    }

    fn deinit(self: *Fixture) void {
        self.bridge.capabilities.?.stop();
        self.bridge.deinit();
        self.env.deinit();
        self.loop.deinit();
    }

    /// The status and text of the reply to a page's call.
    fn call(self: *Fixture, fn_id: u16, json: []const u8, expected_status: u16, expected: []const u8) !void {
        self.bridge.handleFrame(1, try wire.encodeReply(alloc, 7, fn_id, json, false));
        const frame = self.bridge.outbox.frames.pop().?;
        defer alloc.free(frame.data);
        try std.testing.expectEqual(expected_status, std.mem.readInt(u16, frame.data[4..6], .little));
        try std.testing.expectEqualStrings(expected, frame.data[8..]);
    }

    fn expectChanges(self: *Fixture, expected: ?[]const u8) !void {
        const changes = try self.bridge.capabilities.?.channels.takeChanges();
        defer if (changes) |c| alloc.free(c);
        if (expected) |e| try std.testing.expectEqualStrings(e, changes.?) else try std.testing.expect(changes == null);
    }

    fn expectInManifest(self: *Fixture, text: []const u8, there: bool) !void {
        const manifest = try manifest_mod.build(self.bridge);
        defer alloc.free(manifest);
        try std.testing.expectEqual(there, std.mem.indexOf(u8, manifest, text) != null);
    }
};

test "capability: pages call commands and get changed channels" {
    var lamp: Lamp = .{};
    var other: Lamp = .{};
    var f: Fixture = undefined;
    try f.init(&.{ .init("lamp", &lamp), .init("other", &other) });
    defer f.deinit();

    // A new page gets every value, whether or not it was sent before.
    try f.expectInManifest("\"channels\":{\"lamp.level\":10,\"other.level\":10}", true);
    try f.expectChanges("{\"lamp.level\":10,\"other.level\":10}");
    try f.expectChanges(null);
    try f.expectInManifest("\"channels\":{\"lamp.level\":10,\"other.level\":10}", true);

    try f.expectInManifest("{\"id\":2,\"name\":\"other.level\",\"inputType\":\"json\"", true);
    try f.call(2, "{\"percent\":40}", wire.StatusOk, "");
    try f.expectChanges("{\"other.level\":40}");
    try f.call(2, "{\"percent\":40}", wire.StatusOk, "");
    try f.expectChanges(null);
    try f.call(1, "{}", wire.StatusOk, "");
    try f.expectChanges("{\"lamp.level\":0}");

    try f.call(0, "{\"percent\":101}", wire.StatusError, "TooBright");
    try f.call(0, "{\"percent\":\"x\"}", wire.StatusError, "InvalidCharacter");
    try f.call(0, "", wire.StatusError, "UnexpectedEndOfInput");
    try f.call(4, "{}", wire.StatusError, "UnknownFunction");
    try f.expectChanges(null);
}

test "capability: the loop sends changes made close together as one message" {
    var lamp: Lamp = .{};
    var f: Fixture = undefined;
    try f.init(&.{.init("lamp", &lamp)});
    defer f.deinit();
    lamp.host.publish("on", true);

    try f.loop.start();
    const messages = &f.bridge.outbox;
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        messages.messages_lock.lockUncancelable(io);
        defer messages.messages_lock.unlock(io);
        if (messages.messages.items.len > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    f.loop.stop();
    try std.testing.expectEqual(1, messages.messages.items.len);
    try std.testing.expectEqualStrings(channels_mod.message, messages.messages.items[0].topic);
    try std.testing.expectEqualStrings("{\"lamp.level\":10,\"lamp.on\":true}", messages.messages.items[0].data);
}

test "capability: permissions apply to its functions" {
    var lamp: Lamp = .{};
    var f: Fixture = undefined;
    try f.init(&.{.init("lamp", &lamp)});
    defer f.deinit();
    f.bridge.permissions.functions = &.{"lamp.off"};
    try f.expectInManifest("\"lamp.off\"", true);
    try f.expectInManifest("\"name\":\"lamp.level\"", false);
    try f.call(0, "{\"percent\":40}", wire.StatusError, "PermissionDenied");
    try f.call(1, "{}", wire.StatusOk, "");
}

test "capability: one that can't start is left out, and names are unique" {
    var broken: Lamp = .{ .fails = true };
    var lamp: Lamp = .{};
    {
        var f: Fixture = undefined;
        try f.init(&.{ .init("broken", &broken), .init("lamp", &lamp) });
        defer f.deinit();
        try f.expectInManifest("broken", false);
        try f.expectInManifest("\"id\":0,\"name\":\"lamp.level\"", true);
    }
    try std.testing.expect(lamp.stopped and !broken.stopped);

    var loop: Tasks = try .init(alloc, io);
    defer loop.deinit();
    const br: *BridgeServer = try .init(alloc, io, null, null);
    defer br.deinit();
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try std.testing.expectError(error.DuplicateCapability, Capabilities.start(alloc, io, &.{ .init("lamp", &lamp), .init("lamp", &broken) }, .{
        .environ_map = &env,
        .loop = &loop,
        .outbox = &br.outbox,
    }));
}
