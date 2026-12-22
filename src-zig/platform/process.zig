//! Processes and per-user directories: browser spawn with CDP pipes, detached
//! daemon spawn, child exit/kill, stop signals, and cache/temp/data dirs.
//!
//! | Piece            | Linux / posix                      | Windows                       |
//! |------------------|------------------------------------|-------------------------------|
//! | browser + pipes  | fork + dup2 onto fds 3/4 + execve  | unsupported (UnsupportedOs)   |
//! | detached spawn   | fork + setsid + execve             | unsupported (DETACHED_PROCESS planned) |
//! | exit / kill      | waitpid(WNOHANG) / SIGTERM/SIGKILL | WaitForSingleObject / TerminateProcess (unverified) |
//! | stop signal      | sigaction(SIGINT, SIGTERM)         | not installed (unverified)    |

const std = @import("std");
const builtin = @import("builtin");
const handle = @import("handle.zig");

const impl = switch (builtin.os.tag) {
    .windows => @import("windows/process.zig"),
    else => @import("posix/process.zig"),
};

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag.isDarwin();

/// A child process id (pid on POSIX, process HANDLE as an integer on Windows).
pub const Pid = impl.Pid;
pub const no_pid: Pid = 0;

/// Convert a `std.process.Child.id` to a `Pid`.
pub fn pidFromChild(id: std.process.Child.Id) Pid {
    return impl.pidFromChild(id);
}

/// Current process id, for logs and the daemon's `ping` reply.
pub fn currentPid() u32 {
    return impl.currentPid();
}

/// Effective user id (0 where the OS has no uid concept).
pub fn effectiveUserId() u32 {
    return impl.effectiveUserId();
}

/// Non-blocking: true if the child has exited (and was reaped) or is unknown.
pub fn hasExited(pid: Pid) bool {
    if (pid == no_pid) return true;
    return impl.hasExited(pid);
}

/// True while `pid` is a live process (see the posix impl: an exited child of ours is reaped).
pub fn isAlive(pid: Pid) bool {
    if (pid == no_pid) return false;
    return impl.isAlive(pid);
}

/// Block until the child exits.
pub fn waitExit(pid: Pid) void {
    if (pid == no_pid) return;
    impl.waitExit(pid);
}

/// Stack for an `ExitWaiter` thread: it only sits in one blocking wait. Zig 0.17
/// on glibc fails pthread_create (EINVAL) below about 1 MiB (256 KiB was tested),
/// so 1 MiB is the smallest size that works here.
const waiter_stack_size: usize = 1024 * 1024;

/// Blocks on a background thread until `pid` exits, then calls `on_exit(ctx)`
/// once. The thread is the only reaper of `pid` (do not call `hasExited` or
/// `waitExit` on it meanwhile). Nothing wakes while the child runs.
///
/// The caller must `join` before freeing `ctx`. To stop waiting early, `terminate`
/// the child first: the thread then reaps it and returns. A pid is reaped
/// by the thread, so don't signal it after `on_exit` has run.
pub const ExitWaiter = struct {
    thread: std.Thread,

    pub fn start(pid: Pid, ctx: *anyopaque, on_exit: *const fn (ctx: *anyopaque) void) !ExitWaiter {
        if (pid == no_pid) return error.NoProcess;
        const thread = try std.Thread.spawn(.{ .stack_size = waiter_stack_size }, run, .{ pid, ctx, on_exit });
        return .{ .thread = thread };
    }

    fn run(pid: Pid, ctx: *anyopaque, on_exit: *const fn (ctx: *anyopaque) void) void {
        waitExit(pid);
        on_exit(ctx);
    }

    pub fn join(self: *ExitWaiter) void {
        self.thread.join();
    }
};

/// Ask the child to exit (SIGTERM).
pub fn terminate(pid: Pid) void {
    if (pid == no_pid) return;
    impl.terminate(pid);
}

/// Kill the child immediately (SIGKILL).
pub fn forceKill(pid: Pid) void {
    if (pid == no_pid) return;
    impl.forceKill(pid);
}

pub const SpawnedBrowser = struct {
    pid: Pid,
    read_fd: handle.Handle,
    write_fd: handle.Handle,

    pub fn wait(self: *SpawnedBrowser) !void {
        waitExit(self.pid);
    }

    pub fn kill(self: *SpawnedBrowser) void {
        terminate(self.pid);
    }
};

