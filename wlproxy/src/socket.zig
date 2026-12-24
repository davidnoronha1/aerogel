//! A Wayland connection's Unix socket: connecting, bytes with SCM_RIGHTS descriptors, and the
//! queues in front of it. Used by md-layer-proxy, and by Wayland clients through `wayland.zig`.

const std = @import("std");
const linux = std.os.linux;

pub const max_recv_fds: usize = 64;
const max_send_fds: usize = 128; // well below Linux SCM_MAX_FD (253)
pub const max_un_path: usize = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;

fn cmsgAlign(n: usize) usize {
    return std.mem.alignForward(usize, n, linux.cmsg_align);
}

const cmsg_data_off = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);

fn cmsgSpace(data_len: usize) usize {
    return cmsg_data_off + cmsgAlign(data_len);
}

pub fn closeFds(fds: []const linux.fd_t) void {
    for (fds) |fd| _ = linux.close(fd);
}

pub fn makeSockaddrUn(path: []const u8) !struct { addr: linux.sockaddr.un, len: linux.socklen_t } {
    if (path.len == 0 or path.len >= max_un_path) return error.PathTooLong;
    var addr: linux.sockaddr.un = .{
        .family = linux.AF.UNIX,
        .path = @splat(0),
    };
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    return .{ .addr = addr, .len = len };
}

/// The compositor's socket for a WAYLAND_DISPLAY value: a name in `runtime_dir`, or a whole path.
pub fn displayPath(buf: []u8, runtime_dir: []const u8, display: []const u8) error{NoSpaceLeft}![]const u8 {
    if (std.mem.startsWith(u8, display, "/")) return display;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ runtime_dir, display });
}

/// Connect to a listening socket. The result is non-blocking.
pub fn connect(path: []const u8) !linux.fd_t {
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

/// A contiguous FIFO: consumed items are reclaimed once at least `compact_at` of them make up
/// half of the buffer.
pub fn Queue(comptime T: type, comptime compact_at: usize) type {
    return struct {
        buf: std.ArrayList(T) = .empty,
        head: usize = 0,

        const Self = @This();

        pub fn len(self: *const Self) usize {
            return self.buf.items.len - self.head;
        }

        pub fn slice(self: *const Self) []const T {
            return self.buf.items[self.head..];
        }

        pub fn consume(self: *Self, n: usize) void {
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

pub const ByteQueue = Queue(u8, 4096);
pub const FdQueue = Queue(linux.fd_t, 64);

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

/// Send as much of the queues as the socket takes now, closing the descriptors sent.
/// What is left stays queued. Returns the error that ended the connection, if any.
pub fn flush(fd: linux.fd_t, bytes: *ByteQueue, fds: *FdQueue) ?linux.E {
    while (bytes.len() > 0) {
        switch (sendWithFds(fd, bytes.slice(), fds.slice())) {
            .sent => |s| {
                bytes.consume(s.nbytes);
                closeFds(fds.slice()[0..s.nfds]);
                fds.consume(s.nfds);
            },
            .would_block => return null,
            .err => |e| return e,
        }
    }
    return null;
}
