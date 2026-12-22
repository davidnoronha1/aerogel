//! Filesystem primitives that the portable `std.Io` API does not cover:
//! no-follow opens, file identity, positional reads, sliced send-file,
//! atomic replace with durable sync, range copies, and private directories.
//!
//! | Piece            | Linux                 | posix (macOS/BSD)              | Windows     | Generic fallback      |
//! |------------------|-----------------------|--------------------------------|-------------|-----------------------|
//! | file identity    | statx dev+inode       | fstat dev+inode                | unsupported | fstat                 |
//! | send file slice  | sendfile              | BSD sendfile (macOS/FreeBSD)   | unsupported | pread + write         |
//! | read-ahead hint  | posix_fadvise         | no-op                          | no-op       | no-op                 |
//! | copy range       | copy_file_range       | copy_file_range on FreeBSD     | unsupported | pread + write         |
//! | atomic save      | rename + fsync        | rename + F_FULLFSYNC on macOS  | unsupported | rename + fsync        |
//! | private dir      | O_NOFOLLOW + statx    | O_NOFOLLOW + fstat             | unsupported | O_NOFOLLOW + fstat    |
//!
//! Windows: volume serial + file index identity, TransmitFile and
//! ReplaceFileW/MoveFileExW are the intended backends (docs/platform.md); none
//! can be verified from Linux, so they return `error.Unsupported`.

const std = @import("std");
const builtin = @import("builtin");
const handle = @import("handle.zig");
const process = @import("process.zig");

const impl = switch (builtin.os.tag) {
    .linux => @import("linux/fs.zig"),
    .windows => @import("windows/fs.zig"),
    else => @import("posix/fs.zig"),
};

/// Backends, exposed so tests can exercise the generic fallbacks on any OS.
pub const backends = struct {
    pub const posix = @import("posix/fs.zig");
};

pub const Fd = handle.Handle;
/// Whether `fdPath` can report where an open descriptor lives. Code that must
/// confirm "the file I opened is inside this root" refuses to run where this is
/// false, instead of trusting the path it checked before the open.
pub const verifies_open_paths: bool = switch (builtin.os.tag) {
    .linux, .macos => true,
    else => false,
};
pub const max_path_bytes: usize = 4096;
pub const PathBuf = [max_path_bytes]u8;

/// `(dev, ino)` names the file; `size` + `mtime` detect in-place changes.
pub const Identity = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
};

pub const Kind = enum { file, directory, other };

pub const Stat = struct {
    id: Identity,
    /// Permission bits only (`mode & 0o7777`).
    mode: u32,
    kind: Kind,
    /// Owner (effective uid on POSIX; 0 where the OS has no uid).
    uid: u32,
};

pub const OpenError = error{
    FileNotFound,
    SymlinkRefused,
    AccessDenied,
    NotDir,
    PathAlreadyExists,
    OpenFailed,
    Unsupported,
};

pub const StatError = error{ StatFailed, Unsupported };
pub const ReadError = error{ ReadFailed, Unsupported };
pub const WriteError = error{ WriteFailed, Unsupported };
pub const SendError = error{ WouldBlock, IoFailed, Unsupported };
pub const CopyError = error{ CopyFailed, UnexpectedEof, ReadFailed, WriteFailed, Unsupported };

/// Open a regular file read-only, refusing a symlink in the final component.
pub fn openReadNoFollow(path: [*:0]const u8) OpenError!Fd {
    return impl.openReadNoFollow(path);
}

/// Open a directory, refusing a symlink in the final component.
pub fn openDirNoFollow(path: [*:0]const u8) OpenError!Fd {
    return impl.openDirNoFollow(path);
}

/// Create a new file for writing with `mode`; fails with `PathAlreadyExists`
/// if anything (including a symlink) is already at `path`.
pub fn createExclusive(path: [*:0]const u8, mode: u32) OpenError!Fd {
    return impl.createExclusive(path, mode);
}

pub fn close(fd: Fd) void {
    handle.close(fd);
}

pub fn fstat(fd: Fd) StatError!Stat {
    return impl.fstat(fd);
}

/// Stat a path without following a final symlink and without opening it, so it
/// works on unreadable files and never blocks on a FIFO. A symlink is `.other`.
pub fn lstat(path: [*:0]const u8) StatError!Stat {
    return impl.lstat(path);
}

/// Create a directory; fails with `PathAlreadyExists` if anything is there.
pub fn makeDir(path: [*:0]const u8, mode: u32) OpenError!void {
    return impl.makeDir(path, mode);
}

/// Stat a path, following symlinks.
pub fn stat(path: [*:0]const u8) StatError!Stat {
    const fd = impl.openPathForStat(path) catch return error.StatFailed;
    defer close(fd);
    return fstat(fd);
}

pub fn fchmod(fd: Fd, mode: u32) error{ ChmodFailed, Unsupported }!void {
    return impl.fchmod(fd, mode);
}

pub fn chmod(path: [*:0]const u8, mode: u32) error{ ChmodFailed, Unsupported }!void {
    return impl.chmod(path, mode);
}

/// Resolve `path` to a canonical absolute path (symlinks resolved) in `out`.
pub fn canonicalize(path: [*:0]const u8, out: *PathBuf) error{ FileNotFound, Unsupported }![:0]const u8 {
    return impl.canonicalize(path, out);
}

/// Whether the calling process may write `path` (access(2) semantics).
pub fn isWritable(path: [*:0]const u8) bool {
    return impl.isWritable(path);
}

