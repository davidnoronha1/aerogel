//! Aerogel's single platform layer.
//!
//! Every OS-specific call in aerogel lives under `src-zig/platform/`. Code
//! outside this directory must not use `std.os.linux`, `std.os.windows`, raw
//! `std.c`/`std.posix` syscalls, `/proc`, or `builtin.os.tag` switches for
//! behavior; it calls the modules re-exported here instead.
//!
//! Each module is a small interface file (`<area>.zig`) that picks a backend at
//! comptime:
//!
//!   - `linux/<area>.zig`   — Linux-specific (eventfd, statx, sendfile,
//!                            copy_file_range, SO_PEERCRED, Landlock, memfd).
//!   - `posix/<area>.zig`   — generic POSIX fallback. macOS and the BSDs use
//!                            it today; a new Unix starts here.
//!   - `windows/<area>.zig` — Windows. Parts that could not be verified return
//!                            `error.Unsupported` instead of guessing.
//!
//! Where a backend has no native mechanism, it falls back to the generic
//! implementation (e.g. pread+write instead of sendfile, a pipe instead of
//! eventfd), so a new OS works on fallbacks first. See `docs/platform.md`.

const builtin = @import("builtin");
/// Human-readable OS name, for log messages only.
pub const os_name: []const u8 = @tagName(builtin.os.tag);

pub const handle = @import("handle.zig");
pub const event = @import("event.zig");
pub const fs = @import("fs.zig");
pub const ipc = @import("ipc.zig");
pub const process = @import("process.zig");
pub const browser = @import("browser.zig");
pub const dynlib = @import("dynlib.zig");
pub const sandbox = @import("sandbox.zig");
pub const shortcuts = @import("shortcuts.zig");
pub const random = @import("random.zig");

/// A pollable OS handle: an fd on POSIX, a HANDLE/SOCKET on Windows.
pub const Handle = handle.Handle;
pub const invalid_handle = handle.invalid;

test {
    _ = handle;
    _ = event;
    _ = fs;
    _ = ipc;
    _ = process;
    _ = browser;
    _ = dynlib;
    _ = sandbox;
    _ = shortcuts;
    _ = random;
    _ = @import("tests.zig");
}
