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
//! (`HTTPServer.dispatchFrom`) once its head (and small body) is buffered:
//! `std.http.Server` parses the buffered head and writes the response into
//! memory, so handlers are unchanged. Handlers with large bodies see
//! `Response.can_defer` and return their work in `Response.deferred`.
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
const server_mod = @import("../server/http_server.zig");
const HTTPServer = server_mod.HTTPServer;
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

/// Length of the head at the start of `buf`, or null until the blank line has
/// arrived.
fn headLength(buf: []const u8) ?usize {
    var parser: std.http.HeadParser = .{};
    const len = parser.feed(buf);
    return if (parser.state == .finished) len else null;
}

/// `std`'s head parser, plus the two framing checks it leaves to the caller:
/// a request with both `Content-Length` and `Transfer-Encoding` is refused
/// (request smuggling), as is any transfer coding other than `chunked`, whose
/// body length we could not know.
fn parseHead(bytes: []const u8) !Head {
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
const ChunkedBody = struct {
    parser: std.http.ChunkParser = .init,
    saw_digit: bool = false,
    done: bool = false,

    const Step = struct { consumed: usize, data: []const u8 };

    /// Consume framing up to and including at most one run of body data.
    fn next(self: *ChunkedBody, in: []const u8) error{BadChunk}!Step {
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
    sock: socket_mod.Socket,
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

pub const Engine = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *HTTPServer,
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
        server: *HTTPServer,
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
            // Handlers only read the handle from `sock` (WebSocket upgrade).
            const sock: socket_mod.Socket = .{ .stream = .{ .socket = .{
                .handle = fd,
                .address = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) },
            } } };
            const now = self.nowMs();
            c.* = .{ .sock = sock, .fd = fd, .deadline_ms = now + self.header_timeout_ms, .idle_since_ms = now };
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
            .sock = c.sock,
            .can_defer = true,
            .keep_alive = reusable(c.head) and c.input_done,
            .can_defer_gzip = c.gzip == null,
            .gzipped = c.gzip,
        };
        // The body was consumed here, not by std: tell it there is nothing to
        // discard, or it would mark the connection for closing.
        if (res.keep_alive and c.head.content_length != null) std_server.reader.state = .ready;

        self.server.dispatchFrom(0, &req, &res) catch |err| {
            log_mod.logger.err("[HTTP] middleware error: {any}", .{err});
            if (!res.sent and res.deferred == .none) {
                res.send(500, "text/plain; charset=utf-8", "Internal Server Error") catch {};
            }
        };
        if (!res.sent and res.deferred == .none) {
            res.send(404, "text/plain; charset=utf-8", "Not Found") catch {};
        }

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

