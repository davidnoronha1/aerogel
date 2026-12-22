const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("../util/log.zig");

// Linux Landlock LSM types and constants (Linux 5.13+)
pub const LANDLOCK_CREATE_RULESET_VERSION: u32 = 1 << 0;

pub const LandlockRulesetAttr = extern struct {
    handled_access_fs: u64,
    handled_access_net: u64 = 0,
    scoped: u64 = 0,
};

pub const LandlockRuleType = enum(u32) {
    path_beneath = 1,
    net_port = 2,
};

pub const LandlockPathBeneathAttr = extern struct {
    allowed_access: u64,
    parent_fd: i32,
};

pub const LandlockNetPortAttr = extern struct {
    allowed_access: u64,
    port: u64,
};

// Filesystem Access Rights
pub const LANDLOCK_ACCESS_FS_EXECUTE: u64 = 1 << 0;
pub const LANDLOCK_ACCESS_FS_WRITE_FILE: u64 = 1 << 1;
pub const LANDLOCK_ACCESS_FS_READ_FILE: u64 = 1 << 2;
pub const LANDLOCK_ACCESS_FS_READ_DIR: u64 = 1 << 3;
pub const LANDLOCK_ACCESS_FS_REMOVE_DIR: u64 = 1 << 4;
pub const LANDLOCK_ACCESS_FS_REMOVE_FILE: u64 = 1 << 5;
pub const LANDLOCK_ACCESS_FS_MAKE_CHAR: u64 = 1 << 6;
pub const LANDLOCK_ACCESS_FS_MAKE_DIR: u64 = 1 << 7;
pub const LANDLOCK_ACCESS_FS_MAKE_REG: u64 = 1 << 8;
pub const LANDLOCK_ACCESS_FS_MAKE_SOCK: u64 = 1 << 9;
pub const LANDLOCK_ACCESS_FS_MAKE_FIFO: u64 = 1 << 10;
pub const LANDLOCK_ACCESS_FS_MAKE_BLOCK: u64 = 1 << 11;
pub const LANDLOCK_ACCESS_FS_MAKE_SYM: u64 = 1 << 12;
pub const LANDLOCK_ACCESS_FS_REFER: u64 = 1 << 13;
pub const LANDLOCK_ACCESS_FS_TRUNCATE: u64 = 1 << 14;

// Network Access Rights (Linux 6.7+)
pub const LANDLOCK_ACCESS_NET_BIND_TCP: u64 = 1 << 0;
pub const LANDLOCK_ACCESS_NET_CONNECT_TCP: u64 = 1 << 1;

pub const PR_SET_NO_NEW_PRIVS: u32 = 38;

pub const SandboxFsDisk = struct {
    allowRead: ?[][]const u8 = null,
    allowWrite: ?[][]const u8 = null,
};

pub const SandboxNetDisk = struct {
    allowConnect: ?bool = null,
    allowBind: ?bool = null,
};

pub const SandboxDisk = struct {
    enabled: ?bool = null,
    allowSubprocess: ?bool = null,
    filesystem: ?SandboxFsDisk = null,
    network: ?SandboxNetDisk = null,
};

pub const SandboxFsConfig = struct {
    allowRead: ?[]const []const u8 = null,
    allowWrite: ?[]const []const u8 = null,
};

pub const SandboxNetConfig = struct {
    allowConnect: bool = false,
    allowBind: bool = false,
};

pub const SandboxConfig = struct {
    enabled: bool = false,
    allowSubprocess: bool = false,
    filesystem: SandboxFsConfig = .{},
    network: SandboxNetConfig = .{},
};

pub fn isLandlockSupported() bool {
    if (builtin.os.tag != .linux) return false;
    const linux = std.os.linux;
    const res = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    const ver = @as(isize, @bitCast(res));
    return ver > 0;
}

pub fn getLandlockAbiVersion() i32 {
    if (builtin.os.tag != .linux) return -1;
    const linux = std.os.linux;
    const res = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    return @intCast(@as(isize, @bitCast(res)));
}

