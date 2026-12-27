const std = @import("std");
const linux = std.os.linux;
const socket = @import("../src/socket.zig");
const wire = @import("../src/wire.zig");
const Client = @import("../src/Client.zig");

const alloc = std.testing.allocator;

/// A client, and the compositor's end of its connection.
fn pair() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.SocketFailed;
    return fds;
}

test "events arrive whole, and freed ids are used again" {
    const fds = try pair();
    defer _ = linux.close(fds[1]);
    var client: Client = .{ .alloc = alloc, .fd = fds[0] };
    defer client.deinit();
    const id = client.newId();
    try std.testing.expect(id > Client.announced);

    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(alloc);
    for ([_]u32{ Client.announced, id }) |freed| try wire.writeMessage(&events, alloc, wire.wl_display_id, wire.wl_display.ev_delete_id, &.{freed});
    try wire.writeMessage(&events, alloc, id, 5, &.{ 7, 8 });
    // The last word comes later.
    for ([_][]const u8{ events.items[0 .. events.items.len - 4], events.items[events.items.len - 4 ..] }, 0..) |bytes, i| {
        try std.testing.expect(socket.sendWithFds(fds[1], bytes, if (i == 0) &.{fds[1]} else &.{}) == .sent);
        try client.receive();
        const message = try client.next();
        if (i == 0) {
            try std.testing.expectEqual(null, message);
            continue;
        }
        try std.testing.expectEqual(5, message.?.header.opcode);
        var args: wire.Reader = try .init(message.?.bytes);
        try std.testing.expectEqual(7, try args.readU32());
        try std.testing.expectEqual(null, try client.next());
    }
    try client.receive();
    // Announced isn't.
    try std.testing.expectEqual(id, client.newId());
    try std.testing.expect(client.newId() > id);
    _ = linux.close(try client.takeFd());
    try std.testing.expectError(error.MalformedMessage, client.takeFd());
}

test "requests take descriptors along, and the end of the connection shows" {
    const fds = try pair();
    var client: Client = .{ .alloc = alloc, .fd = fds[0] };
    defer client.deinit();
    try client.sendFd(fds[1]);
    const id = try client.bind(9, "wl_shm", 1);
    try std.testing.expectEqual(linux.POLL.IN, client.flush());

    var bytes: [128]u8 = undefined;
    var got: [1]linux.fd_t = undefined;
    const received = socket.recvWithFds(fds[1], &bytes, &got);
    try std.testing.expectEqual(1, received.data.nfds);
    _ = linux.close(got[0]);
    var args: wire.Reader = try .init(bytes[0..received.data.nbytes]);
    try std.testing.expectEqual(9, try args.readU32());
    try std.testing.expectEqualStrings("wl_shm", (try args.readString()).?);
    try std.testing.expectEqual(1, try args.readU32());
    try std.testing.expectEqual(id, try args.readU32());

    _ = linux.close(fds[1]);
    try std.testing.expectError(error.Disconnected, client.receive());
}

test "a connection that can't be sent on ends, even with nothing to read" {
    const fds = try pair();
    defer _ = linux.close(fds[1]);
    var client: Client = .{ .alloc = alloc, .fd = fds[0] };
    defer client.deinit();
    _ = linux.shutdown(fds[0], linux.SHUT.WR);
    try client.receive();
    try client.send(2, 0, &.{});
    var poll = [_]linux.pollfd{.{ .fd = client.fd, .events = client.flush(), .revents = 0 }};
    try std.testing.expectEqual(1, linux.poll(&poll, 1, 1000));
    try std.testing.expectError(error.Disconnected, client.receive());
}