pub const TestLoop = struct {
    engine: Engine,
    wake: platform.event.WakeSignal,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    fn notify(ctx: ?*anyopaque) void {
        const self: *TestLoop = @ptrCast(@alignCast(ctx.?));
        self.wake.signal();
    }

    pub fn start(allocator: std.mem.Allocator, io: std.Io, server: *HTTPServer) !*TestLoop {
        const self = try allocator.create(TestLoop);
        errdefer allocator.destroy(self);
        self.* = .{ .engine = undefined, .wake = try platform.event.WakeSignal.init() };
        self.engine = try Engine.init(allocator, io, server, self, notify);
        self.engine.worker.stack_size = worker_mod.test_stack_size;
        platform.handle.setNonBlocking(self.engine.listenHandle());
        return self;
    }

    pub fn run(self: *TestLoop) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    fn loop(self: *TestLoop) void {
        const POLL = platform.event.POLL;
        var fds: std.ArrayList(platform.event.PollFd) = .empty;
        defer fds.deinit(self.engine.allocator);
        while (!self.stop.load(.acquire)) {
            self.engine.sweep();
            fds.clearRetainingCapacity();
            fds.append(self.engine.allocator, platform.event.pollFd(self.engine.listenHandle(), POLL.IN)) catch return;
            fds.append(self.engine.allocator, platform.event.pollFd(self.wake.pollHandle(), POLL.IN)) catch return;
            self.engine.appendPollFds(&fds, self.engine.allocator) catch return;
            const n = platform.event.poll(fds.items, 20) catch continue;
            if (n == 0) continue;
            if ((fds.items[1].revents & POLL.IN) != 0) {
                self.wake.drain();
                self.engine.onWake();
            }
            self.engine.processReady(fds.items);
            if ((fds.items[0].revents & POLL.IN) != 0) self.engine.acceptReady();
        }
    }

    pub fn stopAndDestroy(self: *TestLoop) void {
        const a = self.engine.allocator;
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.engine.deinit();
        self.wake.deinit();
        a.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testConnect(io: std.Io, port: u16) !std.Io.net.Stream {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
    return addr.connect(io, .{ .mode = .stream });
}

fn testSend(io: std.Io, stream: *std.Io.net.Stream, bytes: []const u8) !void {
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

/// Read until EOF (or reset); returns everything received.
fn testReadAll(alloc: std.mem.Allocator, io: std.Io, stream: *std.Io.net.Stream) ![]u8 {
    var rbuf: [64 * 1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var tmp: [64 * 1024]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        try out.appendSlice(alloc, tmp[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

fn testExchange(alloc: std.mem.Allocator, io: std.Io, port: u16, req: []const u8) ![]u8 {
    var s = try testConnect(io, port);
    defer s.close(io);
    try testSend(io, &s, req);
    return testReadAll(alloc, io, &s);
}

fn bodyOf(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

fn nowMsTest(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

const StaticFixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    srv: *HTTPServer,
    loop: *TestLoop,
    port: u16,

    fn init(alloc: std.mem.Allocator, io: std.Io) !StaticFixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        errdefer alloc.free(root);
        const srv = try HTTPServer.init(alloc, io, 0, "http://localhost:0", .{ .disk = root }, null, null);
        errdefer srv.deinit();
        try srv.addDefaultMiddleware();
        const loop = try TestLoop.start(alloc, io, srv);
        return .{ .tmp = tmp, .root = root, .srv = srv, .loop = loop, .port = srv.port };
    }

    fn deinit(self: *StaticFixture, alloc: std.mem.Allocator) void {
        self.loop.stopAndDestroy();
        self.srv.deinit();
        alloc.free(self.root);
        self.tmp.cleanup();
    }
};

test "http_conn: sliced file send is byte-identical, for native and small slices" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);

    // 3 MiB + 17 bytes of non-repeating content; .bin is not compressed.
    const size: usize = 3 * 1024 * 1024 + 17;
    const data = try alloc.alloc(u8, size);
    defer alloc.free(data);
    var prng = std.Random.DefaultPrng.init(0xA3_06E1);
    prng.random().bytes(data);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = data });

    // Odd slice size so slice boundaries never line up with anything.
    fx.loop.engine.slice_bytes = 100_003;
    try fx.loop.run();

    const resp = try testExchange(alloc, io, fx.port, "GET /big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n");
    defer alloc.free(resp);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
    try testing.expect(std.mem.indexOf(u8, resp, "content-length: 3145745\r\n") != null);
    try testing.expectEqual(size, bodyOf(resp).len);
    try testing.expect(std.mem.eql(u8, data, bodyOf(resp)));

    // HEAD: same head, no body, no deferred file.
    const head = try testExchange(alloc, io, fx.port, "HEAD /big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer alloc.free(head);
    try testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 "));
    try testing.expectEqual(@as(usize, 0), bodyOf(head).len);
}

test "http_conn: a stalled reader does not block a second request" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);

    {
        // 256 MiB sparse file: far more than socket buffers hold.
        var f = try fx.tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "small.txt", .data = "hello from window 2" });
    try fx.loop.run();

    // Client 1 asks for the huge file and never reads.
    var stalled = try testConnect(io, fx.port);
    defer stalled.close(io);
    try testSend(io, &stalled, "GET /huge.bin HTTP/1.1\r\nHost: x\r\n\r\n");
    std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};

    // Client 2 is served promptly.
    const t0 = nowMsTest(io);
    const resp = try testExchange(alloc, io, fx.port, "GET /small.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer alloc.free(resp);
    const elapsed = nowMsTest(io) - t0;
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
    try testing.expectEqualStrings("hello from window 2", bodyOf(resp));
    try testing.expect(elapsed < 1000);
}

test "http_conn: deadlines close slow heads and stalled transfers" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    {
        var f = try fx.tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    fx.loop.engine.header_timeout_ms = 150;
    fx.loop.engine.transfer_timeout_ms = 300;
    try fx.loop.run();

    // A head that never completes is closed after the header deadline.
    {
        var s = try testConnect(io, fx.port);
        defer s.close(io);
        try testSend(io, &s, "GET /never-finished HTTP/1.1\r\nHost: x\r\n");
        const t0 = nowMsTest(io);
        const got = try testReadAll(alloc, io, &s);
        defer alloc.free(got);
        const elapsed = nowMsTest(io) - t0;
        try testing.expectEqual(@as(usize, 0), got.len);
        try testing.expect(elapsed >= 100 and elapsed < 3000);
    }

    // A reader that stops reading mid-transfer is closed after the transfer
    // deadline: it receives what was buffered, then EOF, never the whole file.
    {
        var s = try testConnect(io, fx.port);
        defer s.close(io);
        try testSend(io, &s, "GET /huge.bin HTTP/1.1\r\nHost: x\r\n\r\n");
        std.Io.sleep(io, .fromMilliseconds(1000), .awake) catch {};
        const got = try testReadAll(alloc, io, &s);
        defer alloc.free(got);
        try testing.expect(got.len < 256 * 1024 * 1024);
    }

    // Both records are gone.
    var waited: u32 = 0;
    while (fx.loop.engine.connectionCount() != 0 and waited < 100) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(@as(usize, 0), fx.loop.engine.connectionCount());
}

test "http_conn: bad, oversized and body-carrying requests" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.loop.run();

    {
        const r = try testExchange(alloc, io, fx.port, "BAD REQUEST\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 400 "));
    }
    {
        var big: [max_head_bytes + 100]u8 = undefined;
        @memset(&big, 'a');
        @memcpy(big[0..20], "GET / HTTP/1.1\r\nX-A:");
        const r = try testExchange(alloc, io, fx.port, &big);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 431 "));
    }
    {
        const r = try testExchange(alloc, io, fx.port, "POST /x HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 413 "));
    }
    {
        // Chunked body to an unknown route: body is read, then 404.
        const r = try testExchange(alloc, io, fx.port, "POST /nothing HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n");
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
    {
        // Head split across writes.
        var s = try testConnect(io, fx.port);
        defer s.close(io);
        try testSend(io, &s, "GET /miss");
        std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
        try testSend(io, &s, "ing HTTP/1.1\r\nHo");
        std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};
        try testSend(io, &s, "st: x\r\n\r\n");
        const r = try testReadAll(alloc, io, &s);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 404 "));
    }
}

