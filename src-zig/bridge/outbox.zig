//! What waits to be written to pages. Any thread may add; the transport drains.

const std = @import("std");
const wire = @import("wire.zig");
const message = @import("../protocol/message.zig");

/// Receives a frame in place of one page.
pub const every_page: u64 = 0;

pub const OutboundFrame = struct {
    /// The event-loop connection it is for, or `every_page`.
    conn_id: u64,
    kind: enum { json, binary },
    data: []u8,
};

pub const Outbox = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    frames: std.ArrayList(OutboundFrame) = .empty,
    /// Set by an event-loop transport, to be woken when something is added.
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn deinit(self: *Outbox) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.frames.items) |f| self.allocator.free(f.data);
        self.frames.deinit(self.allocator);
    }

    /// Takes ownership of `frame.data`.
    pub fn add(self: *Outbox, frame: OutboundFrame) void {
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            self.frames.append(self.allocator, frame) catch return self.allocator.free(frame.data);
        }
        if (self.notify_fn) |f| f(self.notify_ctx);
    }

    /// Bytes for every page's `onMessage(topic)`.
    pub fn sendBytes(self: *Outbox, topic: []const u8, bytes: []const u8) void {
        const data = wire.encodeMessage(self.allocator, topic, bytes) catch return;
        self.add(.{ .conn_id = every_page, .kind = .binary, .data = data });
    }

    /// An event for every page. `params` is any value, written as JSON.
    pub fn sendEvent(self: *Outbox, method: []const u8, params: anytype) void {
        const data = message.request(self.allocator, null, method, params) catch return;
        self.add(.{ .conn_id = every_page, .kind = .json, .data = data });
    }

    /// Move every waiting frame into `out`; the caller frees each `data`.
    pub fn drain(self: *Outbox, out: *std.ArrayList(OutboundFrame)) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        out.appendSlice(self.allocator, self.frames.items) catch return;
        self.frames.clearRetainingCapacity();
    }
};