/// Applies Landlock sandbox restriction to the calling thread and its child threads.
/// On non-Linux platforms or kernels without Landlock, logs a notice and returns successfully.
pub fn applySandbox(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: SandboxConfig,
    base_allowed_paths: ?[]const []const u8,
    working_dir: ?[]const u8,
) !void {
    if (!config.enabled) return;

    if (builtin.os.tag != .linux) {
        log_mod.logger.warn("[SECURITY WARNING] Syscall & Landlock sandboxing is only supported on Linux (feature requested in config but inactive on {s})", .{@tagName(builtin.os.tag)});
        return;
    }

    const abi_version = getLandlockAbiVersion();
    if (abi_version <= 0) {
        log_mod.logger.warn("[SECURITY WARNING] Linux kernel does not support Landlock LSM (kernel < 5.13 or CONFIG_SECURITY_LANDLOCK disabled; syscall sandboxing inactive)", .{});
        return;
    }

    const linux = std.os.linux;

    // 1. Prevent privilege escalation (mandatory for Landlock)
    const p_res = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (p_res != 0) {
        log_mod.logger.err("Failed to set PR_SET_NO_NEW_PRIVS for sandbox: {d}", .{p_res});
        return error.SandboxInitFailed;
    }

    // 2. Define handled filesystem access
    var handled_fs: u64 = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;

    if (!config.allowSubprocess) {
        // Handling execute without rules completely denies execve / subprocess execution
        handled_fs |= LANDLOCK_ACCESS_FS_EXECUTE;
    }

    handled_fs |= LANDLOCK_ACCESS_FS_WRITE_FILE |
        LANDLOCK_ACCESS_FS_MAKE_REG |
        LANDLOCK_ACCESS_FS_MAKE_DIR |
        LANDLOCK_ACCESS_FS_REMOVE_FILE |
        LANDLOCK_ACCESS_FS_REMOVE_DIR |
        LANDLOCK_ACCESS_FS_TRUNCATE;

    var handled_net: u64 = 0;
    if (abi_version >= 4) {
        if (!config.network.allowConnect) {
            handled_net |= LANDLOCK_ACCESS_NET_CONNECT_TCP;
        }
        if (!config.network.allowBind) {
            handled_net |= LANDLOCK_ACCESS_NET_BIND_TCP;
        }
    }

    const attr = LandlockRulesetAttr{
        .handled_access_fs = handled_fs,
        .handled_access_net = handled_net,
        .scoped = 0,
    };

    const ruleset_res = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), @sizeOf(LandlockRulesetAttr), 0);
    if (@as(isize, @bitCast(ruleset_res)) < 0) {
        log_mod.logger.err("landlock_create_ruleset failed with errno: {d}", .{@as(isize, @bitCast(ruleset_res))});
        return error.SandboxInitFailed;
    }
    const ruleset_fd: i32 = @intCast(ruleset_res);
    defer _ = linux.close(ruleset_fd);

    // 3. Resolve and add read-allowed paths
    var read_paths = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (read_paths.items) |p| allocator.free(p);
        read_paths.deinit();
    }

    if (working_dir) |wd| {
        if (std.fs.path.resolve(allocator, &[_][]const u8{wd})) |abs_wd| {
            try read_paths.append(abs_wd);
        } else |_| {}
    }

    if (base_allowed_paths) |paths| {
        for (paths) |p| {
            const abs_p = if (working_dir != null and !std.fs.path.isAbsolute(p))
                std.fs.path.resolve(allocator, &[_][]const u8{ working_dir.?, p })
            else
                std.fs.path.resolve(allocator, &[_][]const u8{p});
            if (abs_p) |resolved| {
                try read_paths.append(resolved);
            } else |_| {}
        }
    }

    if (config.filesystem.allowRead) |paths| {
        for (paths) |p| {
            const abs_p = if (working_dir != null and !std.fs.path.isAbsolute(p))
                std.fs.path.resolve(allocator, &[_][]const u8{ working_dir.?, p })
            else
                std.fs.path.resolve(allocator, &[_][]const u8{p});
            if (abs_p) |resolved| {
                try read_paths.append(resolved);
            } else |_| {}
        }
    }

    const read_access: u64 = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;

    for (read_paths.items) |rp| {
        var null_term_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (rp.len < std.fs.max_path_bytes) {
            @memcpy(null_term_buf[0..rp.len], rp);
            null_term_buf[rp.len] = 0;
            const c_path: [*:0]const u8 = @ptrCast(&null_term_buf[0]);
            const dir_fd = linux.open(c_path, .{ .ACCMODE = .RDONLY }, 0);
            if (dir_fd >= 0) {
                defer _ = linux.close(@intCast(dir_fd));
                const path_attr = LandlockPathBeneathAttr{
                    .allowed_access = read_access,
                    .parent_fd = @intCast(dir_fd),
                };
                _ = linux.syscall4(.landlock_add_rule, @as(usize, @bitCast(@as(isize, ruleset_fd))), @intFromEnum(LandlockRuleType.path_beneath), @intFromPtr(&path_attr), 0);
            }
        }
    }

    // 4. Resolve and add write-allowed paths
    if (config.filesystem.allowWrite) |wpaths| {
        const write_access: u64 = read_access |
            LANDLOCK_ACCESS_FS_WRITE_FILE |
            LANDLOCK_ACCESS_FS_MAKE_REG |
            LANDLOCK_ACCESS_FS_MAKE_DIR |
            LANDLOCK_ACCESS_FS_REMOVE_FILE |
            LANDLOCK_ACCESS_FS_REMOVE_DIR |
            LANDLOCK_ACCESS_FS_TRUNCATE;

        for (wpaths) |wp| {
            const abs_wp = (if (working_dir != null and !std.fs.path.isAbsolute(wp))
                std.fs.path.resolve(allocator, &[_][]const u8{ working_dir.?, wp })
            else
                std.fs.path.resolve(allocator, &[_][]const u8{wp})) catch continue;
            defer allocator.free(abs_wp);

            var null_term_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            if (abs_wp.len < std.fs.max_path_bytes) {
                @memcpy(null_term_buf[0..abs_wp.len], abs_wp);
                null_term_buf[abs_wp.len] = 0;
                const c_path: [*:0]const u8 = @ptrCast(&null_term_buf[0]);
                const dir_fd = linux.open(c_path, .{ .ACCMODE = .RDONLY }, 0);
                if (dir_fd >= 0) {
                    defer _ = linux.close(@intCast(dir_fd));
                    const path_attr = LandlockPathBeneathAttr{
                        .allowed_access = write_access,
                        .parent_fd = @intCast(dir_fd),
                    };
                    _ = linux.syscall4(.landlock_add_rule, @as(usize, @bitCast(@as(isize, ruleset_fd))), @intFromEnum(LandlockRuleType.path_beneath), @intFromPtr(&path_attr), 0);
                }
            }
        }
    }

    // 5. Apply restriction to calling thread
    const rest_res = linux.syscall2(.landlock_restrict_self, @as(usize, @bitCast(@as(isize, ruleset_fd))), 0);
    if (@as(isize, @bitCast(rest_res)) < 0) {
        log_mod.logger.err("landlock_restrict_self failed with errno: {d}", .{@as(isize, @bitCast(rest_res))});
        return error.SandboxApplyFailed;
    }

    _ = io;
    log_mod.logger.info("Landlock sandbox successfully engaged for worker thread (ABI v{d})", .{abi_version});
}

test "landlock sandbox: detects ABI and blocks disallowed access" {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;

    if (!isLandlockSupported()) return;

    const pid = linux.fork();
    if (pid == 0) {
        const config = SandboxConfig{
            .enabled = true,
            .allowSubprocess = false,
            .filesystem = .{
                .allowRead = &[_][]const u8{"/tmp"},
            },
            .network = .{},
        };

        const io = std.testing.io;
        applySandbox(std.testing.allocator, io, config, null, "/tmp") catch {
            linux.exit_group(1);
        };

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