const GrantRoute = struct {
    fg: *files_mod.FileGrants,

    fn handle(ctx: ?*anyopaque, req: *server_mod.Request, res: *server_mod.Response, next: *const server_mod.Next) anyerror!void {
        const self: *GrantRoute = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.startsWith(u8, req.path, files_mod.FilePathPrefix)) return next.run();
        return self.fg.handleRequest(req, res, req.path[files_mod.FilePathPrefix.len..], "http://localhost:1", false);
    }
};

fn headerValue(resp: []const u8, name: []const u8) ?[]const u8 {
    const end = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse resp.len;
    var lines = std.mem.splitSequence(u8, resp[0..end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

test "http_conn: streamed chunked PUT with 100-continue saves during a stalled transfer; worker exits when idle" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = "old" });
    {
        var f = try tmp.dir.createFile(io, "huge.bin", .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, 256 * 1024 * 1024);
    }
    const doc_path = try std.fs.path.join(alloc, &.{ root, "doc.bin" });
    defer alloc.free(doc_path);
    const huge_path = try std.fs.path.join(alloc, &.{ root, "huge.bin" });
    defer alloc.free(huge_path);

    const fg = try files_mod.FileGrants.init(alloc, io);
    defer fg.deinit();
    const doc_tok = try fg.grant(doc_path, .{ .read = true, .write = true });
    const huge_tok = try fg.grant(huge_path, .{ .read = true, .write = false });

    const srv = try HTTPServer.init(alloc, io, 0, "http://localhost:0", .{ .disk = root }, null, null);
    defer srv.deinit();
    var route: GrantRoute = .{ .fg = fg };
    try srv.use(&route, GrantRoute.handle);
    const loop = try TestLoop.start(alloc, io, srv);
    defer loop.stopAndDestroy();
    loop.engine.worker.idle_exit_ms = 150;
    try loop.run();
    const port = srv.port;

    // A reader that never reads holds a 256 MiB grant transfer open.
    var stalled = try testConnect(io, port);
    defer stalled.close(io);
    {
        const req = try std.fmt.allocPrint(alloc, "GET /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{huge_tok});
        defer alloc.free(req);
        try testSend(io, &stalled, req);
    }

    // Current ETag.
    const etag = blk: {
        const req = try std.fmt.allocPrint(alloc, "HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{doc_tok});
        defer alloc.free(req);
        const r = try testExchange(alloc, io, port, req);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 "));
        break :blk try alloc.dupe(u8, headerValue(r, "ETag").?);
    };
    defer alloc.free(etag);

    // 6 MiB in 64 KiB chunks: never buffered whole by the daemon.
    const chunk_len: usize = 64 * 1024;
    const chunks: usize = 96;
    var expected = try alloc.alloc(u8, chunk_len * chunks);
    defer alloc.free(expected);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(expected);

    var s = try testConnect(io, port);
    defer s.close(io);
    {
        const head = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nIf-Match: {s}\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n", .{ doc_tok, etag });
        defer alloc.free(head);
        try testSend(io, &s, head);
        var i: usize = 0;
        while (i < chunks) : (i += 1) {
            var size_line: [16]u8 = undefined;
            try testSend(io, &s, try std.fmt.bufPrint(&size_line, "{x}\r\n", .{chunk_len}));
            try testSend(io, &s, expected[i * chunk_len .. (i + 1) * chunk_len]);
            try testSend(io, &s, "\r\n");
        }
        try testSend(io, &s, "0\r\n\r\n");
    }
    const resp = try testReadAll(alloc, io, &s);
    defer alloc.free(resp);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 "));
    const disk = try tmp.dir.readFileAlloc(io, "doc.bin", alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(disk);
    try testing.expect(std.mem.eql(u8, expected, disk));

    // A counted PUT leaves the connection usable for the next request.
    {
        var k = try testConnect(io, port);
        defer k.close(io);
        var kbuf: [4096]u8 = undefined;
        var kreader = k.reader(io, &kbuf);
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nX-Aerogel-Force: 1\r\nContent-Length: {d}\r\n\r\n{s}HEAD /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{ doc_tok, chunk_len, expected[0..chunk_len], doc_tok });
        defer alloc.free(req);
        try testSend(io, &k, req);
        const put = try testReadResponse(alloc, &kreader.interface, false);
        defer alloc.free(put);
        try testing.expect(std.mem.startsWith(u8, put, "HTTP/1.1 200 "));
        const next = try testReadResponse(alloc, &kreader.interface, true);
        defer alloc.free(next);
        try testing.expect(std.mem.startsWith(u8, next, "HTTP/1.1 200 "));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = expected });

    // The save used the worker, which exits once idle; only ever one thread.
    try testing.expectEqual(@as(u32, 1), loop.engine.worker.starts);
    var waited: u32 = 0;
    while (loop.engine.worker.isRunning() and waited < 200) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!loop.engine.worker.isRunning());

    // A stale If-Match is refused with 412 before the body is read.
    {
        const req = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nHost: x\r\nIf-Match: {s}\r\nContent-Length: 5\r\n\r\nhello", .{ doc_tok, etag });
        defer alloc.free(req);
        const r = try testExchange(alloc, io, port, req);
        defer alloc.free(r);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 412 "));
    }
    // No temp files left behind.
    var it = tmp.dir.iterate();
    while (try it.next(io)) |e| try testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
}

