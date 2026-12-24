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

extern "c" fn getsid(pid: c.pid_t) c.pid_t;

test "spawnDetached: a missing program is an error" {
    try std.testing.expectError(error.NotFound, subject.spawnDetached(std.testing.allocator, &.{"no-such-program-here"}));
}

test "spawnDetached: runs a program from PATH in its own session, not as our child" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // Reads /proc.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const out = try std.fs.path.join(alloc, &.{ dir, "out" });
    defer alloc.free(out);

    // Moved into place once it is all written.
    const script = "{ cat /proc/$$/stat; readlink /proc/$$/fd/0; } > \"$1.new\"; mv \"$1.new\" \"$1\"";
    try subject.spawnDetached(alloc, &.{ "sh", "-c", script, "sh", out });

    var buf: [1024]u8 = undefined;
    const text = for (0..500) |_| {
        break tmp.dir.readFile(io, "out", &buf) catch {
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
            continue;
        };
    } else return error.DidNotRun;
    try std.testing.expect(std.mem.endsWith(u8, text, "\n/dev/null\n"));
    // After the name: state, parent, process group, session.
    var fields = std.mem.tokenizeScalar(u8, text[std.mem.findScalarLast(u8, text, ')').? + 1 ..], ' ');
    _ = fields.next();
    try std.testing.expect(try std.fmt.parseInt(c.pid_t, fields.next().?, 10) != c.getpid());
    _ = fields.next();
    try std.testing.expect(try std.fmt.parseInt(c.pid_t, fields.next().?, 10) != getsid(0));
}
