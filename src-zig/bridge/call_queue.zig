//! Calls waiting for the worker thread that runs them.

const std = @import("std");

/// Identifies a connected bridge WebSocket peer on the event loop.
pub const Peer = u64;

pub const NativeCallRequest = struct {
    token: u32,
    fn_id: u16,
    is_async: bool,
    /// The call came as JSON, and so does its reply.
    json: bool = false,
    payload: []const u8,
    /// Owns `payload`.
    msg_data: []u8,
    peer: Peer,
};

pub const CallQueue = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: std.Io.Mutex = std.Io.Mutex.init,
    cond: std.Io.Condition = std.Io.Condition.init,
    items: std.ArrayList(NativeCallRequest) = .empty,
    /// Set by `stop()` to end `wait()`.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Free the queued calls. Nothing may `push` any more.
    pub fn deinit(self: *CallQueue) void {
        self.lock.lock(self.io) catch {};
        for (self.items.items) |req| self.allocator.free(req.msg_data);
        self.items.deinit(self.allocator);
        self.lock.unlock(self.io);
    }

    pub fn push(self: *CallQueue, req: NativeCallRequest) !void {
        try self.lock.lock(self.io);
        self.items.append(self.allocator, req) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.lock.unlock(self.io);
        self.cond.signal(self.io);
    }

    pub fn stop(self: *CallQueue) void {
        self.stopping.store(true, .release);
        self.wake();
    }

    /// Wake `wait` so it re-checks its state. Takes the queue lock, so a waiter
    /// between its check and its wait cannot miss the signal.
    pub fn wake(self: *CallQueue) void {
        self.lock.lock(self.io) catch {
            self.cond.broadcast(self.io);
            return;
        };
        self.cond.broadcast(self.io);
        self.lock.unlock(self.io);
    }

    /// Blocks until a call is queued (returns it) or `stop()` is called (returns null).
    pub fn wait(self: *CallQueue) ?NativeCallRequest {
        self.lock.lock(self.io) catch return null;
        defer self.lock.unlock(self.io);
        while (self.items.items.len == 0) {
            if (self.stopping.load(.acquire)) return null;
            self.cond.waitUncancelable(self.io, &self.lock);
        }
        return self.items.orderedRemove(0);
    }
};
