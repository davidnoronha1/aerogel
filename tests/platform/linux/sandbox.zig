const subject = @import("../../../src-zig/platform/linux/sandbox.zig");
const std = @import("std");
const linux = std.os.linux;
const abiVersion = subject.abiVersion;
const apply = subject.apply;

test "landlock sandbox: detects ABI and blocks disallowed access" {
    if (abiVersion() <= 0) return;

    const pid = linux.fork();
    if (pid == 0) {
        const outcome = apply(.{ .read_paths = &.{"/tmp"} }) catch linux.exit_group(1);
        if (outcome != .applied) linux.exit_group(3);

        // Try to read /etc/hosts (outside /tmp) -> should fail with EACCES (-13)
        const fd = linux.open("/etc/hosts", .{}, 0);
        if (@as(isize, @bitCast(fd)) == -13) {
            linux.exit_group(0); // Expected: blocked
        } else {
            linux.exit_group(2);
        }
    } else {
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(pid), &status, 0);
        try std.testing.expectEqual(@as(i32, 0), status);
    }
}

test "landlock sandbox: a single granted file is allowed and its sibling is not" {
    if (abiVersion() <= 0) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(dir);
    const granted = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/granted.txt", .{dir}, 0);
    defer std.testing.allocator.free(granted);
    const sibling = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/sibling.txt", .{dir}, 0);
    defer std.testing.allocator.free(sibling);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "granted.txt", .data = "g" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sibling.txt", .data = "s" });

    // The child applies the sandbox and reports through its exit status:
    // 0 = granted file opens for writing and sibling is refused with EACCES.
    const pid = linux.fork();
    if (pid == 0) {
        const outcome = apply(.{
            .read_paths = &.{granted},
            .write_paths = &.{granted},
        }) catch linux.exit_group(1);
        if (outcome != .applied) linux.exit_group(3);

        const fd = linux.open(granted, .{ .ACCMODE = .WRONLY }, 0);
        if (@as(isize, @bitCast(fd)) < 0) linux.exit_group(4);
        _ = linux.close(@intCast(fd));

        const other = linux.open(sibling, .{}, 0);
        if (@as(isize, @bitCast(other)) == -13) linux.exit_group(0);
        linux.exit_group(2);
    } else {
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(pid), &status, 0);
        try std.testing.expectEqual(@as(i32, 0), status);
    }
}