/// Read exactly one response (head plus content-length bytes) from a
/// connection that stays open. `carry` holds bytes read past it.
fn testReadResponse(alloc: std.mem.Allocator, r: *std.Io.Reader, head_request: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        try out.appendSlice(alloc, line);
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \r\n"), 10);
        }
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    if (!head_request) try r.appendExact(alloc, &out, length);
    return out.toOwnedSlice(alloc);
}

fn expectEof(r: *std.Io.Reader) !void {
    try testing.expectError(error.EndOfStream, r.takeByte());
}

fn waitForConnections(io: std.Io, engine: *const Engine, want: usize) !void {
    var waited: u32 = 0;
    while (engine.connectionCount() != want and waited < 300) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(want, engine.connectionCount());
}

test "http_conn: keep-alive serves several requests, pipelined ones too, until close" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "second" });
    try fx.loop.run();

    var s = try testConnect(io, fx.port);
    defer s.close(io);
    var rbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    const r = &reader.interface;

    // One after another, with a HEAD in between.
    for ([_][]const u8{ "GET /a.txt", "HEAD /a.txt", "GET /b.txt" }) |line| {
        var req: [128]u8 = undefined;
        try testSend(io, &s, try std.fmt.bufPrint(&req, "{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{line}));
        const resp = try testReadResponse(alloc, r, std.mem.startsWith(u8, line, "HEAD"));
        defer alloc.free(resp);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
        try testing.expect(std.mem.indexOf(u8, resp, "connection: close") == null);
    }

    // Three requests in one write, the first with a body; the last one closes.
    try testSend(io, &s, "GET /a.txt HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nbody" ++
        "GET /b.txt HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET /a.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    for ([_][]const u8{ "first", "second", "first" }) |want| {
        const resp = try testReadResponse(alloc, r, false);
        defer alloc.free(resp);
        try testing.expectEqualStrings(want, bodyOf(resp));
    }
    try expectEof(r);
    try waitForConnections(io, &fx.loop.engine, 0);
}

test "http_conn: HTTP/1.0, errors, chunked bodies and idleness end the connection" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    fx.loop.engine.idle_timeout_ms = 200;
    try fx.loop.run();

    // testReadAll returns only at EOF, so each of these proves a close.
    for ([_][]const u8{
        "GET /a.txt HTTP/1.0\r\nHost: x\r\n\r\n",
        "GET /missing HTTP/1.1\r\nHost: x\r\n\r\nGET /a.txt HTTP/1.1\r\n\r\n",
        "GET /a.txt HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    }) |req| {
        const t0 = nowMsTest(io);
        const got = try testExchange(alloc, io, fx.port, req);
        defer alloc.free(got);
        try testing.expect(std.mem.indexOf(u8, got, "connection: close\r\n") != null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "HTTP/1."));
        try testing.expect(nowMsTest(io) - t0 < 150);
    }

    // Kept alive, then dropped once idle.
    const t0 = nowMsTest(io);
    const got = try testExchange(alloc, io, fx.port, "GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n");
    defer alloc.free(got);
    try testing.expectEqualStrings("first", bodyOf(got));
    const elapsed = nowMsTest(io) - t0;
    try testing.expect(elapsed >= 150 and elapsed < 3000);
}

