const subject = @import("../../src-zig/daemon/client.zig");
const std = @import("std");
const LaunchFileAccess = subject.LaunchFileAccess;
const LaunchFileRequest = subject.LaunchFileRequest;
const LaunchOptions = subject.LaunchOptions;
const resolveLaunchFiles = subject.resolveLaunchFiles;
const checkDaemonWrapper = subject.checkDaemonWrapper;
const shouldFallbackStandalone = subject.shouldFallbackStandalone;

test "client: shouldFallbackStandalone only when disabled or daemon unreachable" {
    // Explicitly disabled -> fallback allowed if enabled
    try std.testing.expect(shouldFallbackStandalone(true, false, true));
    try std.testing.expect(!shouldFallbackStandalone(true, false, false));

    // Daemon unreachable -> fallback allowed if enabled
    try std.testing.expect(shouldFallbackStandalone(false, false, true));
    try std.testing.expect(!shouldFallbackStandalone(false, false, false));

    // Daemon accepted request -> NEVER fall back to standalone
    try std.testing.expect(!shouldFallbackStandalone(false, true, true));
    try std.testing.expect(!shouldFallbackStandalone(false, true, false));
}

test "client: bare argv entries are never granted implicitly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "notes" });

    const argv = [_][]const u8{ "notes.txt", "--output", "notes.txt" };
    const opts = LaunchOptions{ .argv = &argv };
    try std.testing.expectEqual(@as(usize, 0), opts.files.len);

    const resolved = try resolveLaunchFiles(alloc, opts.files, ".");
    defer {
        for (resolved) |f| alloc.free(f.path);
        alloc.free(resolved);
    }
    try std.testing.expectEqual(@as(usize, 0), resolved.len);
}

test "client: explicit launch files resolve, dedupe, and downgrade read_write" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ro.txt", .data = "read only" });
    try tmp.dir.setFilePermissions(io, "ro.txt", .fromMode(0o444), .{});

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const doc_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(doc_abs);

    const reqs = [_]LaunchFileRequest{
        .{ .path = "doc.pdf", .access = .read },
        .{ .path = "doc.pdf", .access = .read_write },
        .{ .path = doc_abs, .access = .read },
        .{ .path = "ro.txt", .access = .read_write },
    };
    const resolved = try resolveLaunchFiles(alloc, &reqs, dir_abs);
    defer {
        for (resolved) |f| alloc.free(f.path);
        alloc.free(resolved);
    }

    try std.testing.expectEqual(@as(usize, 2), resolved.len);
    try std.testing.expectEqualStrings(doc_abs, resolved[0].path);
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[0].requested);
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[0].granted);
    try std.testing.expect(std.mem.endsWith(u8, resolved[1].path, "ro.txt"));
    try std.testing.expectEqual(LaunchFileAccess.read_write, resolved[1].requested);
    try std.testing.expectEqual(LaunchFileAccess.read, resolved[1].granted);

    const missing = [_]LaunchFileRequest{.{ .path = "missing.pdf" }};
    try std.testing.expectError(error.FileNotFound, resolveLaunchFiles(alloc, &missing, dir_abs));
}

test "client: checkDaemonWrapper allows matching or unset and rejects mismatch" {
    const alloc = std.testing.allocator;
    const wrap_a = [_][]const u8{ "/bin/wrap-a", "--flag" };
    const wrap_b = [_][]const u8{ "/bin/wrap-b", "--flag" };

    // Launcher did not request a wrapper -> compatible with any daemon
    try checkDaemonWrapper(alloc, false, null, null);
    try checkDaemonWrapper(alloc, false, null, &wrap_a);

    // Matching wrappers -> ok
    try checkDaemonWrapper(alloc, false, &wrap_a, &wrap_a);
    try checkDaemonWrapper(alloc, true, &wrap_a, &wrap_a);
    try checkDaemonWrapper(alloc, true, null, null);

    // Mismatches -> rejected
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, false, &wrap_a, null));
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, true, &wrap_a, &wrap_b));
    try std.testing.expectError(error.DaemonBrowserWrapperMismatch, checkDaemonWrapper(alloc, true, null, &wrap_a));
}
