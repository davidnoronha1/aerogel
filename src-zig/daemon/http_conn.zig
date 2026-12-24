//! Non-blocking HTTP/1.1 connections for the daemon's event loop.
//!
//! Every HTTP connection is a small state record advanced by the single poll
//! loop, so a slow peer or a large file never blocks other windows:
//!
//! - `head`:    read the request head into an 8 KiB buffer (30 s deadline;
//!              between requests on a kept-alive connection, the idle timeout).
//! - `body`:    read a small request body (≤ 8 MiB) into memory.
//! - `upload`:  feed a file-grant PUT body into its temp file as it arrives.
//! - `working`: the worker thread has the connection: an upload chunk write,
//!              the blocking part of a save (base hash and copy, fsync, atomic
//!              replace) or a first-time gzip; no reads, no deadline.
//! - `respond`: write the response; a deferred file is sent in 256 KiB
//!              `platform.fs.sendFileSlice` slices, one per POLLOUT.
//!
//! The request is handed to the same middleware stack standalone mode uses
//! (`BridgeHttpServer.dispatch`) once its head (and small body) is buffered:
//! `std.http.Server` parses the buffered head and writes the response into
//! memory, so handlers are unchanged. Slow work comes back in
//! `Response.deferred`.
//!
//! Memory per connection is the record plus the 8 KiB head buffer, plus the
//! response head; file bodies are never buffered (an upload holds at most one
//! `write_chunk_bytes` chunk, and its socket is not read while that is being
//! written).
//!
//! HTTP/1.1 connections are reused when the response is self-delimiting and not
//! an error, and the request body (never chunked) was read completely. Every
//! request is parsed and dispatched afresh, so Host routing, Origin and grant
//! checks apply to each one. At the connection cap the longest-idle connection
//! is dropped to make room.
//! Threads: none here, plus at most one on-demand worker (`worker.zig`).
//! Only `platform.handle`, `platform.event` and `platform.fs` are used for I/O.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const server_mod = @import("../server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const files_mod = @import("../files/grants.zig");
const socket_mod = @import("../net/socket.zig");
const compress_mod = @import("../util/compress.zig");
const log_mod = @import("../util/log.zig");
const worker_mod = @import("worker.zig");

pub const default_header_timeout_ms: i64 = 30 * 1000;
pub const default_transfer_timeout_ms: i64 = 60 * 1000;
/// How long a kept-alive connection may sit between requests.
pub const default_idle_timeout_ms: i64 = 30 * 1000;
/// Response buffers above this are freed between requests.
const retain_buffer_bytes: usize = 16 * 1024;
/// Largest file slice sent per POLLOUT.
pub const default_slice_bytes: usize = files_mod.ChunkSize;
/// In-memory request bodies (everything except file-grant PUT) are capped
/// like standalone mode.
pub const max_body_bytes: usize = 8 * 1024 * 1024;
pub const max_connections: usize = 256;
/// Shared read buffer and generic send-file scratch (the loop is one thread).
const scratch_bytes: usize = 64 * 1024;
/// Most body bytes read from one connection per readiness event, so one fast
/// uploader cannot starve the others.
const max_read_per_event: usize = 256 * 1024;
/// Upload bytes gathered before they are handed to the worker.
pub const write_chunk_bytes: usize = 128 * 1024;

const continue_100 = "HTTP/1.1 100 Continue\r\n\r\n";
/// Largest request head accepted (request line + headers + blank line).
pub const max_head_bytes: usize = 8 * 1024;
const Head = std.http.Server.Request.Head;

// ---------------------------------------------------------------------------
// HTTP/1.1 head and body framing
// ---------------------------------------------------------------------------

/// Length of the head at the start of `buf`, or null until the blank line has
/// arrived.
pub fn headLength(buf: []const u8) ?usize {
    var parser: std.http.HeadParser = .{};
    const len = parser.feed(buf);
    return if (parser.state == .finished) len else null;
}

/// `std`'s head parser, plus the two framing checks it leaves to the caller:
/// a request with both `Content-Length` and `Transfer-Encoding` is refused
/// (request smuggling), as is any transfer coding other than `chunked`, whose
/// body length we could not know.
pub fn parseHead(bytes: []const u8) !Head {
    const head = try Head.parse(bytes);
    var headers = std.http.HeaderIterator.init(bytes);
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) continue;
        if (!std.ascii.eqlIgnoreCase(header.value, "chunked")) return error.HttpTransferEncodingUnsupported;
        if (head.content_length != null) return error.HttpHeadersInvalid;
    }
    return head;
}

