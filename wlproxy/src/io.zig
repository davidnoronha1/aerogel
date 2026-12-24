//! Linux poll loop, Unix socket management, SCM_RIGHTS forwarding, and bounded
//! back-pressured queues for md-layer-proxy.

const std = @import("std");
const linux = std.os.linux;
const Recording = @import("recording").Recording;
const config_mod = @import("config.zig");
const message = @import("layer").message;
const translator_mod = @import("translator.zig");

const max_queue_bytes: usize = 1024 * 1024;
const max_queue_fds: usize = 256;
const max_recv_fds: usize = 64;
const max_send_fds: usize = 128; // well below Linux SCM_MAX_FD (253)
const recv_buf_size: usize = 64 * 1024;
const max_un_path: usize = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;

fn cmsgAlign(n: usize) usize {
    return std.mem.alignForward(usize, n, linux.cmsg_align);
}

const cmsg_data_off = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);

fn cmsgSpace(data_len: usize) usize {
    return cmsg_data_off + cmsgAlign(data_len);
}

fn closeFds(fds: []const linux.fd_t) void {
    for (fds) |fd| _ = linux.close(fd);
}

fn monotonicMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const sec: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
    const nsec: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
    return sec * 1000 + nsec / 1_000_000;
}

pub fn writeAllFd(fd: linux.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data[off..].ptr, data.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => continue,
            else => return,
        }
    }
}

var log_timestamps: bool = false;
var log_start_ms: u64 = 0;

pub fn logStderr(msg: []const u8) void {
    if (log_timestamps) {
        var prefix_buf: [48]u8 = undefined;
        const now = monotonicMs();
        const rel = if (now >= log_start_ms) now - log_start_ms else 0;
        const prefix = std.fmt.bufPrint(&prefix_buf, "md-layer-proxy: [+{d}ms] ", .{rel}) catch "md-layer-proxy: ";
        writeAllFd(2, prefix);
    } else {
        writeAllFd(2, "md-layer-proxy: ");
    }
    writeAllFd(2, msg);
    writeAllFd(2, "\n");
}

pub fn logStderrFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    logStderr(s);
}

fn makeSockaddrUn(path: []const u8) !struct { addr: linux.sockaddr.un, len: linux.socklen_t } {
    if (path.len == 0 or path.len >= max_un_path) return error.PathTooLong;
    var addr: linux.sockaddr.un = .{
        .family = linux.AF.UNIX,
        .path = @splat(0),
    };
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    return .{ .addr = addr, .len = len };
}

fn setUmask(mask: u32) u32 {
    return @intCast(linux.syscall1(.umask, mask));
}

pub const ListenSocket = struct {
    listen_fd: linux.fd_t,
    lock_fd: linux.fd_t,
    name_buf: [64]u8,
    name_len: usize,
    sock_path_buf: [max_un_path]u8,
    lock_path_buf: [max_un_path]u8,

    pub fn displayName(self: *const ListenSocket) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn cleanupFiles(self: *const ListenSocket) void {
        _ = linux.unlink(@ptrCast(&self.sock_path_buf));
        _ = linux.unlink(@ptrCast(&self.lock_path_buf));
    }

    pub fn close(self: *const ListenSocket) void {
        _ = linux.close(self.listen_fd);
        _ = linux.close(self.lock_fd);
    }
};

