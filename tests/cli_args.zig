const subject = @import("../src-zig/cli_args.zig");
const std = @import("std");
const value = subject.value;

test "cli args: separate, joined and missing values" {
    var rest = std.mem.tokenizeScalar(u8, "v", ' ');
    try std.testing.expectEqualStrings("v", value(&rest, "-c", &.{ "--config", "-c" }).?.?);
    try std.testing.expectEqualStrings("x=y", value(&rest, "--config=x=y", &.{"--config"}).?.?);
    try std.testing.expect(value(&rest, "--config", &.{"--config"}).? == null);
    try std.testing.expect(value(&rest, "--configs", &.{"--config"}) == null);
}
