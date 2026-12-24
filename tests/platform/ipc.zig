const subject = @import("../../src-zig/platform/ipc.zig");
const std = @import("std");
const builtin = @import("builtin");
const handle = @import("../../src-zig/platform/handle.zig");
const listen = subject.listen;
const connect = subject.connect;
const listenLoopback = subject.listenLoopback;
const accept = subject.accept;
const peerIsSameUser = subject.peerIsSameUser;
const removeEndpoint = subject.removeEndpoint;
const InstanceLock = subject.InstanceLock;

test "ipc: listen/connect/peer check/accept/remove" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "/tmp/aerogel-test-daemon-sock.sock";
    removeEndpoint(alloc, path);
    defer removeEndpoint(alloc, path);

    const listener = try listen(alloc, path);
    defer handle.close(listener);
    try std.testing.expectError(error.DaemonAlreadyRunning, listen(alloc, path));

    const client_fd = try connect(path);
    defer handle.close(client_fd);

    const server_fd = accept(listener) orelse return error.AcceptFailed;
    defer handle.close(server_fd);

    try std.testing.expect(peerIsSameUser(server_fd));
    try std.testing.expect(peerIsSameUser(client_fd));
}

test "ipc: instance lock" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "/tmp/aerogel-test-instance.lock";
    var l = try InstanceLock.acquire(alloc, path);
    l.release();
    var l2 = try InstanceLock.acquire(alloc, path);
    l2.release();
    removeEndpoint(alloc, path);
}

test "ipc: a loopback port cannot be shared or shadowed on ::1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const first = try listenLoopback(0);
    defer {
        handle.close(first.handle);
        if (first.guard) |g| handle.close(g);
    }
    try std.testing.expectError(error.AddressInUse, listenLoopback(first.port));
    if (first.guard == null) return;
    const shadow = std.Io.net.IpAddress{ .ip6 = .loopback(first.port) };
    try std.testing.expectError(error.AddressInUse, shadow.listen(std.testing.io, .{}));
}
