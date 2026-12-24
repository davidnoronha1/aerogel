//! Named values that pages follow. The latest of each is kept: a page gets them
//! all in the manifest when it connects, and after that the ones that changed.

const std = @import("std");
const Tasks = @import("../server/tasks.zig").Tasks;
const Outbox = @import("outbox.zig").Outbox;
const message = @import("../protocol/message.zig");
const log_mod = @import("../util/log.zig");

/// The event whose params are the channels that changed, by name.
pub const event = "aerogel.channels";

/// Changes close together are sent as one (one frame).
const send_delay_ms = 16;

const Value = struct {
    json: []u8,
    /// Changed since it was last sent.
    changed: bool = true,
};

/// May be used from any thread.
pub const Channels = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *Tasks,
    outbox: *Outbox,
    mutex: std.Io.Mutex = .init,
    values: std.StringArrayHashMapUnmanaged(Value) = .empty,

    /// Before `loop` and `outbox` go.
    pub fn deinit(self: *Channels) void {
        self.loop.remove(self);
        for (self.values.keys(), self.values.values()) |name, value| {
            self.allocator.free(name);
            self.allocator.free(value.json);
        }
        self.values.deinit(self.allocator);
    }

    /// Set the channel `<prefix>.<name>` to `value`, as JSON. Setting it to what it
    /// already is sends nothing.
    pub fn publish(self: *Channels, prefix: []const u8, name: []const u8, value: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        {
            errdefer self.allocator.free(json);
            const full_name = try std.mem.concat(self.allocator, u8, &.{ prefix, ".", name });
            errdefer self.allocator.free(full_name);

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const entry = try self.values.getOrPut(self.allocator, full_name);
            if (entry.found_existing) {
                self.allocator.free(full_name);
                if (std.mem.eql(u8, entry.value_ptr.json, json)) return self.allocator.free(json);
                self.allocator.free(entry.value_ptr.json);
            }
            entry.value_ptr.* = .{ .json = json };
        }
        try self.loop.postOnce(self, sendChanges, send_delay_ms);
    }

    fn sendChanges(self: *Channels) void {
        const patch = (self.takeChanges() catch |err| {
            log_mod.logger.err("Could not send changed channels: {t}", .{err});
            return;
        }) orelse return;
        defer self.allocator.free(patch);
        self.outbox.sendEvent(event, message.Raw{ .text = patch });
    }

    /// The channels that changed since the last call. Caller frees.
    pub fn takeChanges(self: *Channels) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.values.values()) |value| {
            if (value.changed) break;
        } else return null;
        const json = try self.write(self.allocator, .changed);
        for (self.values.values()) |*value| value.changed = false;
        return json;
    }

    /// Every channel. Caller frees.
    pub fn all(self: *Channels, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.write(allocator, .all);
    }

    fn write(self: *Channels, allocator: std.mem.Allocator, which: enum { all, changed }) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        for (self.values.keys(), self.values.values()) |name, value| {
            if (which == .changed and !value.changed) continue;
            try json.objectField(name);
            try json.print("{s}", .{value.json});
        }
        try json.endObject();
        return out.toOwnedSlice();
    }
};
