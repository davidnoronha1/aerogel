//! POSIX process backend (Linux, macOS, BSD): fork/exec, waitpid, signals.

const std = @import("std");
const builtin = @import("builtin");
const c = std.posix.system;
const handle = @import("handle.zig");
const process = @import("../process.zig");

pub const Pid = c.pid_t;

pub fn currentPid() u32 {
    return @intCast(c.getpid());
}

pub fn effectiveUserId() u32 {
    return @intCast(c.geteuid());
}

const WNOHANG = 1; // Same value on every POSIX system.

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
    const killed = c.kill(pid, @fromBackingInt(@intCast(0)));
    if (killed == 0) return true;
    return std.posix.errno(killed) == .PERM;
}

/// Blocks until `pid` has exited and is reaped (returns at once if it already was).
pub fn waitExit(pid: Pid) void {
    var status: c_int = 0;
    while (std.posix.errno(c.waitpid(pid, &status, 0)) == .INTR) {}
}

pub fn terminate(pid: Pid) void {
    _ = c.kill(pid, .TERM);
}

pub fn forceKill(pid: Pid) void {
    _ = c.kill(pid, .KILL);
}

/// This process's environment for a browser. Chromium shows a "Google API keys are missing" bar in
/// every window of a build without keys (most distribution packages). Placeholder values hide it;
/// ones the user set are kept.
fn browserEnviron(arena: std.mem.Allocator) !std.process.Environ.PosixBlock {
    var env = try std.process.Environ.createMap(.{ .block = currentEnviron() }, arena);
    for ([_][]const u8{ "GOOGLE_API_KEY", "GOOGLE_DEFAULT_CLIENT_ID", "GOOGLE_DEFAULT_CLIENT_SECRET" }) |name| {
        if (!env.contains(name)) try env.put(name, "no");
    }
    return env.createPosixBlock(arena, .{});
}

fn currentEnviron() std.process.Environ.PosixBlock {
    if (builtin.link_libc) return .{ .slice = std.mem.span(std.c.environ) };
    return std.Io.Threaded.global_single_threaded.environ.process_environ.block;
}

/// Ends a forked child at once, without the parent's exit handlers.
fn exitChild(code: u8) noreturn {
    if (builtin.link_libc) std.c._exit(code);
    std.os.linux.exit_group(code);
}

/// Opens `path` as each of the descriptors `targets`.
fn redirect(path: [*:0]const u8, flags: c.O, targets: []const c.fd_t) void {
    const rc = c.open(path, flags, @as(c.mode_t, 0o600));
    if (!handle.ok(rc)) return;
    const fd: c.fd_t = @intCast(rc);
    for (targets) |target| _ = c.dup2(fd, target);
    if (fd > 2) _ = c.close(fd);
}

pub fn spawnBrowserWithPipes(allocator: std.mem.Allocator, argv: []const []const u8) !process.SpawnedBrowser {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Everything the child needs is prepared before fork (no allocation after).
    const c_argv = try cArgv(arena.allocator(), argv);
    const env = try browserEnviron(arena.allocator());

    var pipe_in: [2]c.fd_t = undefined;
    if (!handle.ok(c.pipe(&pipe_in))) return error.PipeFailed;
    var pipe_out: [2]c.fd_t = undefined;
    if (!handle.ok(c.pipe(&pipe_out))) {
        _ = c.close(pipe_in[0]);
        _ = c.close(pipe_in[1]);
        return error.PipeFailed;
    }

    const pid = c.fork();
    if (!handle.ok(pid)) {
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
        _ = c.fcntl(3, c.F.SETFD, @as(usize, 0));
        _ = c.fcntl(4, c.F.SETFD, @as(usize, 0));

        _ = c.execve(c_argv[0].?, c_argv.ptr, env.slice.ptr);
        exitChild(127);
    }

    // Parent: pipe_out[0] is read from child, pipe_in[1] is write to child
    _ = c.close(pipe_in[0]);
    _ = c.close(pipe_out[1]);

    return .{
        .pid = @intCast(pid),
        .read_fd = pipe_out[0],
        .write_fd = pipe_in[1],
    };
}

pub fn spawnBackground(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !Pid {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Everything the child needs is prepared before fork (no allocation after).
    const log_z = try a.dupeSentinel(u8, log_path, 0);
    const bin_z = try a.dupeSentinel(u8, exe_path, 0);
    const c_argv = try cArgv(a, argv);
    const env = try browserEnviron(a);

    const pid = c.fork();
    if (!handle.ok(pid)) return error.ForkFailed;

    if (pid == 0) {
        // Detach into new session so closing the launcher terminal never kills the child.
        _ = c.setsid();
        redirect("/dev/null", .{ .ACCMODE = .RDONLY }, &.{0});
        redirect(log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true }, &.{ 1, 2 });
        _ = c.execve(bin_z.ptr, c_argv.ptr, env.slice.ptr);
        exitChild(127);
    }
    return @intCast(pid);
}

fn cArgv(arena: std.mem.Allocator, argv: []const []const u8) ![:null]?[*:0]const u8 {
    const c_argv = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, c_argv) |arg, *z| z.* = try arena.dupeSentinel(u8, arg, 0);
    return c_argv;
}

pub fn spawnDetached(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Looked up here, where a missing program can still be reported.
    const env = currentEnviron();
    const path = (std.process.Environ{ .block = env }).getPosix("PATH");
    const program = try process.findProgram(a, std.Io.Threaded.global_single_threaded.io(), path, argv[0]);
    const bin_z = try a.dupeSentinel(u8, program, 0);
    const c_argv = try cArgv(a, argv);

    const pid = c.fork();
    if (!handle.ok(pid)) return error.ForkFailed;
    if (pid == 0) {
        _ = c.setsid();
        // The program is a grandchild, so init reaps it.
        const grandchild = c.fork();
        if (grandchild != 0) exitChild(if (handle.ok(grandchild)) 0 else 1);
        redirect("/dev/null", .{ .ACCMODE = .RDWR }, &.{ 0, 1, 2 });
        _ = c.execve(bin_z.ptr, c_argv.ptr, env.slice.ptr);
        exitChild(127);
    }

    var status: c_int = 0;
    while (std.posix.errno(c.waitpid(@intCast(pid), &status, 0)) == .INTR) {}
    if (status != 0) return error.ForkFailed;
}

var stop_flag: ?*std.atomic.Value(bool) = null;

fn handleStopSignal(_: c.SIG) callconv(.c) void {
    if (stop_flag) |f| f.store(true, .release);
}

pub fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    stop_flag = flag;
    const act = c.Sigaction{
        .handler = .{ .handler = handleStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}