fn hasBody(head: Head) bool {
    return head.transfer_encoding == .chunked or (head.content_length orelse 0) > 0;
}

/// Whether another request may follow this one. Never after a chunked body:
/// its trailer is not read.
fn reusable(head: Head) bool {
    return head.version == .@"HTTP/1.1" and head.keep_alive and head.transfer_encoding != .chunked;
}

/// Incremental chunked-body reader over `std.http.ChunkParser`.
pub const ChunkedBody = struct {
    parser: std.http.ChunkParser = .init,
    saw_digit: bool = false,
    done: bool = false,

    const Step = struct { consumed: usize, data: []const u8 };

    /// Consume framing up to and including at most one run of body data.
    pub fn next(self: *ChunkedBody, in: []const u8) error{BadChunk}!Step {
        var i: usize = 0;
        while (i < in.len and !self.done) {
            if (self.parser.state == .data) {
                const take: usize = @intCast(@min(self.parser.chunk_len, in.len - i));
                self.parser.chunk_len -= take;
                if (self.parser.chunk_len == 0) self.parser.state = .data_suffix;
                return .{ .consumed = i + take, .data = in[i..][0..take] };
            }
            // `ChunkParser` reads a size line without digits as size 0, which
            // would end a garbled upload as if it were complete.
            if (self.parser.state == .head_size) {
                if (std.ascii.isHex(in[i])) self.saw_digit = true else if (!self.saw_digit) return error.BadChunk;
            }
            _ = self.parser.feed(in[i..][0..1]);
            i += 1;
            if (self.parser.state == .invalid) return error.BadChunk;
            if (self.parser.state == .data) {
                self.saw_digit = false;
                self.done = self.parser.chunk_len == 0;
            }
        }
        return .{ .consumed = i, .data = "" };
    }
};

/// Called when a handler took over the socket (WebSocket upgrade). `pending`
/// is the response written so far (the 101 head), which the new owner must
/// send before anything else.
pub const ReleasedFn = *const fn (ctx: ?*anyopaque, fd: platform.Handle, pending: []const u8) void;

// ---------------------------------------------------------------------------
// Connection state
// ---------------------------------------------------------------------------

const Phase = enum { head, body, upload, working, respond, linger };

/// After replying without reading the whole request (errors), keep reading
/// and discarding input this long so the reply is not lost to a reset.
const linger_ms: i64 = 2 * 1000;

const Task = struct {
    job: worker_mod.Job = .{ .run = run },
    conn: *Conn,
    io: std.Io,
    kind: enum { upload_step, upload_write, gzip },

    fn run(job: *worker_mod.Job, scratch: []u8) void {
        const self: *Task = @fieldParentPtr("job", job);
        const c = self.conn;
        switch (self.kind) {
            .upload_step => c.upload.?.runBlocking(scratch),
            .upload_write => {
                const up = c.upload.?;
                up.writeBody(c.pending.items);
                if (c.body_ended) {
                    up.finishBody();
                    up.runBlocking(scratch);
                }
            },
            .gzip => c.gzip.?.run(self.io),
        }
    }
};

