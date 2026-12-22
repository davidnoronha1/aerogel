//! Windows filesystem backend.
//!
//! UNVERIFIED / NOT IMPLEMENTED. Intended mapping (docs/platform.md):
//!   - no-follow open:   CreateFileW + FILE_FLAG_OPEN_REPARSE_POINT, refuse reparse points
//!   - file identity:    GetFileInformationByHandle (volume serial + file index)
//!   - pread:            ReadFile with an OVERLAPPED offset
//!   - send file slice:  TransmitFile (generic fallback: pread + send)
//!   - atomic replace:   ReplaceFileW / MoveFileExW(MOVEFILE_REPLACE_EXISTING | WRITE_THROUGH)
//!   - durable sync:     FlushFileBuffers
//!   - private dir:      a directory under %LOCALAPPDATA% with an owner-only ACL
//! None of this can be tested from Linux, so every call returns
//! `error.Unsupported` (file grants are unavailable on Windows until then).

const std = @import("std");
const windows = std.os.windows;
const fs = @import("../fs.zig");
const handle = @import("../handle.zig");

const H = windows.HANDLE;

pub const supports_private_dirs = false;

pub fn openReadNoFollow(path: [*:0]const u8) fs.OpenError!H {
    _ = path;
    return error.Unsupported;
}
pub fn openDirNoFollow(path: [*:0]const u8) fs.OpenError!H {
    _ = path;
    return error.Unsupported;
}
pub fn openPathForStat(path: [*:0]const u8) fs.OpenError!H {
    _ = path;
    return error.Unsupported;
}
pub fn createExclusive(path: [*:0]const u8, mode: u32) fs.OpenError!H {
    _ = path;
    _ = mode;
    return error.Unsupported;
}
pub fn fstat(fd: H) fs.StatError!fs.Stat {
    _ = fd;
    return error.Unsupported;
}
pub fn lstat(path: [*:0]const u8) fs.StatError!fs.Stat {
    _ = path;
    return error.Unsupported;
}

pub fn makeDir(path: [*:0]const u8, mode: u32) fs.OpenError!void {
    _ = path;
    _ = mode;
    return error.Unsupported;
}

pub fn fchmod(fd: H, mode: u32) error{ ChmodFailed, Unsupported }!void {
    _ = fd;
    _ = mode;
    return error.Unsupported;
}
pub fn chmod(path: [*:0]const u8, mode: u32) error{ ChmodFailed, Unsupported }!void {
    _ = path;
    _ = mode;
    return error.Unsupported;
}
pub fn canonicalize(path: [*:0]const u8, out: *fs.PathBuf) error{ FileNotFound, Unsupported }![:0]const u8 {
    _ = path;
    _ = out;
    return error.Unsupported;
}
pub fn isWritable(path: [*:0]const u8) bool {
    _ = path;
    return false;
}
pub fn pread(fd: H, buf: []u8, offset: u64) fs.ReadError!usize {
    _ = fd;
    _ = buf;
    _ = offset;
    return error.Unsupported;
}
pub fn writeAll(fd: H, buf: []const u8) fs.WriteError!void {
    _ = fd;
    _ = buf;
    return error.Unsupported;
}
pub fn syncFile(fd: H) error{ SyncFailed, Unsupported }!void {
    _ = fd;
    return error.Unsupported;
}
pub fn syncDir(dir: [*:0]const u8) void {
    _ = dir;
}
pub fn atomicReplace(src: [*:0]const u8, dst: [*:0]const u8) error{ RenameFailed, Unsupported }!void {
    _ = src;
    _ = dst;
    return error.Unsupported;
}
pub fn unlink(path: [*:0]const u8) void {
    _ = path;
}
pub fn symlink(target: [*:0]const u8, link: [*:0]const u8) error{ SymlinkFailed, Unsupported }!void {
    _ = target;
    _ = link;
    return error.Unsupported;
}
pub fn linkNoReplace(old: [*:0]const u8, new: [*:0]const u8) error{ PathAlreadyExists, LinkFailed, Unsupported }!void {
    _ = old;
    _ = new;
    return error.Unsupported;
}
pub fn fdPath(fd: H, out: *fs.PathBuf) error{ PathFailed, Unsupported }![]const u8 {
    _ = fd;
    _ = out;
    return error.Unsupported;
}
pub fn readDirNames(allocator: std.mem.Allocator, dir: H) error{ ListFailed, OutOfMemory, Unsupported }![][]u8 {
    _ = allocator;
    _ = dir;
    return error.Unsupported;
}
pub fn copyRange(src: H, src_offset: u64, dst: H, count: u64, scratch: []u8) fs.CopyError!void {
    _ = src;
    _ = src_offset;
    _ = dst;
    _ = count;
    _ = scratch;
    return error.Unsupported;
}
pub fn sendFileSlice(out: handle.Handle, in: H, offset: u64, count: usize, scratch: []u8) fs.SendError!usize {
    _ = out;
    _ = in;
    _ = offset;
    _ = count;
    _ = scratch;
    return error.Unsupported;
}
pub fn adviseWillNeed(fd: H, offset: u64, len: u64) void {
    _ = fd;
    _ = offset;
    _ = len;
}

pub fn memoryTempDir(io: std.Io) ?[]const u8 {
    _ = io;
    return null;
}
