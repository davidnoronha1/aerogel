//! A client's connection to the compositor: object ids, requests, and events one at a time. The
//! program waits on `fd` itself, so that it can wait for other things too.

const std = @import("std");
const linux = std.os.linux;
const socket = @import("socket.zig");
const wire = @import("wire.zig");
const Client = @This();

alloc: std.mem.Allocator,
fd: linux.fd_t,
out: socket.ByteQueue = .{},
out_fds: socket.FdQueue = .{},
in: socket.ByteQueue = .{},
in_fds: socket.FdQueue = .{},
next_id: u32 = announced + 1,
free_ids: std.ArrayList(u32) = .empty,
/// Sending failed. What has arrived may still say why.
broken: bool = false,

/// `init` and `connect` ask for the globals: they come as events of `registry`, and then `announced` has one.
pub const registry: u32 = 2;
pub const announced: u32 = 3;

/// `runtime_dir` and `display` are XDG_RUNTIME_DIR and WAYLAND_DISPLAY.
pub fn connect(alloc: std.mem.Allocator, runtime_dir: []const u8, display: []const u8) !Client {
    var buf: [socket.max_un_path]u8 = undefined;
    return init(alloc, try socket.connect(try socket.displayPath(&buf, runtime_dir, display)));
}

/// Owns `fd`, which is connected already.
pub fn init(alloc: std.mem.Allocator, fd: linux.fd_t) !Client {
    var client: Client = .{ .alloc = alloc, .fd = fd };
    errdefer client.deinit();
    try client.send(wire.wl_display_id, wire.wl_display.req_get_registry, &.{registry});
    try client.send(wire.wl_display_id, wire.wl_display.req_sync, &.{announced});
    return client;
}

pub fn deinit(client: *Client) void {
    _ = linux.close(client.fd);
    socket.closeFds(client.out_fds.slice());
    socket.closeFds(client.in_fds.slice());
    client.out.buf.deinit(client.alloc);
    client.out_fds.buf.deinit(client.alloc);
    client.in.buf.deinit(client.alloc);
    client.in_fds.buf.deinit(client.alloc);
    client.free_ids.deinit(client.alloc);
}

pub fn newId(client: *Client) u32 {
    if (client.free_ids.pop()) |id| return id;
    defer client.next_id += 1;
    return client.next_id;
}

/// A request whose arguments are all 32-bit words. For others, write to `out.buf` with `wire`.
pub fn send(client: *Client, object: u32, opcode: u16, args: []const u32) !void {
    try wire.writeMessage(&client.out.buf, client.alloc, object, opcode, args);
}

/// The descriptor of the next request that takes one: it travels beside the bytes. Sends a copy.
pub fn sendFd(client: *Client, fd: linux.fd_t) !void {
    try client.out_fds.buf.ensureUnusedCapacity(client.alloc, 1);
    const copy = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
    if (linux.errno(copy) != .SUCCESS) return error.TooManyFiles;
    // Closed once sent.
    client.out_fds.buf.appendAssumeCapacity(@intCast(copy));
}

pub fn bind(client: *Client, name: u32, interface: []const u8, version: u32) !u32 {
    const id = client.newId();
    const out = &client.out.buf;
    const start = try wire.beginMessage(out, client.alloc, registry, wire.wl_registry.req_bind);
    try wire.writeU32(out, client.alloc, name);
    try wire.writeString(out, client.alloc, interface);
    try wire.writeU32(out, client.alloc, version);
    try wire.writeU32(out, client.alloc, id);
    wire.endMessage(out, start);
    return id;
}

/// Sends what the socket takes now, and returns what to poll `fd` for. A connection that ended
/// shows in `receive`, after the events that say why.
pub fn flush(client: *Client) i16 {
    if (socket.flush(client.fd, &client.out, &client.out_fds) != null) client.broken = true;
    return if (client.out.len() > 0) linux.POLL.IN | linux.POLL.OUT else linux.POLL.IN;
}

/// Takes in what has arrived, if anything, for `next`.
pub fn receive(client: *Client) !void {
    var fds: [socket.max_recv_fds]linux.fd_t = undefined;
    // Reclaims what `next` returned.
    client.in.consume(0);
    const space = try client.in.buf.addManyAsSlice(client.alloc, 64 * 1024);
    const received = socket.recvWithFds(client.fd, space, &fds);
    const bytes = if (received == .data) received.data.nbytes else 0;
    client.in.buf.items.len -= space.len - bytes;
    switch (received) {
        .data => |data| client.in_fds.buf.appendSlice(client.alloc, fds[0..data.nfds]) catch |err| {
            socket.closeFds(fds[0..data.nfds]);
            return err;
        },
        .would_block => if (client.broken) return error.Disconnected,
        .eof, .truncated, .err => return error.Disconnected,
    }
}

/// The next event, until the next call to `receive`. Those of wl_display are dealt with here.
pub fn next(client: *Client) !?wire.Message {
    while (true) {
        var messages: wire.Messages = .{ .buf = client.in.slice() };
        const message = try messages.next() orelse return null;
        // Moves nothing: only `receive` may, as `message` points there.
        client.in.head += messages.pos;
        if (message.header.object_id != wire.wl_display_id) return message;
        var args: wire.Reader = try .init(message.bytes);
        switch (message.header.opcode) {
            wire.wl_display.ev_error => {
                const id, const code = .{ try args.readU32(), try args.readU32() };
                std.log.err("the compositor refused object {d}: {s} (code {d})", .{ id, try args.readString() orelse "", code });
                return error.Protocol;
            },
            wire.wl_display.ev_delete_id => {
                const id = try args.readU32();
                // Not reused, so that its event can't be mistaken for another's.
                if (id > announced) try client.free_ids.append(client.alloc, id);
            },
            else => {},
        }
    }
}

/// The descriptor that came with an event. The caller closes it.
pub fn takeFd(client: *Client) !linux.fd_t {
    if (client.in_fds.len() == 0) return error.MalformedMessage;
    defer client.in_fds.consume(1);
    return client.in_fds.slice()[0];
}
