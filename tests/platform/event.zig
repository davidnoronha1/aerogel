const subject = @import("../../src-zig/platform/event.zig");
const std = @import("std");
const builtin = @import("builtin");
const backends = subject.backends;
const PollFd = subject.PollFd;
const POLL = subject.POLL;
const pollFd = subject.pollFd;
const poll = subject.poll;
const WakeSignal = subject.WakeSignal;

fn expectWakeCycle(w: *WakeSignal) !void {
    var fds = [_]PollFd{pollFd(w.pollHandle(), POLL.IN)};
    try std.testing.expectEqual(@as(usize, 0), try poll(&fds, 0));
    w.signal();
    w.signal();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 1), try poll(&fds, 1000));
    try std.testing.expect((fds[0].revents & POLL.IN) != 0);
    w.drain();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try poll(&fds, 0));
}

test "event: native wake signal wakes poll and drains" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var w = try WakeSignal.init();
    defer w.deinit();
    try expectWakeCycle(&w);
}

test "event: generic pipe wake signal (posix fallback) wakes poll and drains" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var w = try backends.posix.wakeInit();
    defer w.deinit();
    try std.testing.expect(w.read_end != w.write_end);
    // Many signals must never block the signaller, even past the pipe buffer.
    var i: usize = 0;
    while (i < 100_000) : (i += 1) backends.posix.wakeSignal(&w);
    backends.posix.wakeDrain(&w);
    try expectWakeCycle(&w);
}

test "event: WakeSignal from another thread" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var w = try WakeSignal.init();
    defer w.deinit();
    const T = struct {
        fn run(sig: *const WakeSignal) void {
            sig.signal();
        }
    };
    const th = try std.Thread.spawn(.{}, T.run, .{&w});
    var fds = [_]PollFd{pollFd(w.pollHandle(), POLL.IN)};
    const n = try poll(&fds, 5000);
    th.join();
    try std.testing.expectEqual(@as(usize, 1), n);
    w.drain();
}
