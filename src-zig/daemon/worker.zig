//! The daemon's single on-demand worker: runs what would block the event loop:
//! upload chunk writes, the slow tail of a file save (fsync, atomic replace,
//! append copy and verification) and first-time gzip of static files.
//!
//! - At most one thread, with an explicit small stack (`stack_size`).
//! - Started by the first `submit`, exits after `idle_exit_ms` with no work,
//!   restarted by the next `submit`. An idle daemon has no save thread.
//! - Short jobs (`urgent`) run before queued long ones, otherwise in submission
//!   order. A long job that has already started is not preempted. Finished jobs go on a done list and
//!   `notify_fn` is called (the daemon signals its wake handle); the loop
//!   collects them with `takeDone` and sends the responses.
//! - Uses only `std.Thread` and `std.Io` synchronisation, so it is portable.

const std = @import("std");

/// Only touched pages cost memory. Deflate needs more than a few dozen KiB in
/// unoptimised builds.
pub const default_stack_size: usize = 512 * 1024;
pub const default_idle_exit_ms: u64 = 5 * 1000;
/// Scratch buffer handed to jobs (heap, so the small stack stays small).
pub const scratch_len: usize = 256 * 1024;

/// Intrusive job. Embed it and recover the parent with `@fieldParentPtr`.
pub const Job = struct {
    run: *const fn (job: *Job, scratch: []u8) void,
    next: ?*Job = null,
    /// Short work, queued ahead of the long jobs.
    urgent: bool = false,
};

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stack_size: usize = default_stack_size,
    idle_exit_ms: u64 = default_idle_exit_ms,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    lock: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue_head: ?*Job = null,
    queue_tail: ?*Job = null,
    done_head: ?*Job = null,
    done_tail: ?*Job = null,
    thread: ?std.Thread = null,
    /// True from spawn until the thread has decided to exit (under `lock`).
    running: bool = false,
    stopping: bool = false,
    /// Number of times a thread was started (for tests and diagnostics).
    starts: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Worker {
        return .{ .allocator = allocator, .io = io };
    }

    /// Queue `job`; starts the worker thread if it is not running.
    pub fn submit(self: *Worker, job: *Job) !void {
        job.next = null;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (!self.running) {
            // A previous thread has finished its loop (running == false);
            // joining it here is immediate.
            if (self.thread) |t| {
                t.join();
                self.thread = null;
            }
            self.thread = try std.Thread.spawn(.{ .stack_size = self.stack_size }, workerMain, .{self});
            self.running = true;
            self.starts += 1;
        }
        self.enqueue(job);
        self.cond.signal(self.io);
    }

    pub fn enqueue(self: *Worker, job: *Job) void {
        var prev: ?*Job = null;
        var at = self.queue_head;
        while (at) |j| : (at = j.next) {
            if (job.urgent and !j.urgent) break;
            prev = j;
        }
        job.next = at;
        if (prev) |p| p.next = job else self.queue_head = job;
        if (at == null) self.queue_tail = job;
    }

    /// Take every finished job, oldest first, as a linked list via `next`.
    pub fn takeDone(self: *Worker) ?*Job {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const head = self.done_head;
        self.done_head = null;
        self.done_tail = null;
        return head;
    }

    pub fn isRunning(self: *Worker) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.running;
    }

    /// Finish queued jobs, stop the thread and wait for it. Finished jobs stay
    /// on the done list for the caller to collect.
    pub fn deinit(self: *Worker) void {
        self.lock.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.signal(self.io);
        const t = self.thread;
        self.thread = null;
        self.lock.unlock(self.io);
        if (t) |th| th.join();
    }

    fn workerMain(self: *Worker) void {
        const scratch: []u8 = self.allocator.alloc(u8, scratch_len) catch &.{};
        defer if (scratch.len > 0) self.allocator.free(scratch);

        self.lock.lockUncancelable(self.io);
        while (true) {
            if (self.queue_head) |job| {
                self.queue_head = job.next;
                if (self.queue_head == null) self.queue_tail = null;
                job.next = null;
                self.lock.unlock(self.io);

                job.run(job, scratch);

                self.lock.lockUncancelable(self.io);
                if (self.done_tail) |t| t.next = job else self.done_head = job;
                self.done_tail = job;
                if (self.notify_fn) |f| f(self.notify_ctx);
                continue;
            }
            if (self.stopping) break;
            self.cond.waitTimeout(self.io, &self.lock, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @as(i96, @intCast(self.idle_exit_ms)) * std.time.ns_per_ms },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => if (self.queue_head == null) break,
                else => {},
            };
        }
        self.running = false;
        self.lock.unlock(self.io);
    }
};
