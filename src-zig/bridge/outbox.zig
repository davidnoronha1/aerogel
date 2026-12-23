//! What waits to be written to pages. Any thread may add; the transport drains.

const std = @import("std");
const wire = @import("wire.zig");

/// An encoded reply for one event-loop connection.
pub const OutboundFrame = struct {
    conn_id: u64,
    data: []u8,
};

/// A message for every page of the app.
pub const QueuedMessage = struct {
    topic: []u8,
    data: []u8,
};

pub const Outbox = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    frames_lock: std.Io.Mutex = .init,
    frames: std.ArrayList(OutboundFrame) = .empty,
    messages_lock: std.Io.Mutex = .init,
    messages: std.ArrayList(QueuedMessage) = .empty,
    /// Set by an event-loop transport, to be woken when something is added.
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn deinit(self: *Outbox) void {
        self.frames_lock.lockUncancelable(self.io);
        for (self.frames.items) |f| self.allocator.free(f.data);
        self.frames.deinit(self.allocator);
        self.frames_lock.unlock(self.io);

        self.messages_lock.lockUncancelable(self.io);
        for (self.messages.items) |m| self.freeMessage(m);
        self.messages.deinit(self.allocator);
        self.messages_lock.unlock(self.io);
    }

    pub fn freeMessage(self: *Outbox, m: QueuedMessage) void {
        self.allocator.free(m.topic);
        self.allocator.free(m.data);
    }

    fn notify(self: *Outbox) void {
        if (self.notify_fn) |f| f(self.notify_ctx);
    }

    /// Takes ownership of `frame`.
    pub fn addFrame(self: *Outbox, conn_id: u64, frame: []u8) void {
        self.frames_lock.lockUncancelable(self.io);
        self.frames.append(self.allocator, .{ .conn_id = conn_id, .data = frame }) catch {
            self.frames_lock.unlock(self.io);
            self.allocator.free(frame);
            return;
        };
        self.frames_lock.unlock(self.io);
        self.notify();
    }

    pub fn addMessage(self: *Outbox, topic: []const u8, data: []const u8) void {
        const t = self.allocator.dupe(u8, topic) catch return;
        const d = self.allocator.dupe(u8, data) catch {
            self.allocator.free(t);
            return;
        };
        self.messages_lock.lockUncancelable(self.io);
        self.messages.append(self.allocator, .{ .topic = t, .data = d }) catch {
            self.messages_lock.unlock(self.io);
            self.freeMessage(.{ .topic = t, .data = d });
            return;
        };
        self.messages_lock.unlock(self.io);
        self.notify();
    }

    /// Move every waiting frame into `out`; the caller frees each `data`.
    pub fn drainFrames(self: *Outbox, out: *std.ArrayList(OutboundFrame)) void {
        self.frames_lock.lockUncancelable(self.io);
        defer self.frames_lock.unlock(self.io);
        out.appendSlice(self.allocator, self.frames.items) catch return;
        self.frames.clearRetainingCapacity();
    }

    /// Move every waiting message into `out`; the caller calls `freeMessage`.
    pub fn drainMessages(self: *Outbox, out: *std.ArrayList(QueuedMessage)) void {
        self.messages_lock.lockUncancelable(self.io);
        defer self.messages_lock.unlock(self.io);
        out.appendSlice(self.allocator, self.messages.items) catch return;
        self.messages.clearRetainingCapacity();
    }

    /// Drain every waiting message, encode each once as a wire frame, and pass
    /// it to `deliver(ctx, frame)`.
    pub fn flushMessages(
        self: *Outbox,
        messages: *std.ArrayList(QueuedMessage),
        ctx: anytype,
        comptime deliver: fn (@TypeOf(ctx), []const u8) void,
    ) void {
        messages.clearRetainingCapacity();
        self.drainMessages(messages);
        for (messages.items) |m| {
            defer self.freeMessage(m);
            const frame = wire.encodeMessage(self.allocator, m.topic, m.data) catch continue;
            defer self.allocator.free(frame);
            deliver(ctx, frame);
        }
    }
};
