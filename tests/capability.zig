//! Compiled-in capabilities: calls from pages, and the channels pages follow.

const std = @import("std");
const capability = @import("../src-zig/capability.zig");
const manifest_mod = @import("../src-zig/bridge/manifest.zig");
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

const ok = "{\"id\":7,\"result\":null}";

/// A bridge and a loop without an app around them.
const Fixture = struct {
    loop: Tasks,
    bridge: *BridgeServer,
    env: std.process.Environ.Map,

    fn init(self: *Fixture, list: []const Capability) !void {
        self.loop = try .init(alloc, io);
        self.env = .init(alloc);
        self.bridge = try .init(alloc, io, &.{}, null);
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

    /// The reply to a page's call.
    fn call(self: *Fixture, name: []const u8, params: []const u8, expected: []const u8) !void {
        const json = try std.fmt.allocPrint(alloc, "{{\"id\":7,\"method\":\"{s}\",\"params\":{s}}}", .{ name, params });
        defer alloc.free(json);
        self.bridge.handleJson(1, json);
        const frame = self.bridge.outbox.frames.pop().?;
        defer alloc.free(frame.data);
        try std.testing.expectEqual(1, frame.conn_id);
        try std.testing.expectEqual(.json, frame.kind);
        try std.testing.expectEqualStrings(expected, frame.data);
    }

    fn fails(self: *Fixture, name: []const u8, params: []const u8, comptime code: []const u8) !void {
        try self.call(name, params, "{\"id\":7,\"error\":{\"code\":\"" ++ code ++ "\",\"message\":\"" ++ code ++ "\"}}");
    }

    fn expectChanges(self: *Fixture, expected: ?[]const u8) !void {
        const changes = try self.bridge.capabilities.?.channels.takeChanges();
        defer if (changes) |c| alloc.free(c);
        if (expected) |e| try std.testing.expectEqualStrings(e, changes.?) else try std.testing.expect(changes == null);
    }

    fn expectInManifest(self: *Fixture, text: []const u8, there: bool) !void {
        const manifest = try manifest_mod.build(self.bridge, 1);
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

    try f.expectInManifest("{\"name\":\"other.level\",\"inputType\":\"json\"", true);
    try f.call("other.level", "{\"percent\":40}", ok);
    try f.expectChanges("{\"other.level\":40}");
    try f.call("other.level", "{\"percent\":40}", ok);
    try f.expectChanges(null);
    try f.call("lamp.off", "{}", ok);
    try f.expectChanges("{\"lamp.level\":0}");

    try f.fails("lamp.level", "{\"percent\":101}", "TooBright");
    try f.fails("lamp.level", "{\"percent\":\"x\"}", "InvalidCharacter");
    try f.fails("lamp.level", "{}", "MissingField");
    try f.fails("lamp.nothing", "{}", "UnknownFunction");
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
        messages.lock.lockUncancelable(io);
        defer messages.lock.unlock(io);
        if (messages.frames.items.len > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    f.loop.stop();
    try std.testing.expectEqual(1, messages.frames.items.len);
    try std.testing.expectEqualStrings(
        "{\"method\":\"aerogel.channels\",\"params\":{\"lamp.level\":10,\"lamp.on\":true}}",
        messages.frames.items[0].data,
    );
}

test "capability: permissions apply to its functions" {
    var lamp: Lamp = .{};
    var f: Fixture = undefined;
    try f.init(&.{.init("lamp", &lamp)});
    defer f.deinit();
    f.bridge.permissions.functions = &.{"lamp.off"};
    try f.expectInManifest("\"lamp.off\"", true);
    try f.expectInManifest("\"name\":\"lamp.level\"", false);
    try f.fails("lamp.level", "{\"percent\":40}", "PermissionDenied");
    try f.call("lamp.off", "{}", ok);
}

test "capability: one that can't start is left out, and names are unique" {
    var broken: Lamp = .{ .fails = true };
    var lamp: Lamp = .{};
    {
        var f: Fixture = undefined;
        try f.init(&.{ .init("broken", &broken), .init("lamp", &lamp) });
        defer f.deinit();
        try f.expectInManifest("broken", false);
        try f.expectInManifest("\"name\":\"lamp.level\"", true);
    }
    try std.testing.expect(lamp.stopped and !broken.stopped);

    var loop: Tasks = try .init(alloc, io);
    defer loop.deinit();
    const br: *BridgeServer = try .init(alloc, io, &.{}, null);
    defer br.deinit();
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try std.testing.expectError(error.DuplicateCapability, Capabilities.start(alloc, io, &.{ .init("lamp", &lamp), .init("lamp", &broken) }, .{
        .environ_map = &env,
        .loop = &loop,
        .outbox = &br.outbox,
    }));
}

test "capability: commands can return JSON values" {
    const message = @import("../src-zig/protocol/message.zig");

    const Math = struct {
        pub const Command = union(enum) { add: struct { a: i32, b: i32 } };
        pub fn start(_: *@This(), _: capability.Host) !void {}
        pub fn stop(_: *@This()) void {}
        pub fn run(_: *@This(), cmd: Command) !struct { sum: i32 } {
            return switch (cmd) {
                .add => |x| .{ .sum = x.a + x.b },
            };
        }
    };

    const RawCap = struct {
        pub const Command = union(enum) { echo: struct { items: []const []const u8 }, empty };
        pub fn start(_: *@This(), _: capability.Host) !void {}
        pub fn stop(_: *@This()) void {}
        pub fn run(_: *@This(), arena: std.mem.Allocator, cmd: Command) !message.Raw {
            return switch (cmd) {
                .echo => |x| .{ .text = try std.json.Stringify.valueAlloc(arena, x.items, .{}) },
                .empty => .{ .text = "null" },
            };
        }
    };

    var math: Math = .{};
    var raw: RawCap = .{};
    var f: Fixture = undefined;
    try f.init(&.{ .init("math", &math), .init("raw", &raw) });
    defer f.deinit();

    try f.call("math.add", "{\"a\":2,\"b\":5}", "{\"id\":7,\"result\":{\"sum\":7}}");
    try f.call("raw.echo", "{\"items\":[\"a\",\"b\"]}", "{\"id\":7,\"result\":[\"a\",\"b\"]}");
    try f.call("raw.empty", "{}", ok);
}
