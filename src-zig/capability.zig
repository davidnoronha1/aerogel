//! Native features a program compiles in and hands to `App.init`, which starts
//! them, connects them to the pages, and stops them.
//!
//! A capability is any type with `start(host) !void` and `stop() void`. With
//!
//!     pub const Command = union(enum) { volume: struct { percent: i32 }, scan };
//!     pub fn run(self: *Audio, command: Command) !void
//!
//! pages can `aerogel.call("audio.volume", { percent: 40 })`, and what it passes
//! to `host.publish("state", value)` arrives at `new aerogel.Channel("audio.state")`.

const std = @import("std");
const Tasks = @import("server/tasks.zig").Tasks;
const Channels = @import("bridge/channels.zig").Channels;
const Outbox = @import("bridge/outbox.zig").Outbox;
const log_mod = @import("util/log.zig");
const message = @import("protocol/message.zig");

/// What a capability gets to work with. Valid until its `stop` returns.
pub const Host = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    /// The app's loop; its `worker()` is for work that takes a while.
    loop: *Tasks,
    name: []const u8,
    channels: *Channels,

    /// Give the pages the latest value of a channel. From any thread; `value` is
    /// written as JSON before this returns.
    pub fn publish(self: Host, channel: []const u8, value: anytype) void {
        self.channels.publish(self.name, channel, value) catch |err| {
            log_mod.logger.err("[{s}] could not publish '{s}': {t}", .{ self.name, channel, err });
        };
    }
};

pub const Capability = struct {
    /// Before the dot in the names of its functions and channels.
    name: []const u8,
    ctx: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        commands: []const []const u8,
        start: *const fn (ctx: *anyopaque, host: Host) anyerror!void,
        stop: *const fn (ctx: *anyopaque) void,
        run: *const fn (ctx: *anyopaque, command: usize, arena: std.mem.Allocator, input: std.json.Value) anyerror![]const u8,
    };

    fn encodeResult(arena: std.mem.Allocator, result: anytype) ![]const u8 {
        const R = @TypeOf(result);
        if (R == void) return "null";
        if (R == message.Raw) return result.text;
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }

    /// `pointer` must outlive the app.
    ///
    /// `run` is called on the app's loop, so it must not wait for long. An error
    /// from it rejects the page's call. The command's memory is only valid
    /// during the call.
    pub fn init(name: []const u8, pointer: anytype) Capability {
        const T = @typeInfo(@TypeOf(pointer)).pointer.child;
        const Adapter = struct {
            const commands: []const []const u8 = if (@hasDecl(T, "Command")) std.meta.fieldNames(T.Command) else &.{};

            fn start(ctx: *anyopaque, host: Host) anyerror!void {
                const self: *T = @ptrCast(@alignCast(ctx));
                try self.start(host);
            }
            fn stop(ctx: *anyopaque) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.stop();
            }
            fn run(ctx: *anyopaque, command: usize, arena: std.mem.Allocator, input: std.json.Value) anyerror![]const u8 {
                const self: *T = @ptrCast(@alignCast(ctx));
                inline for (commands, 0..) |field, i| {
                    if (i == command) {
                        const Input = @FieldType(T.Command, field);
                        const value: Input = if (Input == void) {} else try std.json.parseFromValueLeaky(Input, arena, input, .{});
                        const cmd = @unionInit(T.Command, field, value);
                        const fn_info = @typeInfo(@TypeOf(T.run)).@"fn";
                        if (comptime fn_info.param_types.len == 3) {
                            const res = self.run(arena, cmd);
                            const out = if (comptime @typeInfo(@TypeOf(res)) == .error_union) try res else res;
                            return encodeResult(arena, out);
                        } else {
                            const res = self.run(cmd);
                            const out = if (comptime @typeInfo(@TypeOf(res)) == .error_union) try res else res;
                            return encodeResult(arena, out);
                        }
                    }
                }
                unreachable;
            }
            const vtable: VTable = .{ .commands = commands, .start = start, .stop = stop, .run = run };
        };
        return .{ .name = name, .ctx = pointer, .vtable = &Adapter.vtable };
    }
};

/// The running capabilities of one app.
pub const Capabilities = struct {
    allocator: std.mem.Allocator,
    running: std.ArrayList(Capability) = .empty,
    channels: Channels,

    pub const Options = struct {
        environ_map: *const std.process.Environ.Map,
        loop: *Tasks,
        outbox: *Outbox,
    };

    /// One that fails to start is logged and left out; the app runs without it.
    pub fn start(allocator: std.mem.Allocator, io: std.Io, list: []const Capability, options: Options) !*Capabilities {
        for (list, 0..) |a, i| {
            for (list[0..i]) |b| if (std.mem.eql(u8, a.name, b.name)) return error.DuplicateCapability;
        }
        const self = try allocator.create(Capabilities);
        self.* = .{
            .allocator = allocator,
            .channels = .{ .allocator = allocator, .io = io, .loop = options.loop, .outbox = options.outbox },
        };
        errdefer self.stop();
        try self.running.ensureTotalCapacity(allocator, list.len);
        for (list) |capability| {
            capability.vtable.start(capability.ctx, .{
                .allocator = allocator,
                .io = io,
                .environ_map = options.environ_map,
                .loop = options.loop,
                .name = capability.name,
                .channels = &self.channels,
            }) catch |err| {
                log_mod.logger.err("Capability '{s}' could not start: {t}", .{ capability.name, err });
                continue;
            };
            self.running.appendAssumeCapacity(capability);
        }
        return self;
    }

    /// Stop them, last one first, and free everything. Before the loop goes.
    pub fn stop(self: *Capabilities) void {
        while (self.running.pop()) |capability| capability.vtable.stop(capability.ctx);
        self.running.deinit(self.allocator);
        self.channels.deinit();
        self.allocator.destroy(self);
    }

    pub const Function = struct {
        capability: Capability,
        command: usize,

        pub fn name(self: Function, arena: std.mem.Allocator) ![]u8 {
            return std.mem.concat(arena, u8, &.{ self.capability.name, ".", self.capability.vtable.commands[self.command] });
        }

        pub fn call(self: Function, arena: std.mem.Allocator, input: std.json.Value) ![]const u8 {
            return self.capability.vtable.run(self.capability.ctx, self.command, arena, input);
        }
    };

    pub fn find(self: *const Capabilities, name: []const u8) ?Function {
        const prefix, const command = std.mem.cutScalar(u8, name, '.') orelse return null;
        for (self.running.items) |capability| {
            if (!std.mem.eql(u8, capability.name, prefix)) continue;
            for (capability.vtable.commands, 0..) |c, i| {
                if (std.mem.eql(u8, c, command)) return .{ .capability = capability, .command = i };
            }
        }
        return null;
    }

    /// The function at `index`, counting through every capability's commands.
    pub fn function(self: *const Capabilities, index: usize) ?Function {
        var left = index;
        for (self.running.items) |capability| {
            const count = capability.vtable.commands.len;
            if (left < count) return .{ .capability = capability, .command = left };
            left -= count;
        }
        return null;
    }
};
