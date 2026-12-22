//! Per-thread sandboxing of native-module worker threads.
//!
//! | Linux                                   | everything else                          |
//! |-----------------------------------------|------------------------------------------|
//! | Landlock (PR_SET_NO_NEW_PRIVS + ruleset)| none: `apply` reports `.unsupported_os`  |
//!
//! A backend without a real sandbox never pretends: `apply` returns an
//! outcome the caller logs as a security warning.

const std = @import("std");
const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .linux => @import("linux/sandbox.zig"),
    else => @import("none/sandbox.zig"),
};

/// Name of the mechanism, for logs ("Landlock" or "none").
pub const mechanism: []const u8 = impl.mechanism;
/// Whether this OS has a sandbox backend at all (comptime).
pub const available: bool = impl.available;

/// What the sandbox should allow. Paths must be absolute.
pub const Policy = struct {
    allow_subprocess: bool = false,
    allow_connect: bool = false,
    allow_bind: bool = false,
    read_paths: []const []const u8 = &.{},
    write_paths: []const []const u8 = &.{},
};

pub const Outcome = union(enum) {
    /// Restrictions are active on the calling thread (and threads it spawns).
    applied: struct { abi: i32 },
    /// The OS has no sandbox backend in aerogel.
    unsupported_os,
    /// The OS has one, but this kernel/configuration lacks it.
    unsupported_kernel,
};

/// The sandbox ABI version available at runtime (<= 0 if none).
pub fn abiVersion() i32 {
    return impl.abiVersion();
}

pub fn isSupported() bool {
    return abiVersion() > 0;
}

/// Restrict the calling thread according to `policy`.
pub fn apply(policy: Policy) !Outcome {
    return impl.apply(policy);
}