/// Spawn a Chromium-family browser with `--remote-debugging-pipe`: the child
/// reads CDP from fd 3 and writes to fd 4. Returns our ends of both pipes.
pub fn spawnBrowserWithPipes(allocator: std.mem.Allocator, argv: []const []const u8) !SpawnedBrowser {
    return impl.spawnBrowserWithPipes(allocator, argv);
}

/// Start `exe_path` with `argv` (argv[0] included) detached from this process
/// (new session, stdin from the null device, stdout/stderr appended to
/// `log_path`). Does not wait; returns the child pid so long-lived callers can
/// reap it with `hasExited`.
pub fn spawnBackground(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !Pid {
    return impl.spawnBackground(allocator, exe_path, argv, log_path);
}

/// Start `exe_path` with `argv` (argv[0] included) fully detached from this process (new session, stdin from
/// the null device, stdout/stderr appended to `log_path`). Does not wait.
pub fn spawnDetached(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !void {
    return impl.spawnDetached(allocator, exe_path, argv, log_path);
}

/// Set `flag` when the user asks the process to stop (SIGINT/SIGTERM).
pub fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    impl.installStopHandler(flag);
}

/// Separator between entries in `$PATH`.
pub const path_list_separator: u8 = if (is_windows) ';' else ':';
/// Suffix of executable files (`.exe` on Windows).
pub const exe_suffix: []const u8 = if (is_windows) ".exe" else "";

const standard_bin_dirs: []const []const u8 = if (is_windows)
    &.{ "C:\\Program Files\\upx", "C:\\ProgramData\\chocolatey\\bin", "C:\\Users\\Public" }
else
    &.{ "/usr/bin", "/usr/local/bin", "/bin", "/snap/bin", "/opt/homebrew/bin" };

/// Find a command-line tool: the OS's standard binary directories first,
/// then `$PATH`. `name` is given without the `.exe` suffix.
pub fn findExecutable(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    name: []const u8,
) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (standard_bin_dirs) |dir| {
        const full = std.fmt.bufPrint(&buf, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, exe_suffix }) catch continue;
        if (std.Io.Dir.accessAbsolute(io, full, .{})) |_| {
            return try allocator.dupe(u8, full);
        } else |_| {}
    }
    const env = environ orelse return null;
    const path_env = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, path_list_separator);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}{s}", .{ dir, name, exe_suffix }) catch continue;
        if (std.Io.Dir.accessAbsolute(io, full, .{})) |_| {
            return try allocator.dupe(u8, full);
        } else |_| {}
    }
    return null;
}

/// Return the platform cache directory (e.g. $XDG_CACHE_DIR, $XDG_CACHE_HOME, ~/.cache, %LOCALAPPDATA%, ~/Library/Caches).
/// Files here will be reused across app launches or between multiple apps.
pub fn getCacheDir(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (environ.get("XDG_CACHE_DIR")) |v| {
        return try allocator.dupe(u8, v);
    }
    if (environ.get("XDG_CACHE_HOME")) |v| {
        return try allocator.dupe(u8, v);
    }
    if (is_windows) {
        if (environ.get("LOCALAPPDATA")) |appdata| {
            return try allocator.dupe(u8, appdata);
        }
        if (environ.get("APPDATA")) |appdata| {
            return try allocator.dupe(u8, appdata);
        }
        if (environ.get("USERPROFILE")) |home| {
            return try std.fs.path.join(allocator, &[_][]const u8{ home, "AppData", "Local" });
        }
        const tmp = environ.get("TEMP") orelse environ.get("TMP") orelse "C:\\Temp";
        return try allocator.dupe(u8, tmp);
    }
    if (is_macos) {
        const home = environ.get("HOME") orelse "/tmp";
        return try std.fs.path.join(allocator, &[_][]const u8{ home, "Library", "Caches" });
    }
    const home = environ.get("HOME") orelse "/tmp";
    return try std.fs.path.join(allocator, &[_][]const u8{ home, ".cache" });
}

/// Return the platform session temp directory (e.g. $TMPDIR, $XDG_RUNTIME_DIR, /tmp).
/// Files here are valid for this app session and this app session only.
pub fn getTempDir(environ: *const std.process.Environ.Map) []const u8 {
    return tempDirOpt(environ);
}