const Conn = struct {
    fd: platform.Handle,
    phase: Phase = .head,
    closed: bool = false,
    /// The socket now belongs to someone else (WebSocket); do not close it.
    released: bool = false,
    deadline_ms: i64,

    head_fill: usize = 0,
    head_len: usize = 0,
    head: Head = undefined,
    /// Bytes after the head that arrived with it have been consumed.
    head_extra_fed: bool = false,
    upload_candidate: bool = false,
    /// The whole request body is buffered in `body` (non-upload path).
    body_done: bool = false,
    /// Every byte of the request has been read from the socket.
    input_done: bool = false,
    /// Since when no byte of a next request has arrived (for eviction).
    idle_since_ms: i64,
    /// Requests already answered on this connection.
    served: u32 = 0,

    body: std.ArrayList(u8) = .empty,
    body_remaining: u64 = 0,
    chunked: ChunkedBody = .{},

    out: std.ArrayList(u8) = .empty,
    out_pos: usize = 0,
    file: ?server_mod.DeferredFile = null,
    upload: ?*files_mod.UploadJob = null,
    task: Task = undefined,
    /// Upload bytes for the worker's next write.
    pending: std.ArrayList(u8) = .empty,
    /// The upload's whole body has been read.
    body_ended: bool = false,
    gzip: ?*server_mod.GzipJob = null,

    /// The response being sent leaves the connection open.
    reuse: bool = false,

    head_buf: [max_head_bytes]u8 = undefined,

    /// Where this request ends in `head_buf` (head plus any counted body that
    /// arrived with it); later bytes belong to the next request.
    fn requestEnd(c: *const Conn) usize {
        const body: u64 = c.head.content_length orelse 0;
        return c.head_len + @as(usize, @intCast(@min(body, c.head_fill - c.head_len)));
    }
};

// ---------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------

