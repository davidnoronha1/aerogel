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

const std = @import("std");
const builtin = @import("builtin");

/// Which backend family is compiled in. Informational (logging, docs, tests).
pub const Backend = enum { linux, posix, windows };
pub const backend: Backend = switch (builtin.os.tag) {
    .linux => .linux,
    .windows => .windows,
    else => .posix,
};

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

// ---------------------------------------------------------------------------
// Re-exports kept for the API that used to live in `util/platform.zig`.
// ---------------------------------------------------------------------------
pub const BrowserEngine = browser.BrowserEngine;
pub const BrowserInfo = browser.BrowserInfo;
pub const findBrowser = browser.findBrowser;
pub const resolveFirefoxProfileDir = browser.resolveFirefoxProfileDir;

pub const SpawnedBrowser = process.SpawnedBrowser;
pub const spawnBrowserWithPipes = process.spawnBrowserWithPipes;
pub const getCacheDir = process.getCacheDir;
pub const getTempDir = process.getTempDir;

pub const ShortcutOptions = shortcuts.ShortcutOptions;
pub const getShortcutFolder = shortcuts.getShortcutFolder;
pub const getShortcutPath = shortcuts.getShortcutPath;
pub const shortcutExists = shortcuts.shortcutExists;
pub const deleteShortcut = shortcuts.deleteShortcut;
pub const createShortcut = shortcuts.createShortcut;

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
