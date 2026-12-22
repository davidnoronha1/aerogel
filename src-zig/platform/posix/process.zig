//! POSIX process backend (Linux, macOS, BSD): fork/exec, waitpid, signals.

const std = @import("std");
const c = std.c;
const process = @import("../process.zig");

pub const Pid = c.pid_t;

pub fn pidFromChild(id: std.process.Child.Id) Pid {
    return id;
}

pub fn currentPid() u32 {
    return @intCast(c.getpid());
}

pub fn effectiveUserId() u32 {
    return @intCast(c.geteuid());
}

const WNOHANG: c_int = 1; // Same value on every POSIX system.

pub fn hasExited(pid: Pid) bool {
    var status: c_int = 0;
    // `pid` when reaped now, -1 when already reaped / not our child.
    return c.waitpid(pid, &status, WNOHANG) != 0;
}

/// True while `pid` is running. Our own exited child is reaped here, so it reads as gone
/// rather than lingering as a zombie. For anything else, signal 0 probes it (EPERM still
/// means it exists).
pub fn isAlive(pid: Pid) bool {
    var status: c_int = 0;
    const reaped = c.waitpid(pid, &status, WNOHANG);
    if (reaped == pid) return false;
    if (reaped == 0) return true;
    if (c.kill(pid, @fromBackingInt(@intCast(0))) == 0) return true;
    return c.errno(-1) == .PERM;
}

/// Blocks until `pid` has exited and is reaped (returns at once if it already was).
pub fn waitExit(pid: Pid) void {
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0 and c.errno(-1) == .INTR) {}
}

pub fn terminate(pid: Pid) void {
    _ = c.kill(pid, .TERM);
}

pub fn forceKill(pid: Pid) void {
    _ = c.kill(pid, .KILL);
}

/// Chromium shows a "Google API keys are missing" bar in every window of a build without keys
/// (most distribution packages). Placeholder values hide it; ones the user set are kept.
fn hideMissingApiKeysBar() void {
    for ([_][*:0]const u8{ "GOOGLE_API_KEY", "GOOGLE_DEFAULT_CLIENT_ID", "GOOGLE_DEFAULT_CLIENT_SECRET" }) |name| {
        _ = setenv(name, "no", 0);
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn spawnBrowserWithPipes(allocator: std.mem.Allocator, argv: []const []const u8) !process.SpawnedBrowser {
    hideMissingApiKeysBar();
    var pipe_in: [2]c_int = undefined;
    if (c.pipe(&pipe_in) != 0) return error.PipeFailed;
    var pipe_out: [2]c_int = undefined;
    if (c.pipe(&pipe_out) != 0) {
        _ = c.close(pipe_in[0]);
        _ = c.close(pipe_in[1]);
        return error.PipeFailed;
    }

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pipe_in[0]);
        _ = c.close(pipe_in[1]);
        _ = c.close(pipe_out[0]);
        _ = c.close(pipe_out[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child: pipe_in[0] is read (FD 3), pipe_out[1] is write (FD 4)
        _ = c.close(pipe_in[1]);
        _ = c.close(pipe_out[0]);

        _ = c.dup2(pipe_in[0], 3);
        _ = c.dup2(pipe_out[1], 4);
        if (pipe_in[0] != 3 and pipe_in[0] != 4) _ = c.close(pipe_in[0]);
        if (pipe_out[1] != 3 and pipe_out[1] != 4) _ = c.close(pipe_out[1]);

        // Clear FD_CLOEXEC on 3 and 4
        _ = c.fcntl(3, c.F.SETFD, @as(c_int, 0));
        _ = c.fcntl(4, c.F.SETFD, @as(c_int, 0));

        // Prepare null-terminated argument array
        const c_argv = allocator.allocSentinel(?[*:0]const u8, argv.len, null) catch c.exit(127);
        for (argv, 0..) |arg, idx| {
            const z_arg = allocator.dupeSentinel(u8, arg, 0) catch c.exit(127);
            c_argv[idx] = z_arg.ptr;
        }

        const bin_z = allocator.dupeSentinel(u8, argv[0], 0) catch c.exit(127);
        _ = c.execve(bin_z.ptr, c_argv.ptr, c.environ);
        c.exit(127);
    }

    // Parent: pipe_out[0] is read from child, pipe_in[1] is write to child
    _ = c.close(pipe_in[0]);
    _ = c.close(pipe_out[1]);

    return .{
        .pid = pid,
        .read_fd = pipe_out[0],
        .write_fd = pipe_in[1],
    };
}

pub fn spawnBackground(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !Pid {
    hideMissingApiKeysBar();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Everything the child needs is prepared before fork (no allocation after).
    const log_z = try a.dupeSentinel(u8, log_path, 0);
    const bin_z = try a.dupeSentinel(u8, exe_path, 0);
    const c_argv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| {
        const z = try a.dupeSentinel(u8, arg, 0);
        c_argv[i] = z.ptr;
    }

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;

    if (pid == 0) {
        // Detach into new session so closing the launcher terminal never kills the child.
        _ = c.setsid();

        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(c.mode_t, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            if (devnull > 2) _ = c.close(devnull);
        }

        const log_fd = c.open(
            log_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true },
            @as(c.mode_t, 0o600),
        );
        if (log_fd >= 0) {
            _ = c.dup2(log_fd, 1);
            _ = c.dup2(log_fd, 2);
            if (log_fd > 2) _ = c.close(log_fd);
        }

        _ = c.execve(bin_z.ptr, c_argv.ptr, c.environ);
        c.exit(127);
    }
    return pid;
}

pub fn spawnDetached(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !void {
    _ = try spawnBackground(allocator, exe_path, argv, log_path);
    // The parent does not wait: launchers usually exit at once and init
    // adopts the child.
}

var stop_flag: ?*std.atomic.Value(bool) = null;

fn handleStopSignal(_: c.SIG) callconv(.c) void {
    if (stop_flag) |f| f.store(true, .release);
}

pub fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    stop_flag = flag;
    var act = c.Sigaction{
        .handler = .{ .handler = handleStopSignal },
        .mask = std.mem.zeroes(c.sigset_t),
        .flags = 0,
    };
    _ = c.sigemptyset(&act.mask);
    _ = c.sigaction(.INT, &act, null);
    _ = c.sigaction(.TERM, &act, null);
}

test "isAlive: an exited child of ours reads as gone once reaped" {
    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) c.exit(0);
    var spins: usize = 0;
    while (isAlive(pid) and spins < 10_000_000) : (spins += 1) {}
    try std.testing.expect(!isAlive(pid));
}
