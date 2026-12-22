//! Linux Landlock LSM sandbox (Linux 5.13+; network rules from ABI 4).

const std = @import("std");
const linux = std.os.linux;
const sandbox = @import("../sandbox.zig");
const log_mod = @import("../../util/log.zig");

pub const mechanism: []const u8 = "Landlock";
pub const available = true;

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

// Filesystem Access Rights
pub const LANDLOCK_ACCESS_FS_EXECUTE: u64 = 1 << 0;
pub const LANDLOCK_ACCESS_FS_WRITE_FILE: u64 = 1 << 1;
pub const LANDLOCK_ACCESS_FS_READ_FILE: u64 = 1 << 2;
pub const LANDLOCK_ACCESS_FS_READ_DIR: u64 = 1 << 3;
pub const LANDLOCK_ACCESS_FS_REMOVE_DIR: u64 = 1 << 4;
pub const LANDLOCK_ACCESS_FS_REMOVE_FILE: u64 = 1 << 5;
pub const LANDLOCK_ACCESS_FS_MAKE_DIR: u64 = 1 << 7;
pub const LANDLOCK_ACCESS_FS_MAKE_REG: u64 = 1 << 8;
pub const LANDLOCK_ACCESS_FS_TRUNCATE: u64 = 1 << 14;

// Network Access Rights (Linux 6.7+)
pub const LANDLOCK_ACCESS_NET_BIND_TCP: u64 = 1 << 0;
pub const LANDLOCK_ACCESS_NET_CONNECT_TCP: u64 = 1 << 1;

pub const PR_SET_NO_NEW_PRIVS: u32 = 38;

pub fn abiVersion() i32 {
    const res = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    return @intCast(@as(isize, @bitCast(res)));
}

fn addPathRule(ruleset_fd: i32, path: []const u8, access: u64) void {
    var null_term_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= std.fs.max_path_bytes) return;
    @memcpy(null_term_buf[0..path.len], path);
    null_term_buf[path.len] = 0;
    const c_path: [*:0]const u8 = @ptrCast(&null_term_buf[0]);
    const dir_fd = linux.open(c_path, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(dir_fd)) < 0) return;
    defer _ = linux.close(@intCast(dir_fd));
    const path_attr = LandlockPathBeneathAttr{
        .allowed_access = access,
        .parent_fd = @intCast(dir_fd),
    };
    _ = linux.syscall4(.landlock_add_rule, @as(usize, @bitCast(@as(isize, ruleset_fd))), @backingInt(LandlockRuleType.path_beneath), @intFromPtr(&path_attr), 0);
}

pub fn apply(policy: sandbox.Policy) !sandbox.Outcome {
    const abi_version = abiVersion();
    if (abi_version <= 0) return .unsupported_kernel;

    // 1. Prevent privilege escalation (mandatory for Landlock)
    const p_res = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (p_res != 0) {
        log_mod.logger.err("Failed to set PR_SET_NO_NEW_PRIVS for sandbox: {d}", .{p_res});
        return error.SandboxInitFailed;
    }

    // 2. Define handled filesystem access
    var handled_fs: u64 = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
    if (!policy.allow_subprocess) {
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
        if (!policy.allow_connect) handled_net |= LANDLOCK_ACCESS_NET_CONNECT_TCP;
        if (!policy.allow_bind) handled_net |= LANDLOCK_ACCESS_NET_BIND_TCP;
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

    // 3. Read-allowed paths
    const read_access: u64 = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
    for (policy.read_paths) |rp| addPathRule(ruleset_fd, rp, read_access);

    // 4. Write-allowed paths
    const write_access: u64 = read_access |
        LANDLOCK_ACCESS_FS_WRITE_FILE |
        LANDLOCK_ACCESS_FS_MAKE_REG |
        LANDLOCK_ACCESS_FS_MAKE_DIR |
        LANDLOCK_ACCESS_FS_REMOVE_FILE |
        LANDLOCK_ACCESS_FS_REMOVE_DIR |
        LANDLOCK_ACCESS_FS_TRUNCATE;
    for (policy.write_paths) |wp| addPathRule(ruleset_fd, wp, write_access);

    // 5. Apply restriction to calling thread
    const rest_res = linux.syscall2(.landlock_restrict_self, @as(usize, @bitCast(@as(isize, ruleset_fd))), 0);
    if (@as(isize, @bitCast(rest_res)) < 0) {
        log_mod.logger.err("landlock_restrict_self failed with errno: {d}", .{@as(isize, @bitCast(rest_res))});
        return error.SandboxApplyFailed;
    }
    return .{ .applied = .{ .abi = abi_version } };
}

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
