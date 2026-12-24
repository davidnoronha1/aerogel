const subject = @import("../../src-zig/protocol/cdp.zig");
const std = @import("std");
const platform = @import("../../src-zig/platform/platform.zig");
const EmptyParams = subject.EmptyParams;
const EmptyResult = subject.EmptyResult;
const CdpSession = subject.CdpSession;

test "cdp: pipe send and receive" {
    const alloc = std.testing.allocator;
    const pipe1 = try platform.handle.pipe();
    const pipe2 = try platform.handle.pipe();

    var sess = CdpSession.initPipe(alloc, pipe2[0], pipe1[1]);
    defer sess.close();
    defer {
        platform.handle.close(pipe1[0]);
        platform.handle.close(pipe2[1]);
    }

    // Write mock response to pipe2[1]
    const mock_resp = "{\"id\":1,\"result\":{}}\x00";
    try platform.handle.writeAll(pipe2[1], mock_resp);

    const resp = try sess.send(EmptyParams, EmptyResult, "PWA.install", null, .{});
    defer resp.deinit();
    try std.testing.expect(resp.value.id.? == 1);
}
