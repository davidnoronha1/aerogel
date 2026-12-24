const subject = @import("../../src-zig/net/socket.zig");
const std = @import("std");
const stablePort = subject.stablePort;

test "stablePort is deterministic and below the ephemeral range" {
    try std.testing.expectEqual(stablePort("md-pdf"), stablePort("md-pdf"));
    try std.testing.expect(stablePort("md-pdf") != stablePort("md-dialog"));
    for ([_][]const u8{ "", "a", "md-pdf" }) |k| {
        try std.testing.expect(stablePort(k) >= 20_000 and stablePort(k) < 30_000);
    }
}
