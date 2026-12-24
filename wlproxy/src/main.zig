//! md-layer-proxy entry point.
//!
//! Usage: md-layer-proxy [--config FILE | --control PATH] [--log] -- COMMAND ARGS...
//!
//! Forks the proxy loop into a child process and execs COMMAND in the original
//! process so COMMAND keeps the caller's PID, signals, exit status, and all
//! inherited file descriptors (such as aerogel's --remote-debugging-pipe).
//! The proxy closes all inherited FDs it does not own so the remote end sees
//! EOF when COMMAND exits.

const std = @import("std");
const linux = std.os.linux;
const config_mod = @import("config.zig");
const io = @import("io.zig");

const usage =
    \\Usage: md-layer-proxy [--config FILE | --control PATH] [--log] -- COMMAND ARGS...
    \\
    \\Options:
    \\  --config FILE   Widget rules (JSON, see README.md)
    \\  --control PATH  Register widgets and dialogs at runtime via a datagram socket
    \\  --log           Log proxy activity and translations to stderr
    \\  -h, --help      Show this help
    \\
;

fn readWholeFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &buf);
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..n]);
        if (out.items.len > 4 * 1024 * 1024) return error.ConfigTooLarge;
    }
    return out.toOwnedSlice(alloc);
}

/// A copy of the environment with WAYLAND_DISPLAY, which must be set, replaced.
fn buildEnvWithDisplay(
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    display_name: []const u8,
) ![*:null]const ?[*:0]const u8 {
    const new_entry = try std.fmt.allocPrintSentinel(alloc, "WAYLAND_DISPLAY={s}", .{display_name}, 0);
    const list = try alloc.dupeSentinel(?[*:0]const u8, environ.block.slice, null);
    for (list) |*entry| {
        if (std.mem.startsWith(u8, std.mem.span(entry.*.?), "WAYLAND_DISPLAY=")) entry.* = new_entry.ptr;
    }
    return list.ptr;
}

fn execCommandInPath(
    alloc: std.mem.Allocator,
    cmd_argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    path_env: []const u8,
) noreturn {
    const cmd_z = cmd_argv[0].?;
    const cmd = std.mem.span(cmd_z);
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        const rc = linux.execve(cmd_z, cmd_argv, envp);
        const e = linux.errno(rc);
        io.logStderrFmt("execve '{s}' failed: {s}", .{ cmd, @tagName(e) });
        linux.exit(if (e == .ACCES) 126 else 127);
    }

    var saw_eacces = false;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_raw| {
        const dir = if (dir_raw.len == 0) "." else dir_raw;
        const candidate = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, cmd }, 0) catch continue;
        const rc = linux.execve(candidate.ptr, cmd_argv, envp);
        const e = linux.errno(rc);
        if (e == .ACCES) {
            saw_eacces = true;
        } else if (e != .NOENT and e != .NOTDIR) {
            io.logStderrFmt("execve '{s}' failed: {s}", .{ candidate, @tagName(e) });
            linux.exit(126);
        }
    }
    io.logStderrFmt("command not found: {s}", .{cmd});
    linux.exit(if (saw_eacces) 126 else 127);
}

fn redirectFdToDevNull(target_fd: linux.fd_t) void {
    const rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        _ = linux.close(target_fd);
        return;
    }
    const null_fd: linux.fd_t = @intCast(rc);
    if (null_fd != target_fd) {
        _ = linux.dup2(null_fd, target_fd);
        _ = linux.close(null_fd);
    }
}