test "http_conn: at the cap the longest-idle connection makes room" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first" });
    fx.loop.engine.connection_limit = 2;
    try fx.loop.run();

    const request = "GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n";
    var old = try testConnect(io, fx.port);
    defer old.close(io);
    var old_buf: [1024]u8 = undefined;
    var old_reader = old.reader(io, &old_buf);
    try testSend(io, &old, request);
    alloc.free(try testReadResponse(alloc, &old_reader.interface, false));
    std.Io.sleep(io, .fromMilliseconds(30), .awake) catch {};

    var newer = try testConnect(io, fx.port);
    defer newer.close(io);
    var newer_buf: [1024]u8 = undefined;
    var newer_reader = newer.reader(io, &newer_buf);
    try testSend(io, &newer, request);
    alloc.free(try testReadResponse(alloc, &newer_reader.interface, false));
    try waitForConnections(io, &fx.loop.engine, 2);

    const third = try testExchange(alloc, io, fx.port, "GET /a.txt HTTP/1.1\r\nConnection: close\r\n\r\n");
    defer alloc.free(third);
    try testing.expectEqualStrings("first", bodyOf(third));
    try expectEof(&old_reader.interface);
    // The newer one survived.
    try testSend(io, &newer, request);
    alloc.free(try testReadResponse(alloc, &newer_reader.interface, false));
}

test "http_conn: first-time gzip runs on the worker, and twice at once is safe" {
    const alloc = testing.allocator;
    const io = testing.io;
    var fx = try StaticFixture.init(alloc, io);
    defer fx.deinit(alloc);
    var text_buf: [80_000]u8 = undefined;
    for (&text_buf, 0..) |*b, i| b.* = "compress me please. "[i % 20];
    const text: []const u8 = &text_buf;
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "a.js", .data = text });
    const page = try std.mem.concat(alloc, u8, &.{ "<html><head></head><body>", text, "</body></html>" });
    defer alloc.free(page);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "page.html", .data = page });
    try fx.srv.setHtmlInjection("<script>injected()</script>");
    try fx.loop.run();

    const request = "GET /a.js HTTP/1.1\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n";
    var one = try testConnect(io, fx.port);
    defer one.close(io);
    var two = try testConnect(io, fx.port);
    defer two.close(io);
    try testSend(io, &one, request);
    try testSend(io, &two, request);
    for ([_]*std.Io.net.Stream{ &one, &two }) |s| {
        const resp = try testReadAll(alloc, io, s);
        defer alloc.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "content-encoding: gzip\r\n") != null or std.mem.indexOf(u8, resp, "Content-Encoding: gzip\r\n") != null);
        const plain = try compress_mod.decompressGzip(alloc, bodyOf(resp));
        defer alloc.free(plain);
        try testing.expectEqualStrings(text, plain);
    }
    try testing.expect(fx.loop.engine.worker.starts >= 1);

    const html = try testExchange(alloc, io, fx.port, "GET /page.html HTTP/1.1\r\nConnection: close\r\nAccept-Encoding: gzip\r\n\r\n");
    defer alloc.free(html);
    const plain = try compress_mod.decompressGzip(alloc, bodyOf(html));
    defer alloc.free(plain);
    try testing.expect(std.mem.startsWith(u8, plain, "<html><head><script>injected()</script></head>"));
}