/// Create a listening Unix socket `wayland-md-N` (mode 0600) in `runtime_dir`,
/// protected by an exclusive flock on `wayland-md-N.lock`.
pub fn createListenSocket(runtime_dir: []const u8) !ListenSocket {
    var n: u32 = 0;
    while (n < 1024) : (n += 1) {
        var res = ListenSocket{
            .listen_fd = -1,
            .lock_fd = -1,
            .name_buf = @splat(0),
            .name_len = 0,
            .sock_path_buf = @splat(0),
            .lock_path_buf = @splat(0),
        };

        const name = std.fmt.bufPrint(&res.name_buf, "wayland-md-{d}", .{n}) catch return error.NameTooLong;
        res.name_len = name.len;

        const sock_path = std.fmt.bufPrintSentinel(&res.sock_path_buf, "{s}/{s}", .{ runtime_dir, name }, 0) catch return error.PathTooLong;

        const lock_path = std.fmt.bufPrintSentinel(&res.lock_path_buf, "{s}/{s}.lock", .{ runtime_dir, name }, 0) catch return error.PathTooLong;

        const open_rc = linux.open(lock_path.ptr, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .CLOEXEC = true,
        }, 0o600);
        if (linux.errno(open_rc) != .SUCCESS) continue;
        const lock_fd: linux.fd_t = @intCast(open_rc);

        const flock_rc = linux.flock(lock_fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        if (linux.errno(flock_rc) != .SUCCESS) {
            _ = linux.close(lock_fd);
            continue;
        }

        // We hold the exclusive lock, so any existing socket at this path is stale.
        _ = linux.unlink(sock_path.ptr);

        const sock_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(sock_rc) != .SUCCESS) {
            _ = linux.close(lock_fd);
            return error.SocketFailed;
        }
        const listen_fd: linux.fd_t = @intCast(sock_rc);

        const sa = makeSockaddrUn(sock_path) catch {
            _ = linux.close(listen_fd);
            _ = linux.close(lock_fd);
            return error.PathTooLong;
        };

        // Atomically create the socket inode with 0600 permissions.
        const old_umask = setUmask(0o177);
        const bind_rc = linux.bind(listen_fd, @ptrCast(&sa.addr), sa.len);
        _ = setUmask(old_umask);
        if (linux.errno(bind_rc) != .SUCCESS) {
            _ = linux.close(listen_fd);
            _ = linux.close(lock_fd);
            return error.BindFailed;
        }

        const listen_rc = linux.listen(listen_fd, 64);
        if (linux.errno(listen_rc) != .SUCCESS) {
            _ = linux.unlink(sock_path.ptr);
            _ = linux.close(listen_fd);
            _ = linux.close(lock_fd);
            return error.ListenFailed;
        }

        res.listen_fd = listen_fd;
        res.lock_fd = lock_fd;
        return res;
    }
    return error.NoFreeSocket;
}