/// Like `getTempDir`, but accepts a missing environment.
pub fn tempDirOpt(environ: ?*const std.process.Environ.Map) []const u8 {
    if (environ) |env| {
        if (is_windows) {
            if (env.get("TEMP")) |v| return v;
            if (env.get("TMP")) |v| return v;
            if (env.get("LOCALAPPDATA")) |v| return v;
            return "C:\\Temp";
        }
        if (env.get("TMPDIR")) |v| return v;
        if (env.get("XDG_RUNTIME_DIR")) |v| return v;
    }
    return if (is_windows) "C:\\Temp" else "/tmp";
}

/// Per-user application data directory joined with `sub`:
/// `$XDG_DATA_HOME` if set (any OS), else `%LOCALAPPDATA%` (Windows),
/// `~/Library/Application Support` (macOS) or `~/.local/share`.
pub fn userDataDir(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    sub: []const []const u8,
) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    if (environ.get("XDG_DATA_HOME")) |xdg| {
        try parts.append(allocator, xdg);
    } else if (is_windows) {
        if (environ.get("LOCALAPPDATA")) |local| {
            try parts.append(allocator, local);
        } else if (environ.get("APPDATA")) |appdata| {
            try parts.append(allocator, appdata);
        } else if (environ.get("USERPROFILE")) |home| {
            try parts.appendSlice(allocator, &.{ home, "AppData", "Local" });
        } else {
            try parts.append(allocator, environ.get("TEMP") orelse environ.get("TMP") orelse "C:\\Temp");
        }
    } else if (is_macos) {
        try parts.appendSlice(allocator, &.{ environ.get("HOME") orelse "/tmp", "Library", "Application Support" });
    } else {
        try parts.appendSlice(allocator, &.{ environ.get("HOME") orelse "/tmp", ".local", "share" });
    }
    try parts.appendSlice(allocator, sub);
    return std.fs.path.join(allocator, parts.items);
}

test "process: getCacheDir and getTempDir" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    try env_map.put("XDG_CACHE_DIR", "/custom/cache");
    try env_map.put("TMPDIR", "/custom/tmp");

    const cache_dir = try getCacheDir(alloc, &env_map);
    defer alloc.free(cache_dir);
    try std.testing.expectEqualStrings("/custom/cache", cache_dir);

    const tmp_dir = getTempDir(&env_map);
    try std.testing.expectEqualStrings("/custom/tmp", tmp_dir);
}

test "process: userDataDir" {
    if (is_windows or is_macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", "/home/u");
    const a = try userDataDir(alloc, &env_map, &.{ "aerogel", "browser" });
    defer alloc.free(a);
    try std.testing.expectEqualStrings("/home/u/.local/share/aerogel/browser", a);
    try env_map.put("XDG_DATA_HOME", "/x");
    const b = try userDataDir(alloc, &env_map, &.{ "aerogel", "daemon-browser" });
    defer alloc.free(b);
    try std.testing.expectEqualStrings("/x/aerogel/daemon-browser", b);
}

test "process: ExitWaiter runs its callback once, after the child exits" {
    if (is_windows) return error.SkipZigTest;
    const Probe = struct {
        calls: std.atomic.Value(u32) = .init(0),
        fn onExit(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
        }
    };
    var probe: Probe = .{};
    const spawned = try spawnBrowserWithPipes(std.testing.allocator, &.{ "/bin/sh", "-c", "sleep 0.05; exit 3" });
    handle.close(spawned.read_fd);
    handle.close(spawned.write_fd);
    var waiter = try ExitWaiter.start(spawned.pid, &probe, Probe.onExit);
    waiter.join();
    try std.testing.expectEqual(@as(u32, 1), probe.calls.load(.acquire));
    // The waiter reaped the child, so there is nothing left to report.
    try std.testing.expect(hasExited(spawned.pid));
}

test "process: hasExited reaps a finished child" {
    if (is_windows) return error.SkipZigTest;
    const spawned = try spawnBrowserWithPipes(std.testing.allocator, &.{"/bin/true"});
    handle.close(spawned.read_fd);
    handle.close(spawned.write_fd);
    var tries: usize = 0;
    while (!hasExited(spawned.pid) and tries < 200) : (tries += 1) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(hasExited(spawned.pid));
}
