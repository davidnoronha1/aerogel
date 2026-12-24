const subject = @import("../src-zig/web_app.zig");
const std = @import("std");
const platform = @import("../src-zig/platform/platform.zig");
const lockPid = subject.lockPid;

test "web app: SingletonLock target yields the holder pid" {
    try std.testing.expectEqual(@as(?platform.process.Pid, 4242), lockPid("my-host-4242"));
    try std.testing.expectEqual(@as(?platform.process.Pid, null), lockPid("nodash"));
}

test "web app: a dead pid is not a live lock holder" {
    // Pid 0 never names a live process in this probe; the serve loop relies on this to stop.
    try std.testing.expect(!platform.process.isAlive(platform.process.no_pid));
}