test "http_conn: a client vanishing mid-upload leaves the file alone and no temp file" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.bin", .data = "original" });
    const doc_path = try std.fs.path.join(alloc, &.{ root, "doc.bin" });
    defer alloc.free(doc_path);
    const fg = try files_mod.FileGrants.init(alloc, io);
    defer fg.deinit();
    const token = try fg.grant(doc_path, .{ .read = true, .write = true });
    const srv = try HTTPServer.init(alloc, io, 0, "http://localhost:0", .{ .disk = root }, null, null);
    defer srv.deinit();
    var route: GrantRoute = .{ .fg = fg };
    try srv.use(&route, GrantRoute.handle);
    const loop = try TestLoop.start(alloc, io, srv);
    defer loop.stopAndDestroy();
    try loop.run();

    const chunk = try alloc.alloc(u8, 3 * write_chunk_bytes + 5);
    defer alloc.free(chunk);
    @memset(chunk, 'x');
    var round: usize = 0;
    while (round < 20) : (round += 1) {
        var s = try testConnect(io, srv.port);
        defer s.close(io);
        const head = try std.fmt.allocPrint(alloc, "PUT /_aerogel/file/{s} HTTP/1.1\r\nX-Aerogel-Force: 1\r\nContent-Length: 10000000\r\n\r\n", .{token});
        defer alloc.free(head);
        try testSend(io, &s, head);
        // Sometimes leave at once, sometimes after several chunks.
        if (round % 2 == 0) try testSend(io, &s, chunk);
    }
    try waitForConnections(io, &loop.engine, 0);
    var it = tmp.dir.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |_| entries += 1;
    try testing.expectEqual(@as(usize, 1), entries);
    const disk = try tmp.dir.readFileAlloc(io, "doc.bin", alloc, .limited(64));
    defer alloc.free(disk);
    try testing.expectEqualStrings("original", disk);
}

test "http_conn: framing checks on top of std's head parser" {
    const chunked_and_length = "POST /x HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expectError(error.HttpHeadersInvalid, parseHead(chunked_and_length));
    try std.testing.expectError(error.HttpTransferEncodingUnsupported, parseHead("POST /x HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try std.testing.expectError(error.HttpHeadersInvalid, parseHead("POST /x HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"));
    try std.testing.expectEqual(@as(?usize, null), headLength("GET / HTTP/1.1\r\n"));
    try std.testing.expectEqual(@as(?usize, 18), headLength("GET / HTTP/1.1\r\n\r\nGET"));
}

test "http_conn: chunked body across arbitrary splits" {
    const wire = "3;ext=1\r\nabc\r\nA\r\n0123456789\r\n0\r\n\r\n";
    for (1..wire.len) |step| {
        var body: ChunkedBody = .{};
        var got: [13]u8 = undefined;
        var len: usize = 0;
        var start: usize = 0;
        while (start < wire.len and !body.done) : (start += step) {
            var rest: []const u8 = wire[start..@min(start + step, wire.len)];
            while (rest.len > 0 and !body.done) {
                const out = try body.next(rest);
                @memcpy(got[len..][0..out.data.len], out.data);
                len += out.data.len;
                rest = rest[out.consumed..];
            }
        }
        try std.testing.expect(body.done);
        try std.testing.expectEqualStrings("abc0123456789", got[0..len]);
    }
    for ([_][]const u8{ "zz\r\n", "\r\n", "1\r\nab", "ffffffffffffffffff\r\n" }) |bad| {
        var body: ChunkedBody = .{};
        var rest = bad;
        const result = while (rest.len > 0) {
            const out = body.next(rest) catch |err| break err;
            rest = rest[out.consumed..];
        } else {};
        try std.testing.expectError(error.BadChunk, result);
    }
}
