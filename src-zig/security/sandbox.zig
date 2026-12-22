//! App sandbox configuration and the portable entry point that applies it.
//! The OS mechanism (Landlock on Linux, nothing elsewhere) lives in
//! `platform/sandbox.zig`; this file only resolves paths and logs.

const std = @import("std");
const log_mod = @import("../util/log.zig");
const platform = @import("../platform/platform.zig");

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
    return platform.sandbox.isSupported();
}

pub fn getLandlockAbiVersion() i32 {
    return platform.sandbox.abiVersion();
}

fn appendResolved(
    allocator: std.mem.Allocator,
    list: *std.array_list.Managed([]const u8),
    working_dir: ?[]const u8,
    p: []const u8,
) !void {
    const abs_p = if (working_dir != null and !std.fs.path.isAbsolute(p))
        std.fs.path.resolve(allocator, &[_][]const u8{ working_dir.?, p })
    else
        std.fs.path.resolve(allocator, &[_][]const u8{p});
    if (abs_p) |resolved| {
        try list.append(resolved);
    } else |_| {}
}

/// Applies the OS sandbox to the calling thread and its child threads.
/// Where the OS (or kernel) has no sandbox, logs a security warning and
/// returns successfully: it never claims a sandbox that is not active.
pub fn applySandbox(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: SandboxConfig,
    base_allowed_paths: ?[]const []const u8,
    working_dir: ?[]const u8,
    extra_read: []const []const u8,
    extra_write: []const []const u8,
) !void {
    _ = io;
    if (!config.enabled) return;

    if (!platform.sandbox.available) {
        log_mod.logger.warn("[SECURITY WARNING] Syscall & Landlock sandboxing is only supported on Linux (feature requested in config but inactive on {s})", .{platform.os_name});
        return;
    }
    if (platform.sandbox.abiVersion() <= 0) {
        log_mod.logger.warn("[SECURITY WARNING] Linux kernel does not support Landlock LSM (kernel < 5.13 or CONFIG_SECURITY_LANDLOCK disabled; syscall sandboxing inactive)", .{});
        return;
    }

    var read_paths = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (read_paths.items) |p| allocator.free(p);
        read_paths.deinit();
    }
    var write_paths = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (write_paths.items) |p| allocator.free(p);
        write_paths.deinit();
    }

    if (working_dir) |wd| {
        if (std.fs.path.resolve(allocator, &[_][]const u8{wd})) |abs_wd| {
            try read_paths.append(abs_wd);
        } else |_| {}
    }
    if (base_allowed_paths) |paths| {
        for (paths) |p| try appendResolved(allocator, &read_paths, working_dir, p);
    }
    if (config.filesystem.allowRead) |paths| {
        for (paths) |p| try appendResolved(allocator, &read_paths, working_dir, p);
    }
    if (config.filesystem.allowWrite) |paths| {
        for (paths) |p| try appendResolved(allocator, &write_paths, working_dir, p);
    }
    // Absolute, already-canonical roots of the built-in filesystem capability.
    for (extra_read) |p| try read_paths.append(try allocator.dupe(u8, p));
    for (extra_write) |p| try write_paths.append(try allocator.dupe(u8, p));

    const outcome = try platform.sandbox.apply(.{
        .allow_subprocess = config.allowSubprocess,
        .allow_connect = config.network.allowConnect,
        .allow_bind = config.network.allowBind,
        .read_paths = read_paths.items,
        .write_paths = write_paths.items,
    });
    switch (outcome) {
        .applied => |a| log_mod.logger.info("Landlock sandbox successfully engaged for worker thread (ABI v{d})", .{a.abi}),
        .unsupported_os => log_mod.logger.warn("[SECURITY WARNING] Syscall & Landlock sandboxing is only supported on Linux (feature requested in config but inactive on {s})", .{platform.os_name}),
        .unsupported_kernel => log_mod.logger.warn("[SECURITY WARNING] Linux kernel does not support Landlock LSM (kernel < 5.13 or CONFIG_SECURITY_LANDLOCK disabled; syscall sandboxing inactive)", .{}),
    }
}
