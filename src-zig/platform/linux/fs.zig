//! Linux filesystem backend: statx identity, sendfile, copy_file_range and
//! /dev/shm. Everything else is the generic POSIX backend.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const fs = @import("../fs.zig");
const handle = @import("../handle.zig");
const posix = @import("../posix/fs.zig");

pub const supports_private_dirs = posix.supports_private_dirs;
pub const openReadNoFollow = posix.openReadNoFollow;
pub const openDirNoFollow = posix.openDirNoFollow;
pub const openPathForStat = posix.openPathForStat;
pub const makeDir = posix.makeDir;
pub const createExclusive = posix.createExclusive;
pub const fchmod = posix.fchmod;
pub const isWritable = posix.isWritable;
pub const pread = posix.pread;
pub const writeAll = posix.writeAll;
pub const syncFile = posix.syncFile;
pub const syncDir = posix.syncDir;
pub const atomicReplace = posix.atomicReplace;
pub const unlink = posix.unlink;
pub const symlink = posix.symlink;
pub const linkNoReplace = posix.linkNoReplace;
pub const readDirNames = posix.readDirNames;

pub fn fstat(fd: linux.fd_t) fs.StatError!fs.Stat {
    return statxAt(fd, "", linux.AT.EMPTY_PATH);
}

pub fn lstat(path: [*:0]const u8) fs.StatError!fs.Stat {
    return statxAt(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW);
}

fn statxAt(dir: linux.fd_t, path: [*:0]const u8, flags: u32) fs.StatError!fs.Stat {
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask = linux.STATX{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true, .INO = true, .UID = true };
    const rc = linux.statx(dir, path, flags, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
    if (!st.mask.TYPE or !st.mask.MODE) return error.StatFailed;
    const mode: u32 = @intCast(st.mode);
    const kind: fs.Kind = if (linux.S.ISREG(mode)) .file else if (linux.S.ISDIR(mode)) .directory else .other;
    return .{
        .id = .{
            .dev = (@as(u64, st.dev_major) << 32) | st.dev_minor,
            .ino = st.ino,
            .size = st.size,
            .mtime_sec = st.mtime.sec,
            .mtime_nsec = st.mtime.nsec,
        },
        .mode = mode & 0o7777,
        .kind = kind,
        // A missing UID never matches a real euid, so ownership checks fail closed.
        .uid = if (st.mask.UID) st.uid else std.math.maxInt(u32),
    };
}

pub fn copyRange(src: linux.fd_t, src_offset: u64, dst: linux.fd_t, count: u64, scratch: []u8) fs.CopyError!void {
    var in_off: linux.off_t = @intCast(src_offset);
    var remaining: u64 = count;
    while (remaining > 0) {
        const step: usize = @intCast(@min(remaining, @as(u64, 64 * 1024 * 1024)));
        const rc = linux.copy_file_range(src, &in_off, dst, null, step, 0);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            if (e == .XDEV or e == .INVAL or e == .NOSYS or e == .OPNOTSUPP) break;
            return error.CopyFailed;
        }
        if (rc == 0) return error.UnexpectedEof;
        remaining -= rc;
    }
    if (remaining == 0) return;
    return posix.copyRangeGeneric(src, @intCast(in_off), dst, remaining, scratch);
}

pub fn sendFileSlice(out: handle.Handle, in: linux.fd_t, offset: u64, count: usize, scratch: []u8) fs.SendError!usize {
    if (count == 0) return 0;
    var off: linux.off_t = @intCast(offset);
    while (true) {
        const rc = linux.sendfile(out, in, &off, count);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .INVAL, .NOSYS, .OPNOTSUPP => return posix.sendFileSliceGeneric(out, in, offset, count, scratch),
            else => return error.IoFailed,
        }
    }
}

pub fn adviseWillNeed(fd: linux.fd_t, offset: u64, len: u64) void {
    _ = linux.fadvise(fd, @intCast(offset), @intCast(len), linux.POSIX_FADV.WILLNEED);
}

pub fn memoryTempDir(io: std.Io) ?[]const u8 {
    var d = std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{}) catch return null;
    d.close(io);
    return "/dev/shm";
}

/// `realpath` is libc's own; without it, the kernel says where the opened path is.
pub const canonicalize = if (builtin.link_libc) posix.canonicalize else canonicalizeByFd;

fn canonicalizeByFd(path: [*:0]const u8, out: *fs.PathBuf) error{ FileNotFound, Unsupported }![:0]const u8 {
    const rc = linux.open(path, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.FileNotFound;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const full = fdPath(fd, out) catch return error.FileNotFound;
    if (full.len == out.len) return error.FileNotFound;
    out[full.len] = 0;
    return out[0..full.len :0];
}

pub fn fdPath(fd: linux.fd_t, out: *fs.PathBuf) error{ PathFailed, Unsupported }![]const u8 {
    var proc_buf: [64]u8 = undefined;
    const proc = std.fmt.bufPrintSentinel(&proc_buf, "/proc/self/fd/{d}", .{fd}, 0) catch return error.PathFailed;
    const rc = linux.readlink(proc.ptr, out, out.len);
    if (linux.errno(rc) != .SUCCESS) return error.PathFailed;
    return out[0..rc];
}
