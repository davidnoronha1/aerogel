const subject = @import("../../../src-zig/platform/posix/process.zig");
const std = @import("std");
const c = std.c;
const isAlive = subject.isAlive;

test "isAlive: an exited child of ours reads as gone once reaped" {
    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) c.exit(0);
    var spins: usize = 0;
    while (isAlive(pid) and spins < 10_000_000) : (spins += 1) {}
    try std.testing.expect(!isAlive(pid));
}