/// Close every open file descriptor >= 3 except those listed in `keep` (-1 entries are ignored).
fn closeUnownedFds(keep: []linux.fd_t) void {
    std.mem.sort(linux.fd_t, keep, {}, std.sort.asc(linux.fd_t));

    const max_fd: linux.fd_t = std.math.maxInt(i32);
    var first: linux.fd_t = 3;
    for (keep) |fd| {
        if (fd > first) {
            _ = linux.close_range(first, fd - 1, .{ .UNSHARE = false, .CLOEXEC = false });
        }
        if (fd >= first) {
            first = fd + 1;
        }
    }
    if (first < max_fd) {
        _ = linux.close_range(first, max_fd, .{ .UNSHARE = false, .CLOEXEC = false });
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    const alloc = std.heap.page_allocator;

    const argv_vec = init.args.vector;

    var control_path: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var log_enabled = false;
    var record_dir: ?[]const u8 = null;
    var cmd_idx: ?usize = null;

    var i: usize = 1;
    while (i < argv_vec.len) : (i += 1) {
        const arg = std.mem.span(argv_vec[i]);
        if (std.mem.eql(u8, arg, "--")) {
            cmd_idx = i + 1;
            break;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            io.writeAllFd(2, usage);
            linux.exit(0);
        } else if (std.mem.eql(u8, arg, "--log")) {
            log_enabled = true;
        } else if (std.mem.eql(u8, arg, "--control")) {
            i += 1;
            if (i >= argv_vec.len or control_path != null) {
                io.logStderr("--control requires one path");
                linux.exit(2);
            }
            control_path = std.mem.span(argv_vec[i]);
        } else if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= argv_vec.len) {
                io.logStderr("--config requires a path");
                linux.exit(2);
            }
            config_path = std.mem.span(argv_vec[i]);
        } else if (std.mem.eql(u8, arg, "--record")) {
            // Hidden option for capturing raw Wayland binary test fixtures.
            i += 1;
            if (i >= argv_vec.len) {
                io.logStderr("--record requires a directory");
                linux.exit(2);
            }
            record_dir = std.mem.span(argv_vec[i]);
        } else {
            io.logStderrFmt("unknown option: {s}", .{arg});
            io.writeAllFd(2, usage);
            linux.exit(2);
        }
    }

    const start_idx = cmd_idx orelse {
        io.writeAllFd(2, usage);
        linux.exit(2);
    };
    if (start_idx >= argv_vec.len) {
        io.writeAllFd(2, usage);
        linux.exit(2);
    }

    const runtime_dir = init.environ.getPosix("XDG_RUNTIME_DIR") orelse {
        io.logStderr("XDG_RUNTIME_DIR is not set");
        linux.exit(1);
    };
    const orig_display = init.environ.getPosix("WAYLAND_DISPLAY") orelse {
        io.logStderr("WAYLAND_DISPLAY is not set");
        linux.exit(1);
    };

    var upstream_path_buf: [256]u8 = undefined;
    const upstream_path = if (std.mem.startsWith(u8, orig_display, "/"))
        orig_display
    else
        std.fmt.bufPrint(&upstream_path_buf, "{s}/{s}", .{ runtime_dir, orig_display }) catch {
            io.logStderr("upstream WAYLAND_DISPLAY path too long");
            linux.exit(1);
        };

    if (control_path != null and config_path != null) {
        io.logStderr("choose --control or --config");
        linux.exit(2);
    }
    var cfg = if (config_path) |cp| blk: {
        const text = readWholeFile(alloc, cp) catch |err| {
            io.logStderrFmt("failed to read config '{s}': {s}", .{ cp, @errorName(err) });
            linux.exit(1);
        };
        defer alloc.free(text);
        var err_buf: config_mod.Config.ErrBuf = .{};
        break :blk config_mod.Config.parse(alloc, text, &err_buf) catch |err| {
            if (err_buf.len > 0) {
                io.logStderrFmt("failed to parse config '{s}': {s}", .{ cp, err_buf.slice() });
            } else {
                io.logStderrFmt("failed to parse config '{s}': {s}", .{ cp, @errorName(err) });
            }
            linux.exit(1);
        };
    } else if (control_path) |path| config_mod.Config.dynamic(alloc, path) else config_mod.Config.empty(alloc);
    defer cfg.deinit();

    const listen = io.createListenSocket(runtime_dir) catch |err| {
        io.logStderrFmt("failed to create listening socket in '{s}': {s}", .{ runtime_dir, @errorName(err) });
        linux.exit(1);
    };

    // Bind before exec so the first registration can be sent immediately.
    const control_fd = if (cfg.controlPath()) |path| io.createControlSocket(path) catch |err| blk: {
        io.logStderrFmt("control socket '{s}': {s}", .{ path, @errorName(err) });
        if (control_path == null) break :blk @as(linux.fd_t, -1);
        listen.cleanupFiles();
        listen.close();
        linux.exit(1);
    } else -1;

    const cmd_pid: linux.pid_t = linux.getpid();
    var pidfd: linux.fd_t = -1;
    const pidfd_rc = linux.pidfd_open(cmd_pid, 0);
    if (linux.errno(pidfd_rc) == .SUCCESS) {
        pidfd = @intCast(pidfd_rc); // always close-on-exec
    }

    const fork_rc = linux.fork();
    const fork_e = linux.errno(fork_rc);
    if (fork_e != .SUCCESS) {
        io.logStderrFmt("fork failed: {s}", .{@tagName(fork_e)});
        listen.cleanupFiles();
        listen.close();
        if (control_fd >= 0) io.closeControlSocket(control_fd, cfg.controlPath().?);
        if (pidfd >= 0) _ = linux.close(pidfd);
        linux.exit(1);
    }

    if (fork_rc == 0) {
        // Child: run the proxy loop.
        _ = linux.setsid();

        // Do not hold stdin/stdout (or any extra inherited FDs like 3 & 4) open.
        redirectFdToDevNull(0);
        redirectFdToDevNull(1);
        var keep = [_]linux.fd_t{ listen.listen_fd, listen.lock_fd, pidfd, control_fd };
        closeUnownedFds(&keep);

        io.runProxy(alloc, .{
            .listen = &listen,
            .upstream_path = upstream_path,
            .config = &cfg,
            .control_fd = control_fd,
            .pidfd = pidfd,
            .cmd_pid = cmd_pid,
            .log = log_enabled,
            .record_dir = record_dir,
        });
        linux.exit(0);
    }

    if (control_fd >= 0) _ = linux.close(control_fd);
    // Parent: keep original PID and all inherited FDs, update WAYLAND_DISPLAY, exec COMMAND.
    listen.close();
    if (pidfd >= 0) _ = linux.close(pidfd);

    const new_envp = buildEnvWithDisplay(alloc, init.environ, listen.displayName()) catch {
        io.logStderr("out of memory building environment");
        linux.exit(1);
    };
    const cmd_argv: [*:null]const ?[*:0]const u8 = @ptrCast(argv_vec[start_idx..].ptr);
    execCommandInPath(alloc, cmd_argv, new_envp, init.environ.getPosix("PATH") orelse "/bin:/usr/bin");
}
