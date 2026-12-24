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
};

/// Spawn a Chromium-family browser with `--remote-debugging-pipe`: the child
/// reads CDP from fd 3 and writes to fd 4. Returns our ends of both pipes.
pub fn spawnBrowserWithPipes(allocator: std.mem.Allocator, argv: []const []const u8) !SpawnedBrowser {
    return impl.spawnBrowserWithPipes(allocator, argv);
}

/// Start `exe_path` with `argv` (argv[0] included) detached from this process
/// (new session, stdin from the null device, stdout/stderr appended to
/// `log_path`). Does not wait; returns the child pid so long-lived callers can
/// reap it with `hasExited` (a launcher that exits at once leaves it to init).
pub fn spawnBackground(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !Pid {
    return impl.spawnBackground(allocator, exe_path, argv, log_path);
}

/// Set `flag` when the user asks the process to stop (SIGINT/SIGTERM).
pub fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    impl.installStopHandler(flag);
}

/// Directories programs are usually installed in, in the format of `$PATH`.
const standard_path: []const u8 = if (is_windows)
    "C:\\Program Files\\upx;C:\\ProgramData\\chocolatey\\bin;C:\\Users\\Public"
else
    "/usr/bin:/usr/local/bin:/bin:/snap/bin:/opt/homebrew/bin";

pub const FindProgramError = error{ NotFound, NotExecutable, OutOfMemory };

/// The absolute path of a program: `name` itself if it has a separator in it, otherwise the first
/// file of that name in the directories of `path` (the value of `$PATH`; null if it is unset).
pub fn findProgram(allocator: std.mem.Allocator, io: std.Io, path: ?[]const u8, name: []const u8) FindProgramError![]u8 {
    if (name.len == 0) return error.NotFound;
    if (std.mem.indexOfAny(u8, name, &.{ '/', std.fs.path.sep }) != null) return executableIn(allocator, io, "", name);

    var result: FindProgramError = error.NotFound;
    var dirs = std.mem.tokenizeScalar(u8, path orelse "", std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        return executableIn(allocator, io, dir, name) catch |err| switch (err) {
            error.NotFound => continue,
            error.NotExecutable => {
                result = err;
                continue;
            },
            error.OutOfMemory => return err,
        };
    }
    return result;
}

/// Like `findProgram`, looking in the OS's usual directories first.
pub fn findInstalledProgram(allocator: std.mem.Allocator, io: std.Io, path: ?[]const u8, name: []const u8) FindProgramError![]u8 {
    return findProgram(allocator, io, standard_path, name) catch findProgram(allocator, io, path, name);
}

fn executableIn(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) FindProgramError![]u8 {
    const suffix = if (is_windows and !std.ascii.endsWithIgnoreCase(name, ".exe")) ".exe" else "";
    const given = try std.mem.concat(allocator, u8, &.{ dir, if (dir.len > 0) std.fs.path.sep_str else "", name, suffix });
    defer allocator.free(given);
    const cwd = std.process.currentPathAlloc(io, allocator) catch return error.NotFound;
    defer allocator.free(cwd);
    const full = try std.fs.path.resolve(allocator, &.{ cwd, given });
    errdefer allocator.free(full);

    const stat = std.Io.Dir.cwd().statFile(io, full, .{}) catch return error.NotFound;
    if (stat.kind == .directory) return error.NotExecutable;
    std.Io.Dir.cwd().access(io, full, .{ .execute = true }) catch return error.NotExecutable;
    return full;
}

/// Return the platform session temp directory (e.g. $TMPDIR, $XDG_RUNTIME_DIR, /tmp).
/// Files here are valid for this app session and this app session only.
pub fn getTempDir(environ: ?*const std.process.Environ.Map) []const u8 {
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

test "process: findProgram" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, std.posix.mode_t }{ .{ "good.exe", 0o755 }, .{ "noexec.exe", 0o644 } }) |file| {
        const name, const mode = file;
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        try tmp.dir.setFilePermissions(io, name, .fromMode(mode), .{});
    }
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const path = try std.fmt.allocPrint(alloc, "/nowhere{c}{c}{s}", .{ std.fs.path.delimiter, std.fs.path.delimiter, dir });
    defer alloc.free(path);

    const good = try findProgram(alloc, io, path, "good.exe");
    defer alloc.free(good);
    try std.testing.expect(std.mem.startsWith(u8, good, dir));
    // A path is taken as it is, whatever `$PATH` says.
    const same = try findProgram(alloc, io, null, good);
    defer alloc.free(same);
    try std.testing.expectEqualStrings(good, same);

    try std.testing.expectError(error.NotExecutable, findProgram(alloc, io, path, "noexec.exe"));
    try std.testing.expectError(error.NotExecutable, findProgram(alloc, io, null, dir));
    try std.testing.expectError(error.NotFound, findProgram(alloc, io, path, "missing.exe"));
    try std.testing.expectError(error.NotFound, findProgram(alloc, io, null, "good.exe"));
}

test "process: getTempDir" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    try env_map.put("TMPDIR", "/custom/tmp");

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