pub const Engine = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *BridgeHttpServer,
    conns: std.ArrayList(*Conn) = .empty,
    poll_start: usize = 0,
    polled: usize = 0,
    scratch: []u8,
    worker: worker_mod.Worker,

    released_ctx: ?*anyopaque = null,
    released_fn: ?ReleasedFn = null,

    header_timeout_ms: i64 = default_header_timeout_ms,
    idle_timeout_ms: i64 = default_idle_timeout_ms,
    connection_limit: usize = max_connections,
    transfer_timeout_ms: i64 = default_transfer_timeout_ms,
    slice_bytes: usize = default_slice_bytes,

    /// `notify_fn(notify_ctx)` is called from the save worker when a job is
    /// done; it must wake the loop, which then calls `onWake`.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        server: *BridgeHttpServer,
        notify_ctx: ?*anyopaque,
        notify_fn: ?*const fn (ctx: ?*anyopaque) void,
    ) !Engine {
        var worker = worker_mod.Worker.init(allocator, io);
        worker.notify_ctx = notify_ctx;
        worker.notify_fn = notify_fn;
        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .scratch = try allocator.alloc(u8, scratch_bytes),
            .worker = worker,
        };
    }

    pub fn deinit(self: *Engine) void {
        // Let queued work finish (an upload's temp file is renamed or removed).
        self.worker.deinit();
        _ = self.worker.takeDone();
        for (self.conns.items) |c| self.destroyConn(c);
        self.conns.deinit(self.allocator);
        self.allocator.free(self.scratch);
    }

    pub fn listenHandle(self: *const Engine) platform.Handle {
        return self.server.listener.?.server.socket.handle;
    }

    pub fn connectionCount(self: *const Engine) usize {
        return self.conns.items.len;
    }

    fn nowMs(self: *const Engine) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    /// Append one poll entry per connection. Call `processReady` with the
    /// same array after polling.
    pub fn appendPollFds(self: *Engine, list: *std.ArrayList(platform.event.PollFd), a: std.mem.Allocator) !void {
        const POLL = platform.event.POLL;
        self.poll_start = list.items.len;
        for (self.conns.items) |c| {
            var ev: i16 = switch (c.phase) {
                // A pipelined request is already buffered: POLLOUT fires at
                // once and `processReady` parses it, without recursion.
                .head => if (hasPipelined(c)) POLL.IN | POLL.OUT else POLL.IN,
                .body, .upload, .linger => POLL.IN,
                .respond => POLL.OUT,
                .working => {
                    // Not polled at all while the worker owns it, so a peer
                    // that hangs up mid-save cannot make poll spin on HUP.
                    try list.append(a, platform.event.pollFd(platform.invalid_handle, 0));
                    continue;
                },
            };
            if (c.out_pos < c.out.items.len) ev |= POLL.OUT;
            try list.append(a, platform.event.pollFd(c.fd, ev));
        }
        self.polled = self.conns.items.len;
    }

    pub fn processReady(self: *Engine, fds: []const platform.event.PollFd) void {
        const POLL = platform.event.POLL;
        var i: usize = 0;
        while (i < self.polled and self.poll_start + i < fds.len) : (i += 1) {
            const rev = fds[self.poll_start + i].revents;
            if (rev == 0) continue;
            const c = self.conns.items[i];
            if (c.closed or c.phase == .working) continue;
            if ((rev & (POLL.ERR | POLL.NVAL)) != 0) {
                self.closeConn(c);
                continue;
            }
            if ((rev & POLL.OUT) != 0) {
                if (c.phase == .head and hasPipelined(c)) {
                    self.parseHeadBytes(c);
                    continue;
                }
                self.flush(c);
            }
            if (c.closed) continue;
            if ((rev & (POLL.IN | POLL.HUP)) != 0) {
                switch (c.phase) {
                    .head, .body, .upload => self.onReadable(c),
                    .linger => self.drainLinger(c),
                    .respond => if ((rev & POLL.OUT) == 0) self.closeConn(c),
                    .working => {},
                }
            }
        }
    }

    /// Accept every queued connection (the listener is non-blocking).
    pub fn acceptReady(self: *Engine) void {
        if (self.server.listener == null) return;
        const listen_fd = self.listenHandle();
        while (platform.ipc.accept(listen_fd)) |fd| {
            if (self.conns.items.len >= self.connection_limit and !self.evictIdle()) {
                platform.handle.close(fd);
                continue;
            }
            platform.handle.setNonBlocking(fd);
            const c = self.allocator.create(Conn) catch {
                platform.handle.close(fd);
                continue;
            };
            const now = self.nowMs();
            c.* = .{ .fd = fd, .deadline_ms = now + self.header_timeout_ms, .idle_since_ms = now };
            self.conns.append(self.allocator, c) catch {
                self.allocator.destroy(c);
                platform.handle.close(fd);
                continue;
            };
        }
    }

    /// Drop the connection that has waited longest for a request. Only called
    /// from `acceptReady`, after `processReady` is done with its indices.
    fn evictIdle(self: *Engine) bool {
        var oldest: ?usize = null;
        for (self.conns.items, 0..) |c, i| {
            if (c.phase != .head or c.head_fill != 0 or c.closed) continue;
            if (oldest == null or c.idle_since_ms < self.conns.items[oldest.?].idle_since_ms) oldest = i;
        }
        const i = oldest orelse return false;
        self.destroyConn(self.conns.orderedRemove(i));
        self.polled = 0;
        return true;
    }

    /// Collect finished worker jobs (call when the wake handle fires).
    pub fn onWake(self: *Engine) void {
        var job = self.worker.takeDone();
        while (job) |j| {
            job = j.next;
            const task: *Task = @fieldParentPtr("job", j);
            const c = task.conn;
            if (task.kind == .gzip) {
                self.dispatch(c);
                continue;
            }
            c.pending.clearRetainingCapacity();
            switch (c.upload.?.stage) {
                .receive => self.beginReceive(c),
                .finished => self.finishUpload(c),
                .prepare, .commit => self.finishUpload(c), // not reached: the worker always advances the stage
            }
        }
    }

    /// Hand the connection to the worker until `onWake`.
    fn startWork(self: *Engine, c: *Conn, kind: @FieldType(Task, "kind"), urgent: bool) !void {
        c.task = .{ .conn = c, .io = self.io, .kind = kind };
        c.task.job.urgent = urgent;
        c.phase = .working;
        c.deadline_ms = std.math.maxInt(i64);
        try self.worker.submit(&c.task.job);
    }

    /// An app's grant registry is going away: uploads into it still finish
    /// (the file is saved) but no longer update the registry.
    pub fn forgetGrants(self: *Engine, fg: *files_mod.FileGrants) void {
        for (self.conns.items) |c| {
            if (c.upload) |up| {
                if (up.grants == fg) up.grants = null;
            }
        }
    }

    /// Close connections past their no-progress deadline and free closed ones.
    pub fn sweep(self: *Engine) void {
        const now = self.nowMs();
        for (self.conns.items) |c| {
            if (!c.closed and c.phase != .working and now > c.deadline_ms) {
                log_mod.logger.debug("[HTTP] closing stalled connection (phase={s})", .{@tagName(c.phase)});
                self.closeConn(c);
            }
        }
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const c = self.conns.items[i];
            if (c.closed) {
                _ = self.conns.orderedRemove(i);
                self.destroyConn(c);
            } else i += 1;
        }
        self.polled = 0;
    }

    // ------------------------------------------------------------------
    // Connection steps
    // ------------------------------------------------------------------

    fn progress(self: *Engine, c: *Conn) void {
        const t = if (c.phase == .head) self.header_timeout_ms else self.transfer_timeout_ms;
        c.deadline_ms = self.nowMs() + t;
    }

    fn closeConn(self: *Engine, c: *Conn) void {
        _ = self;
        c.closed = true;
    }

    fn destroyConn(self: *Engine, c: *Conn) void {
        if (c.served > 0) log_mod.logger.debug("[HTTP] connection closed after {d} reused requests", .{c.served});
        if (c.file) |f| platform.handle.close(f.handle);
        if (c.upload) |up| up.destroy();
        if (c.gzip) |g| g.destroy();
        c.pending.deinit(self.allocator);
        if (!c.released) platform.handle.close(c.fd);
        c.body.deinit(self.allocator);
        c.out.deinit(self.allocator);
        self.allocator.destroy(c);
    }

    fn onReadable(self: *Engine, c: *Conn) void {
        if (c.phase == .head) return self.readHead(c);
        var total: usize = 0;
        while (total < max_read_per_event and !c.closed and (c.phase == .body or c.phase == .upload) and c.pending.items.len < write_chunk_bytes) {
            // Never read past a counted body: what follows is the next request.
            var want: usize = if (c.head.transfer_encoding == .chunked) self.scratch.len else @intCast(@min(c.body_remaining, self.scratch.len));
            if (c.phase == .upload) want = @min(want, write_chunk_bytes - c.pending.items.len);
            if (want == 0) break;
            const n = platform.handle.read(c.fd, self.scratch[0..want]) catch |err| {
                if (err != error.WouldBlock) return self.closeConn(c);
                break;
            };
            if (n == 0) return self.closeConn(c);
            total += n;
            self.progress(c);
            self.feedBody(c, self.scratch[0..n]);
        }
        self.writeUpload(c);
    }

    /// Give the worker what has been gathered. The socket is not read again
    /// until it is written.
    fn writeUpload(self: *Engine, c: *Conn) void {
        if (c.closed or c.phase != .upload) return;
        if (c.pending.items.len == 0 and !c.body_ended) return;
        const up = c.upload.?;
        self.startWork(c, .upload_write, !c.body_ended) catch {
            up.fail(500, "Worker unavailable");
            self.finishUpload(c);
        };
    }

    /// Discard input until the peer closes (or the linger deadline passes).
    fn drainLinger(self: *Engine, c: *Conn) void {
        var total: usize = 0;
        while (total < max_read_per_event) {
            const n = platform.handle.read(c.fd, self.scratch) catch |err| {
                if (err != error.WouldBlock) self.closeConn(c);
                return;
            };
            if (n == 0) return self.closeConn(c);
            total += n;
        }
    }

    fn hasPipelined(c: *const Conn) bool {
        return c.served > 0 and c.phase == .head and c.head_fill > 0 and
            headLength(c.head_buf[0..c.head_fill]) != null;
    }

    /// Act on the head bytes buffered so far.
    fn parseHeadBytes(self: *Engine, c: *Conn) void {
        if (headLength(c.head_buf[0..c.head_fill])) |len| {
            self.onHead(c, len);
        } else if (c.head_fill == c.head_buf.len) {
            self.replyStatus(c, 431);
        }
    }

    fn readHead(self: *Engine, c: *Conn) void {
        if (hasPipelined(c)) return self.parseHeadBytes(c);
        while (c.phase == .head and !c.closed) {
            const n = platform.handle.read(c.fd, c.head_buf[c.head_fill..]) catch |err| {
                if (err != error.WouldBlock) self.closeConn(c);
                return;
            };
            if (n == 0) return self.closeConn(c);
            c.head_fill += n;
            self.progress(c);
            self.parseHeadBytes(c);
        }
    }

    fn onHead(self: *Engine, c: *Conn, len: usize) void {
        c.head_len = len;
        c.head = parseHead(c.head_buf[0..len]) catch |err| return self.replyStatus(c, switch (err) {
            error.HttpTransferEncodingUnsupported => 501,
            else => 400,
        });
        const expect_continue = c.head.expect != null;
        if (expect_continue and !std.ascii.eqlIgnoreCase(c.head.expect.?, "100-continue")) return self.replyStatus(c, 417);
        c.body_remaining = c.head.content_length orelse 0;
        c.input_done = !hasBody(c.head);
        c.phase = .body;
        self.progress(c);

        // File-grant PUTs are dispatched before their body: the handler checks
        // the grant and preconditions and returns an UploadJob to stream into.
        const path_end = std.mem.indexOfScalar(u8, c.head.target, '?') orelse c.head.target.len;
        c.upload_candidate = c.head.method == .PUT and
            std.mem.startsWith(u8, c.head.target[0..path_end], files_mod.FilePathPrefix);
        if (c.upload_candidate or !hasBody(c.head)) return self.dispatch(c);

        if ((c.head.content_length orelse 0) > max_body_bytes) return self.replyStatus(c, 413);
        if (expect_continue) self.queueOut(c, continue_100);
        c.head_extra_fed = true;
        self.feedBody(c, c.head_buf[c.head_len..c.head_fill]);
        if (c.phase == .body and !c.closed) self.flush(c);
    }

    /// Feed request body bytes (Content-Length or chunked) to the current
    /// consumer: the in-memory body or the upload's temp file.
    fn feedBody(self: *Engine, c: *Conn, bytes: []const u8) void {
        var rest = bytes;
        if (c.head.transfer_encoding == .chunked) {
            while (rest.len > 0 and !c.chunked.done) {
                const step = c.chunked.next(rest) catch return self.bodyError(c, 400, "Bad chunked body");
                rest = rest[step.consumed..];
                if (step.data.len > 0) {
                    self.consumeBody(c, step.data);
                    if (c.closed or (c.phase != .body and c.phase != .upload)) return;
                }
            }
            if (c.chunked.done) self.bodyComplete(c);
        } else {
            if (c.body_remaining > 0 and rest.len > 0) {
                const take: usize = @intCast(@min(c.body_remaining, rest.len));
                c.body_remaining -= take;
                self.consumeBody(c, rest[0..take]);
                if (c.closed or (c.phase != .body and c.phase != .upload)) return;
            }
            if (c.body_remaining == 0) self.bodyComplete(c);
        }
    }

    fn consumeBody(self: *Engine, c: *Conn, data: []const u8) void {
        switch (c.phase) {
            .body => {
                if (c.body.items.len + data.len > max_body_bytes) return self.replyStatus(c, 413);
                c.body.appendSlice(self.allocator, data) catch return self.closeConn(c);
            },
            .upload => c.pending.appendSlice(self.allocator, data) catch return self.closeConn(c),
            else => {},
        }
    }

    fn bodyComplete(self: *Engine, c: *Conn) void {
        c.input_done = true;
        switch (c.phase) {
            .body => {
                c.body_done = true;
                self.dispatch(c);
            },
            .upload => c.body_ended = true,
            else => {},
        }
    }

    fn bodyError(self: *Engine, c: *Conn, status: u16, msg: []const u8) void {
        if (c.upload) |up| {
            up.fail(status, msg);
            return self.finishUpload(c);
        }
        self.replyStatus(c, status);
    }

    /// Hand the buffered request to the middleware stack.
    fn dispatch(self: *Engine, c: *Conn) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var reader = std.Io.Reader.fixed(c.head_buf[0..c.head_fill]);
        var std_server = std.http.Server.init(&reader, &aw.writer);
        var http_req = std_server.receiveHead() catch return self.replyStatus(c, 400);
        // The body (if any) is already read and "100 Continue" already sent;
        // keep std from sending another.
        if (!c.upload_candidate) http_req.head.expect = null;

        const raw_url = http_req.head.target;
        const path_end = std.mem.indexOfScalar(u8, raw_url, '?') orelse raw_url.len;
        const decoded_path = server_mod.decodeUrlPath(arena, raw_url[0..path_end]) catch return self.replyStatus(c, 400);
        log_mod.logger.debug("[HTTP] {s} {s}", .{ @tagName(http_req.head.method), raw_url });

        var req = server_mod.Request{
            .server = self.server,
            .arena = arena,
            .method = @tagName(http_req.head.method),
            .raw_url = raw_url,
            .path = decoded_path,
            .query = if (path_end < raw_url.len) raw_url[path_end + 1 ..] else "",
            .headers = http_req.head_buffer,
            .body = c.body.items,
            .body_deferred = c.upload_candidate,
            .http = &http_req,
        };
        var res = server_mod.Response{
            .server = self.server,
            .arena = arena,
            .http = &http_req,
            .fd = c.fd,
            .keep_alive = reusable(c.head) and c.input_done,
            .gzipped = c.gzip,
        };
        // The body was consumed here, not by std: tell it there is nothing to
        // discard, or it would mark the connection for closing.
        if (res.keep_alive and c.head.content_length != null) std_server.reader.state = .ready;

        self.server.handle(&req, &res);

        if (res.deferred == .gzip) {
            c.gzip = res.deferred.gzip;
            // On failure the replay finds no result and sends the file plain.
            self.startWork(c, .gzip, true) catch self.dispatch(c);
            return;
        }
        if (c.gzip) |g| {
            g.destroy();
            c.gzip = null;
        }

        if (res.socket_released) {
            c.released = true;
            c.closed = true;
            if (self.released_fn) |f| f(self.released_ctx, c.fd, aw.written());
            return;
        }

        // For an upload this is only "100 Continue"; `finishUpload` decides.
        c.reuse = reusable(c.head) and c.input_done and responseAllowsReuse(aw.written());
        self.queueOut(c, aw.written());
        switch (res.deferred) {
            .none => c.phase = .respond,
            .file => |f| {
                c.file = f;
                c.phase = .respond;
                platform.fs.adviseWillNeed(f.handle, f.offset, @min(f.length, self.slice_bytes));
            },
            .gzip => unreachable, // handled above
            .upload => |up| {
                c.upload = up;
                // A body already buffered (the path was spelled so that the
                // PUT was not recognised before dispatch) is written in
                // `beginReceive`, after any base copy.
                if (c.head.expect != null and !c.body_done) {
                    self.queueOut(c, continue_100);
                    self.flush(c);
                    if (c.closed) return;
                }
                if (up.needsWorker()) return self.runStep(c);
                return self.beginReceive(c);
            },
        }
        self.progress(c);
        self.flush(c);
    }

    /// The upload's base check and copy, before its body.
    fn runStep(self: *Engine, c: *Conn) void {
        const up = c.upload.?;
        self.startWork(c, .upload_step, false) catch {
            up.fail(500, "Worker unavailable");
            self.finishUpload(c);
        };
    }

    /// The upload is ready for body bytes (after dispatch, or after the
    /// worker verified and copied the append base).
    fn beginReceive(self: *Engine, c: *Conn) void {
        c.phase = .upload;
        self.progress(c);
        if (c.body_done) {
            c.pending.appendSlice(self.allocator, c.body.items) catch return self.closeConn(c);
            c.body.clearRetainingCapacity();
            c.body_done = false;
            c.body_ended = true;
            return self.writeUpload(c);
        }
        if (!c.head_extra_fed) {
            c.head_extra_fed = true;
            self.feedBody(c, c.head_buf[c.head_len..c.head_fill]);
        }
        self.writeUpload(c);
        if (!c.closed and c.phase == .upload) self.flush(c);
    }

    fn finishUpload(self: *Engine, c: *Conn) void {
        const up = c.upload.?;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        up.writeResponse(&aw.writer, reusable(c.head) and c.input_done) catch return self.closeConn(c);
        up.destroy();
        c.upload = null;
        c.pending.clearAndFree(self.allocator);
        // Drop any unsent "100 Continue"; the final status replaces it.
        if (c.out_pos == 0) c.out.clearRetainingCapacity();
        c.reuse = reusable(c.head) and c.input_done and responseAllowsReuse(aw.written());
        self.queueOut(c, aw.written());
        c.phase = .respond;
        self.progress(c);
        self.flush(c);
    }

    fn queueOut(self: *Engine, c: *Conn, bytes: []const u8) void {
        c.out.appendSlice(self.allocator, bytes) catch self.closeConn(c);
    }

    fn replyStatus(self: *Engine, c: *Conn, status: u16) void {
        const st: std.http.Status = @fromBackingInt(@intCast(status));
        var buf: [160]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "HTTP/1.1 {d} {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{ status, st.phrase() orelse "" }) catch return self.closeConn(c);
        c.out.clearRetainingCapacity();
        c.out_pos = 0;
        c.reuse = false;
        self.queueOut(c, head);
        c.phase = .respond;
        self.progress(c);
        self.flush(c);
    }

    /// Write pending bytes, then (in `respond`) at most one file slice. Closes
    /// the connection once the response is complete.
    fn flush(self: *Engine, c: *Conn) void {
        while (c.out_pos < c.out.items.len) {
            const n = platform.handle.write(c.fd, c.out.items[c.out_pos..]) catch |err| {
                if (err != error.WouldBlock) self.closeConn(c);
                return;
            };
            if (n == 0) return self.closeConn(c);
            c.out_pos += n;
            self.progress(c);
        }
        c.out.clearRetainingCapacity();
        c.out_pos = 0;
        if (c.phase != .respond) return;

        if (c.file) |*f| {
            if (f.length > 0) {
                const want: usize = @intCast(@min(f.length, self.slice_bytes));
                const n = platform.fs.sendFileSlice(c.fd, f.handle, f.offset, want, self.scratch) catch |err| {
                    if (err != error.WouldBlock) self.closeConn(c);
                    return;
                };
                // 0 = the file shrank under us; the peer sees a short body.
                if (n == 0) return self.closeConn(c);
                f.offset += n;
                f.length -= n;
                self.progress(c);
                if (f.length > 0) {
                    platform.fs.adviseWillNeed(f.handle, f.offset, @min(f.length, self.slice_bytes));
                    return; // next slice on the next POLLOUT
                }
            }
            platform.handle.close(f.handle);
            c.file = null;
        }
        // Response complete.
        if (c.reuse) return self.nextRequest(c);
        if (c.head.transfer_encoding == .chunked or !c.input_done or c.head_fill > c.requestEnd()) {
            platform.handle.shutdownWrite(c.fd);
            c.phase = .linger;
            c.deadline_ms = self.nowMs() + linger_ms;
            return;
        }
        self.closeConn(c);
    }

    /// Reset the record for the next request, keeping bytes already read.
    fn nextRequest(self: *Engine, c: *Conn) void {
        const end = c.requestEnd();
        const left = c.head_fill - end;
        std.mem.copyForwards(u8, c.head_buf[0..left], c.head_buf[end..c.head_fill]);
        c.head_fill = left;
        c.head_len = 0;
        c.head = undefined;
        c.head_extra_fed = false;
        c.upload_candidate = false;
        c.body_done = false;
        c.input_done = false;
        c.body_remaining = 0;
        c.chunked = .{};
        c.reuse = false;
        c.body_ended = false;
        if (c.body.capacity > retain_buffer_bytes) c.body.clearAndFree(self.allocator) else c.body.clearRetainingCapacity();
        if (c.out.capacity > retain_buffer_bytes) c.out.clearAndFree(self.allocator);
        c.served += 1;
        c.phase = .head;
        c.idle_since_ms = self.nowMs();
        c.deadline_ms = c.idle_since_ms + if (left > 0) self.header_timeout_ms else self.idle_timeout_ms;
    }
};

/// Whether the response head just built allows another request: not an error,
/// no `connection: close`, and a body whose end the client can find. This
/// covers every writer, including app middleware.
fn responseAllowsReuse(head: []const u8) bool {
    var bytes = head;
    if (std.mem.startsWith(u8, bytes, continue_100)) bytes = bytes[continue_100.len..];
    var lines = std.mem.splitSequence(u8, bytes, "\r\n");
    const status_line = lines.next() orelse return false;
    if (status_line.len < 12 or !std.mem.startsWith(u8, status_line, "HTTP/1.1 ")) return false;
    const status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return false;
    if (status < 200 or status >= 400) return false;
    var delimited = status == 204 or status == 304;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "connection") and !std.ascii.eqlIgnoreCase(value, "keep-alive")) return false;
        if (std.ascii.eqlIgnoreCase(name, "content-length") or std.ascii.eqlIgnoreCase(name, "transfer-encoding")) delimited = true;
    }
    return delimited;
}

// ---------------------------------------------------------------------------
// Test harness: a poll loop around one Engine on its own thread.
// ---------------------------------------------------------------------------

const EventLoop = @import("../server/event_loop.zig").EventLoop;