/// One positional read (retrying EINTR). 0 = end of file.
pub fn pread(fd: Fd, buf: []u8, offset: u64) ReadError!usize {
    return impl.pread(fd, buf, offset);
}

/// Positional read until `buf` is full or end of file.
pub fn preadAll(fd: Fd, buf: []u8, offset: u64) ReadError!usize {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try pread(fd, buf[total..], offset + total);
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// Write every byte at the file's current position.
pub fn writeAll(fd: Fd, buf: []const u8) WriteError!void {
    return impl.writeAll(fd, buf);
}

/// Flush file data and metadata to stable storage (fsync; F_FULLFSYNC on macOS).
pub fn syncFile(fd: Fd) error{ SyncFailed, Unsupported }!void {
    return impl.syncFile(fd);
}

/// Best-effort durable sync of a directory entry (after rename).
pub fn syncDir(dir: [*:0]const u8) void {
    impl.syncDir(dir);
}

/// Atomically replace `dst` with `src` (same directory). The caller syncs
/// `src` first and the parent directory after.
pub fn atomicReplace(src: [*:0]const u8, dst: [*:0]const u8) error{ RenameFailed, Unsupported }!void {
    return impl.atomicReplace(src, dst);
}

pub fn unlink(path: [*:0]const u8) void {
    impl.unlink(path);
}

/// Hard-link `new` to `old`, failing with `PathAlreadyExists` if `new` exists
/// (never replaces). Used for no-clobber commits: link the temp file, then unlink it.
pub fn linkNoReplace(old: [*:0]const u8, new: [*:0]const u8) error{ PathAlreadyExists, LinkFailed, Unsupported }!void {
    return impl.linkNoReplace(old, new);
}

/// The path the kernel reports for the object behind an open descriptor, with
/// every symlink already resolved. Callers use it to confirm what they opened is
/// where they checked it. `error.Unsupported` where the OS has no such query; a
/// caller that needs the answer must then refuse the operation.
pub fn fdPath(fd: Fd, out: *PathBuf) error{ PathFailed, Unsupported }![]const u8 {
    return impl.fdPath(fd, out);
}

/// Names of the entries in an open directory, excluding `.` and `..`. Consumes
/// `dir` (it is closed on return, success or failure). Caller frees each name
/// and the slice.
pub fn readDirNames(allocator: std.mem.Allocator, dir: Fd) error{ ListFailed, OutOfMemory, Unsupported }![][]u8 {
    return impl.readDirNames(allocator, dir);
}

pub fn symlink(target: [*:0]const u8, link: [*:0]const u8) error{ SymlinkFailed, Unsupported }!void {
    return impl.symlink(target, link);
}

/// Copy `count` bytes from `src` at `src_offset` to `dst` at its current
/// position, using an in-kernel copy where available. `scratch` is used by
/// the fallback.
pub fn copyRange(src: Fd, src_offset: u64, dst: Fd, count: u64, scratch: []u8) CopyError!void {
    return impl.copyRange(src, src_offset, dst, count, scratch);
}

/// Send up to `count` bytes of `in` starting at `offset` to the stream `out`
/// (a socket or pipe). Returns how many bytes were sent, which may be fewer
/// than `count`; 0 means end of file. Never blocks on a non-blocking `out`
/// (returns `error.WouldBlock` if nothing could be sent). The generic
/// fallback reads at most `scratch.len` bytes per call.
pub fn sendFileSlice(out: handle.Handle, in: Fd, offset: u64, count: usize, scratch: []u8) SendError!usize {
    return impl.sendFileSlice(out, in, offset, count, scratch);
}

/// Hint that `[offset, offset+len)` of `fd` will be read soon, so the kernel
/// can start read-ahead (posix_fadvise WILLNEED on Linux). A no-op where the
/// OS has no such hint; never fails.
pub fn adviseWillNeed(fd: Fd, offset: u64, len: u64) void {
    impl.adviseWillNeed(fd, offset, len);
}

/// Ensure `path` exists as a directory owned by us with mode `0700`.
///
/// Opens the directory without following symlinks before inspecting or
/// changing it, so a planted symlink or file (e.g. in a shared `/tmp`
/// fallback) is refused rather than chmod-ed.
pub fn ensurePrivateDir(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    if (!impl.supports_private_dirs) return error.Unsupported;
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        error.NotDir => return error.RuntimeDirNotDirectory,
        else => return err,
    };

    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);

    const dir_fd = openDirNoFollow(z.ptr) catch return error.RuntimeDirNotDirectory;
    defer close(dir_fd);

    const st = fstat(dir_fd) catch return error.StatFailed;
    if (st.kind != .directory) return error.RuntimeDirNotDirectory;
    if (st.uid != process.effectiveUserId()) return error.RuntimeDirWrongOwner;

    if ((st.mode & 0o777) != 0o700) {
        fchmod(dir_fd, 0o700) catch return error.ChmodFailed;
        const st2 = fstat(dir_fd) catch return error.StatFailed;
        if ((st2.mode & 0o777) != 0o700) return error.RuntimeDirInsecureMode;
    }
}

/// Mark an open file executable where the OS has an executable bit.
pub fn setExecutable(io: std.Io, file: std.Io.File) void {
    if (!std.Io.File.Permissions.has_executable_bit) return;
    file.setPermissions(io, .executable_file) catch {};
}

/// A RAM-backed temp directory if the OS has one (`/dev/shm` on Linux).
pub fn memoryTempDir(io: std.Io) ?[]const u8 {
    return impl.memoryTempDir(io);
}