fn connectUpstream(path: []const u8) !linux.fd_t {
    const sa = try makeSockaddrUn(path);
    const sock_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(sock_rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(sock_rc);

    const conn_rc = linux.connect(fd, @ptrCast(&sa.addr), sa.len);
    const e = linux.errno(conn_rc);
    if (e != .SUCCESS and e != .INPROGRESS) {
        _ = linux.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

/// Bind the widgets' control socket (datagrams, mode 0600), replacing a stale one.
pub fn createControlSocket(path: []const u8) !linux.fd_t {
    const sa = try makeSockaddrUn(path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    const old_umask = setUmask(0o177);
    defer _ = setUmask(old_umask);
    switch (linux.errno(linux.bind(fd, @ptrCast(&sa.addr), sa.len))) {
        .SUCCESS => return fd,
        .ADDRINUSE => {
            // Recover from crashes without stealing another proxy's socket or
            // removing unrelated files at a misconfigured path.
            const name: [*:0]const u8 = @ptrCast(&sa.addr.path);
            var stat: linux.Statx = undefined;
            if (linux.errno(linux.statx(linux.AT.FDCWD, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &stat)) != .SUCCESS or
                !stat.mask.TYPE or !linux.S.ISSOCK(stat.mode) or
                linux.errno(linux.connect(fd, @ptrCast(&sa.addr), sa.len)) != .CONNREFUSED)
                return error.AddressInUse;
            if (linux.errno(linux.unlink(name)) != .SUCCESS or
                linux.errno(linux.bind(fd, @ptrCast(&sa.addr), sa.len)) != .SUCCESS) return error.BindFailed;
            return fd;
        },
        else => return error.BindFailed,
    }
}

pub fn closeControlSocket(fd: linux.fd_t, path: []const u8) void {
    defer _ = linux.close(fd);
    const sa = makeSockaddrUn(path) catch unreachable;
    _ = linux.unlink(@ptrCast(&sa.addr.path));
}

/// A contiguous FIFO: consumed items are reclaimed once at least `compact_at` of them make up
/// half of the buffer.
fn Queue(comptime T: type, comptime compact_at: usize) type {
    return struct {
        buf: std.ArrayList(T) = .empty,
        head: usize = 0,

        const Self = @This();

        fn len(self: *const Self) usize {
            return self.buf.items.len - self.head;
        }

        fn slice(self: *const Self) []const T {
            return self.buf.items[self.head..];
        }

        fn consume(self: *Self, n: usize) void {
            self.head += n;
            if (self.head == self.buf.items.len) {
                self.buf.clearRetainingCapacity();
                self.head = 0;
            } else if (self.head >= compact_at and self.head * 2 >= self.buf.items.len) {
                self.buf.replaceRangeAssumeCapacity(0, self.head, &.{});
                self.head = 0;
            }
        }
    };
}

const ByteQueue = Queue(u8, 4096);
const FdQueue = Queue(linux.fd_t, 64);

pub const RecvResult = union(enum) {
    data: struct { nbytes: usize, nfds: usize },
    would_block,
    eof,
    truncated,
    err: linux.E,
};

/// Receive bytes and up to `fds_out.len` SCM_RIGHTS file descriptors.
/// On MSG_CTRUNC, any descriptors that did arrive are closed before returning `.truncated`.
pub fn recvWithFds(fd: linux.fd_t, bytes_out: []u8, fds_out: []linux.fd_t) RecvResult {
    var ctrl: [cmsgSpace(max_recv_fds * @sizeOf(linux.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec{.{
        .base = bytes_out.ptr,
        .len = bytes_out.len,
    }};
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &ctrl,
        .controllen = ctrl.len,
        .flags = 0,
    };

    while (true) {
        const rc = linux.recvmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            .SUCCESS => {
                var nfds: usize = 0;
                const trunc = (msg.flags & linux.MSG.CTRUNC) != 0;

                // Parse any control messages (and close FDs on truncation or overflow).
                var off: usize = 0;
                while (off + @sizeOf(linux.cmsghdr) <= msg.controllen) {
                    const hdr_ptr: *const linux.cmsghdr = @ptrCast(@alignCast(&ctrl[off]));
                    if (hdr_ptr.len < @sizeOf(linux.cmsghdr)) break;
                    if (off + hdr_ptr.len > msg.controllen) break;

                    if (hdr_ptr.level == linux.SOL.SOCKET and hdr_ptr.type == linux.SCM.RIGHTS) {
                        const data_off = off + cmsg_data_off;
                        const data_len = hdr_ptr.len - cmsg_data_off;
                        const count = data_len / @sizeOf(linux.fd_t);
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            const f = std.mem.bytesToValue(linux.fd_t, ctrl[data_off + i * @sizeOf(linux.fd_t) ..]);
                            if (trunc or nfds >= fds_out.len) {
                                _ = linux.close(f);
                            } else {
                                fds_out[nfds] = f;
                                nfds += 1;
                            }
                        }
                    }

                    const step = cmsgAlign(hdr_ptr.len);
                    if (step == 0) break;
                    off += step;
                }

                if (trunc) {
                    closeFds(fds_out[0..nfds]);
                    return .truncated;
                }
                if (rc == 0) {
                    closeFds(fds_out[0..nfds]);
                    return .eof;
                }
                return .{ .data = .{ .nbytes = rc, .nfds = nfds } };
            },
            else => |e| return .{ .err = e },
        }
    }
}

pub const SendResult = union(enum) {
    sent: struct { nbytes: usize, nfds: usize },
    would_block,
    err: linux.E,
};

/// Send bytes (and optionally SCM_RIGHTS FDs attached to the first byte).
/// Requires `bytes.len > 0`.
pub fn sendWithFds(fd: linux.fd_t, bytes: []const u8, fds: []const linux.fd_t) SendResult {
    std.debug.assert(bytes.len > 0);
    var ctrl: [cmsgSpace(max_send_fds * @sizeOf(linux.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    var iov = [_]std.posix.iovec_const{.{
        .base = bytes.ptr,
        .len = bytes.len,
    }};

    const send_nfds = @min(fds.len, max_send_fds);
    var msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };

    if (send_nfds > 0) {
        const data_len = send_nfds * @sizeOf(linux.fd_t);
        const hdr_ptr: *linux.cmsghdr = @ptrCast(@alignCast(&ctrl[0]));
        hdr_ptr.* = .{
            .len = cmsg_data_off + data_len,
            .level = linux.SOL.SOCKET,
            .type = linux.SCM.RIGHTS,
        };
        @memcpy(ctrl[cmsg_data_off..][0..data_len], std.mem.sliceAsBytes(fds[0..send_nfds]));
        msg.control = &ctrl;
        msg.controllen = cmsgSpace(data_len);
    }

    while (true) {
        const rc = linux.sendmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            .SUCCESS => {
                if (rc == 0) return .would_block;
                return .{ .sent = .{ .nbytes = rc, .nfds = send_nfds } };
            },
            else => |e| return .{ .err = e },
        }
    }
}

fn translatorLog(ctx: ?*anyopaque, msg: []const u8) void {
    const conn_id: *const u32 = @ptrCast(@alignCast(ctx.?));
    logStderrFmt("[c{d}] {s}", .{ conn_id.*, msg });
}

const Client = struct {
    id: u32,
    client_fd: linux.fd_t,
    upstream_fd: linux.fd_t,
    translator: translator_mod.Translator,
    c2s_out: ByteQueue = .{},
    c2s_fds: FdQueue = .{},
    s2c_out: ByteQueue = .{},
    s2c_fds: FdQueue = .{},
    client_eof: bool = false,
    upstream_eof: bool = false,
    upstream_shut: bool = false,
    client_shut: bool = false,
    dead: bool = false,
    recording: Recording = .{},

    fn deinit(self: *Client, alloc: std.mem.Allocator) void {
        _ = linux.close(self.client_fd);
        _ = linux.close(self.upstream_fd);
        self.recording.close();
        self.c2s_out.buf.deinit(alloc);
        closeFds(self.c2s_fds.slice());
        self.c2s_fds.buf.deinit(alloc);
        self.s2c_out.buf.deinit(alloc);
        closeFds(self.s2c_fds.slice());
        self.s2c_fds.buf.deinit(alloc);
        self.translator.deinit();
        alloc.destroy(self);
    }

    fn flushDirection(
        fd: linux.fd_t,
        bytes: *ByteQueue,
        fds: *FdQueue,
        log_enabled: bool,
        conn_id: u32,
        dir: []const u8,
    ) bool {
        while (bytes.len() > 0) {
            switch (sendWithFds(fd, bytes.slice(), fds.slice())) {
                .sent => |s| {
                    bytes.consume(s.nbytes);
                    closeFds(fds.slice()[0..s.nfds]);
                    fds.consume(s.nfds);
                },
                .would_block => return true,
                .err => |e| {
                    if (log_enabled) logStderrFmt("[c{d}] {s} send error: {s}", .{ conn_id, dir, @tagName(e) });
                    return false;
                },
            }
        }
        return true;
    }
};

/// Handle one control message. Returns the reply, if the message asks for one.
fn control(arena: std.mem.Allocator, text: []const u8, truncated: bool, can_reply: bool, opts: ProxyOptions, clients: []const *Client) error{OutOfMemory}!?[]const u8 {
    var id: ?u32 = null;
    run(arena, text, truncated, can_reply, opts, clients, &id) catch |err| {
        if (opts.log) logStderrFmt("control message refused: {t}", .{err});
        // Without an id, only a message that couldn't be read gets an answer.
        return try message.failure(arena, id, @errorName(err), "md-layer-proxy refused the message");
    };
    return if (id) |i| try message.result(arena, i, message.Empty{}) else null;
}

fn run(arena: std.mem.Allocator, text: []const u8, truncated: bool, can_reply: bool, opts: ProxyOptions, clients: []const *Client, id: *?u32) !void {
    if (truncated) return error.MessageTooLarge;
    const request = try std.json.parseFromSliceLeaky(config_mod.Request, arena, text, .{});
    id.* = request.id;
    switch (try config_mod.Command.parse(arena, request)) {
        .register => |r| try opts.config.register(r, can_reply and request.id != null),
        .unregister => |u| opts.config.unregister(u.window),
        .resize => |r| {
            _ = try r.surface.area();
            // Flushed with the rest of each client's requests.
            for (clients) |c| {
                if (c.c2s_out.len() >= max_queue_bytes) continue;
                c.translator.resize(r, &c.c2s_out.buf) catch {
                    c.dead = true;
                };
            }
        },
    }
}

var stop_requested: bool = false;

fn handleSigTerm(_: linux.SIG) callconv(.c) void {
    stop_requested = true;
}

pub const ProxyOptions = struct {
    listen: *const ListenSocket,
    upstream_path: []const u8,
    config: *config_mod.Config,
    control_fd: linux.fd_t,
    pidfd: linux.fd_t, // -1 if unavailable
    cmd_pid: linux.pid_t,
    log: bool,
    record_dir: ?[]const u8,
};

pub fn runProxy(alloc: std.mem.Allocator, opts: ProxyOptions) void {
    // Ignore SIGPIPE so broken clients never kill the proxy.
    const ign_sa = linux.Sigaction{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &ign_sa, null);

    const term_sa = linux.Sigaction{
        .handler = .{ .handler = handleSigTerm },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.TERM, &term_sa, null);

    defer opts.listen.cleanupFiles();
    defer opts.listen.close();
    defer if (opts.pidfd >= 0) {
        _ = linux.close(opts.pidfd);
    };

    const control_fd = opts.control_fd;
    defer if (control_fd >= 0) closeControlSocket(control_fd, opts.config.controlPath().?);

    var clients: std.ArrayList(*Client) = .empty;
    defer {
        for (clients.items) |c| c.deinit(alloc);
        clients.deinit(alloc);
    }

    var pfds: std.ArrayList(linux.pollfd) = .empty;
    defer pfds.deinit(alloc);

    var recv_buf: [recv_buf_size]u8 = undefined;
    var fd_buf: [max_recv_fds]linux.fd_t = undefined;

    var cmd_alive = true;
    var next_conn_id: u32 = 0;

    if (opts.log) {
        log_start_ms = monotonicMs();
        log_timestamps = true;
        logStderrFmt("listening on {s} -> {s} (cmd pid {d}, {d} rules)", .{
            opts.listen.displayName(),
            opts.upstream_path,
            opts.cmd_pid,
            opts.config.rules.len,
        });
    }

    while (true) {
        if (stop_requested) break;

        if (cmd_alive and opts.pidfd < 0) {
            const rc = linux.kill(opts.cmd_pid, @fromBackingInt(@intCast(0)));
            if (linux.errno(rc) == .SRCH) {
                cmd_alive = false;
                if (opts.log) logStderr("command exited");
            }
        }

        if (!cmd_alive and clients.items.len == 0) break;

        // Compute poll timeout from active holds (and fallback cmd_pid poll).
        const now_ms = monotonicMs();
        var timeout_ms: i32 = if (cmd_alive and opts.pidfd < 0) 500 else -1;
        for (clients.items) |c| {
            if (c.translator.holdRemainingMs(now_ms)) |rem| {
                const rem_i32: i32 = if (rem > std.math.maxInt(i32)) std.math.maxInt(i32) else @intCast(rem);
                if (timeout_ms < 0 or rem_i32 < timeout_ms) timeout_ms = rem_i32;
            }
        }

        pfds.clearRetainingCapacity();

        // Slot 0: listening socket (keep accepting until command exits or stopped).
        const listen_idx: ?usize = if (cmd_alive) idx: {
            const i = pfds.items.len;
            pfds.append(alloc, .{ .fd = opts.listen.listen_fd, .events = linux.POLL.IN, .revents = 0 }) catch break;
            break :idx i;
        } else null;

        // Slot 1: pidfd (if available and command still alive).
        const pidfd_idx: ?usize = if (cmd_alive and opts.pidfd >= 0) idx: {
            const i = pfds.items.len;
            pfds.append(alloc, .{ .fd = opts.pidfd, .events = linux.POLL.IN, .revents = 0 }) catch break;
            break :idx i;
        } else null;

        const control_idx: ?usize = if (control_fd >= 0) idx: {
            const i = pfds.items.len;
            pfds.append(alloc, .{ .fd = control_fd, .events = linux.POLL.IN, .revents = 0 }) catch break;
            break :idx i;
        } else null;

        // Per-client slots (2 per client: client_fd, upstream_fd).
        const clients_base = pfds.items.len;
        var ok_pfds = true;
        for (clients.items) |c| {
            var ce: i16 = 0;
            const c_can_read = !c.client_eof and
                c.c2s_out.len() < max_queue_bytes and
                c.c2s_fds.len() + max_recv_fds <= max_queue_fds and
                c.translator.hold_buf.items.len < max_queue_bytes;
            if (c_can_read) ce |= linux.POLL.IN;
            if (c.s2c_out.len() > 0) ce |= linux.POLL.OUT;

            var ue: i16 = 0;
            const u_can_read = !c.upstream_eof and
                c.s2c_out.len() < max_queue_bytes and
                c.s2c_fds.len() + max_recv_fds <= max_queue_fds;
            if (u_can_read) ue |= linux.POLL.IN;
            if (c.c2s_out.len() > 0) ue |= linux.POLL.OUT;

            pfds.append(alloc, .{ .fd = c.client_fd, .events = ce, .revents = 0 }) catch {
                ok_pfds = false;
                break;
            };
            pfds.append(alloc, .{ .fd = c.upstream_fd, .events = ue, .revents = 0 }) catch {
                ok_pfds = false;
                break;
            };
        }
        if (!ok_pfds) break;

        const poll_rc = linux.poll(pfds.items.ptr, pfds.items.len, timeout_ms);
        const poll_e = linux.errno(poll_rc);
        if (poll_e == .INTR) continue;
        if (poll_e != .SUCCESS) break;

        const after_ms = monotonicMs();

        // Check command exit.
        if (pidfd_idx) |i| {
            if ((pfds.items[i].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) {
                cmd_alive = false;
                if (opts.log) logStderr("command exited");
            }
        }

        if (control_idx) |i| {
            if ((pfds.items[i].revents & linux.POLL.IN) != 0) {
                var datagram: [config_mod.max_datagram]u8 = undefined;
                for (0..64) |_| {
                    var addr: linux.sockaddr.un = undefined;
                    var len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
                    const rc = linux.recvfrom(control_fd, &datagram, datagram.len, linux.MSG.TRUNC, @ptrCast(&addr), &len);
                    if (linux.errno(rc) != .SUCCESS) break;
                    const can_reply = len > @offsetOf(linux.sockaddr.un, "path") and len <= @sizeOf(linux.sockaddr.un);
                    var arena = std.heap.ArenaAllocator.init(alloc);
                    defer arena.deinit();
                    const reply = control(arena.allocator(), datagram[0..@min(rc, datagram.len)], rc > datagram.len, can_reply, opts, clients.items) catch break orelse continue;
                    if (can_reply) _ = linux.sendto(control_fd, reply.ptr, reply.len, 0, @ptrCast(&addr), len);
                }
            }
        }

        // Service existing clients.
        for (clients.items, 0..) |c, ci| {
            const c_rev = pfds.items[clients_base + ci * 2].revents;
            const u_rev = pfds.items[clients_base + ci * 2 + 1].revents;

            // Expire timed-out holds even if no new data arrived.
            if (c.translator.holdRemainingMs(after_ms)) |rem| {
                if (rem == 0) {
                    c.translator.expireHold(after_ms, &c.c2s_out.buf, &c.s2c_out.buf) catch |err| {
                        if (opts.log) logStderrFmt("[c{d}] hold expire error: {s}", .{ c.id, @errorName(err) });
                        c.dead = true;
                        continue;
                    };
                }
            }

            // Client -> proxy -> upstream
            if ((c_rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0 and !c.client_eof) {
                while (!c.dead and !c.client_eof and
                    c.c2s_out.len() < max_queue_bytes and
                    c.c2s_fds.len() + max_recv_fds <= max_queue_fds and
                    c.translator.hold_buf.items.len < max_queue_bytes)
                {
                    switch (recvWithFds(c.client_fd, &recv_buf, &fd_buf)) {
                        .data => |d| {
                            if (c.recording.client_to_server >= 0) writeAllFd(c.recording.client_to_server, recv_buf[0..d.nbytes]);
                            if (d.nfds > 0) {
                                if (opts.config.hasKeys()) {
                                    for (fd_buf[0..d.nfds]) |f| c.translator.keyer.offerFd(f);
                                }
                                c.c2s_fds.buf.appendSlice(alloc, fd_buf[0..d.nfds]) catch {
                                    closeFds(fd_buf[0..d.nfds]);
                                    c.dead = true;
                                    break;
                                };
                            }
                            c.translator.feedClient(recv_buf[0..d.nbytes], after_ms, &c.c2s_out.buf, &c.s2c_out.buf) catch |err| {
                                if (opts.log) logStderrFmt("[c{d}] c2s translate error: {s}", .{ c.id, @errorName(err) });
                                c.dead = true;
                                break;
                            };
                        },
                        .would_block => break,
                        .eof => {
                            c.client_eof = true;
                            c.translator.expireHold(after_ms, &c.c2s_out.buf, &c.s2c_out.buf) catch {
                                c.dead = true;
                            };
                            break;
                        },
                        .truncated => {
                            if (opts.log) logStderrFmt("[c{d}] c2s MSG_CTRUNC", .{c.id});
                            c.dead = true;
                            break;
                        },
                        .err => |e| {
                            if (opts.log) logStderrFmt("[c{d}] c2s recv error: {s}", .{ c.id, @tagName(e) });
                            c.dead = true;
                            break;
                        },
                    }
                }
            }

            // Upstream -> proxy -> client
            if (!c.dead and (u_rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0 and !c.upstream_eof) {
                while (!c.dead and !c.upstream_eof and
                    c.s2c_out.len() < max_queue_bytes and
                    c.s2c_fds.len() + max_recv_fds <= max_queue_fds)
                {
                    switch (recvWithFds(c.upstream_fd, &recv_buf, &fd_buf)) {
                        .data => |d| {
                            if (c.recording.server_to_client >= 0) writeAllFd(c.recording.server_to_client, recv_buf[0..d.nbytes]);
                            if (d.nfds > 0) {
                                c.s2c_fds.buf.appendSlice(alloc, fd_buf[0..d.nfds]) catch {
                                    closeFds(fd_buf[0..d.nfds]);
                                    c.dead = true;
                                    break;
                                };
                            }
                            c.translator.feedServer(recv_buf[0..d.nbytes], &c.s2c_out.buf) catch |err| {
                                if (opts.log) logStderrFmt("[c{d}] s2c translate error: {s}", .{ c.id, @errorName(err) });
                                c.dead = true;
                                break;
                            };
                        },
                        .would_block => break,
                        .eof => {
                            c.upstream_eof = true;
                            break;
                        },
                        .truncated => {
                            if (opts.log) logStderrFmt("[c{d}] s2c MSG_CTRUNC", .{c.id});
                            c.dead = true;
                            break;
                        },
                        .err => |e| {
                            if (opts.log) logStderrFmt("[c{d}] s2c recv error: {s}", .{ c.id, @tagName(e) });
                            c.dead = true;
                            break;
                        },
                    }
                }
            }

            // Flush outgoing queues (including newly queued data).
            if (!c.dead and c.c2s_out.len() > 0) {
                if (!Client.flushDirection(c.upstream_fd, &c.c2s_out, &c.c2s_fds, opts.log, c.id, "c2s")) {
                    c.dead = true;
                }
            }
            if (!c.dead and c.s2c_out.len() > 0) {
                if (!Client.flushDirection(c.client_fd, &c.s2c_out, &c.s2c_fds, opts.log, c.id, "s2c")) {
                    c.dead = true;
                }
            }

            // Half-close peers on EOF after flushing all queued bytes.
            if (!c.dead and c.client_eof and !c.upstream_shut and c.c2s_out.len() == 0 and c.translator.hold == null) {
                _ = linux.shutdown(c.upstream_fd, linux.SHUT.WR);
                c.upstream_shut = true;
            }
            if (!c.dead and c.upstream_eof and !c.client_shut and c.s2c_out.len() == 0) {
                _ = linux.shutdown(c.client_fd, linux.SHUT.WR);
                c.client_shut = true;
            }

            if (c.client_shut and c.upstream_shut) {
                c.dead = true;
            }
            if ((c_rev & linux.POLL.NVAL) != 0 or (u_rev & linux.POLL.NVAL) != 0) {
                c.dead = true;
            }
        }

        // Reap closed clients.
        var ci: usize = 0;
        while (ci < clients.items.len) {
            if (clients.items[ci].dead) {
                const dead_c = clients.swapRemove(ci);
                if (opts.log) logStderrFmt("[c{d}] disconnected", .{dead_c.id});
                dead_c.deinit(alloc);
            } else {
                ci += 1;
            }
        }

        // Accept new clients.
        if (listen_idx) |li| {
            if ((pfds.items[li].revents & linux.POLL.IN) != 0) {
                while (true) {
                    const acc_rc = linux.accept4(opts.listen.listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
                    const acc_e = linux.errno(acc_rc);
                    if (acc_e == .AGAIN) break;
                    if (acc_e == .INTR) continue;
                    if (acc_e != .SUCCESS) break;
                    const cfd: linux.fd_t = @intCast(acc_rc);

                    const ufd = connectUpstream(opts.upstream_path) catch |err| {
                        if (opts.log) logStderrFmt("upstream connect failed: {s}", .{@errorName(err)});
                        _ = linux.close(cfd);
                        continue;
                    };

                    const c = alloc.create(Client) catch {
                        _ = linux.close(cfd);
                        _ = linux.close(ufd);
                        break;
                    };
                    const cid = next_conn_id;
                    next_conn_id += 1;
                    c.* = .{
                        .id = cid,
                        .client_fd = cfd,
                        .upstream_fd = ufd,
                        .translator = translator_mod.Translator.init(alloc, opts.config),
                    };
                    if (opts.log) {
                        c.translator.log_fn = translatorLog;
                        c.translator.log_ctx = &c.id;
                    }
                    if (opts.record_dir) |rdir| {
                        c.recording = .open(rdir, cid);
                    }
                    clients.append(alloc, c) catch {
                        c.deinit(alloc);
                        break;
                    };
                    if (opts.log) logStderrFmt("[c{d}] connected", .{cid});
                }
            }
        }
    }

    if (opts.log) logStderr("exiting");
}
