//! Generic POSIX filesystem backend (macOS, BSD; Linux reuses most of it).
//!
//! Everything here uses only portable libc calls. `sendFileSliceGeneric` and
//! `copyRangeGeneric` are the pread+write fallbacks every backend can use.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const fs = @import("../fs.zig");
const handle = @import("../handle.zig");

pub const supports_private_dirs = true;

const is_darwin = builtin.os.tag.isDarwin();

fn mapOpenErr(e: std.posix.E) fs.OpenError {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .LOOP => error.SymlinkRefused,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .EXIST => error.PathAlreadyExists,
        else => error.OpenFailed,
    };
}

fn openRaw(path: [*:0]const u8, flags: c.O, mode: c.mode_t) fs.OpenError!c.fd_t {
    while (true) {
        const rc = c.open(path, flags, mode);
        if (rc >= 0) return rc;
        const e = std.posix.errno(rc);
        if (e == .INTR) continue;
        return mapOpenErr(e);
    }
}

pub fn openReadNoFollow(path: [*:0]const u8) fs.OpenError!c.fd_t {
    // NONBLOCK: opening a FIFO must not wait for a writer. No effect on regular files.
    return openRaw(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
}

pub fn openDirNoFollow(path: [*:0]const u8) fs.OpenError!c.fd_t {
    return openRaw(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
}

pub fn openPathForStat(path: [*:0]const u8) fs.OpenError!c.fd_t {
    return openRaw(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
}

pub fn createExclusive(path: [*:0]const u8, mode: u32) fs.OpenError!c.fd_t {
    return openRaw(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @intCast(mode));
}

pub fn fstat(fd: c.fd_t) fs.StatError!fs.Stat {
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.StatFailed;
    return fromC(st);
}

pub fn lstat(path: [*:0]const u8) fs.StatError!fs.Stat {
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return error.StatFailed;
    return fromC(st);
}

pub fn makeDir(path: [*:0]const u8, mode: u32) fs.OpenError!void {
    if (c.mkdir(path, @intCast(mode)) != 0) return mapOpenErr(std.posix.errno(-1));
}

fn fromC(st: c.Stat) fs.Stat {
    const mode: u32 = @intCast(st.mode);
    const S_IFMT: u32 = 0o170000;
    const kind: fs.Kind = switch (mode & S_IFMT) {
        0o100000 => .file,
        0o040000 => .directory,
        else => .other,
    };
    const mt = st.mtime();
    return .{
        .id = .{
            .dev = @bitCast(@as(i64, @intCast(st.dev))),
            .ino = @intCast(st.ino),
            .size = @intCast(st.size),
            .mtime_sec = @intCast(mt.sec),
            .mtime_nsec = @intCast(mt.nsec),
        },
        .mode = mode & 0o7777,
        .kind = kind,
        .uid = @intCast(st.uid),
    };
}

pub fn fchmod(fd: c.fd_t, mode: u32) error{ ChmodFailed, Unsupported }!void {
    if (c.fchmod(fd, @intCast(mode)) != 0) return error.ChmodFailed;
}

pub fn chmod(path: [*:0]const u8, mode: u32) error{ ChmodFailed, Unsupported }!void {
    if (c.chmod(path, @intCast(mode)) != 0) return error.ChmodFailed;
}

pub fn canonicalize(path: [*:0]const u8, out: *fs.PathBuf) error{ FileNotFound, Unsupported }![:0]const u8 {
    const p = c.realpath(path, out) orelse return error.FileNotFound;
    return std.mem.span(p);
}

pub fn isWritable(path: [*:0]const u8) bool {
    const W_OK: c_uint = 2; // Same value on every POSIX system.
    return c.access(path, W_OK) == 0;
}

pub fn pread(fd: c.fd_t, buf: []u8, offset: u64) fs.ReadError!usize {
    while (true) {
        const rc = c.pread(fd, buf.ptr, buf.len, @intCast(offset));
        if (rc >= 0) return @intCast(rc);
        if (std.posix.errno(rc) == .INTR) continue;
        return error.ReadFailed;
    }
}

pub fn writeAll(fd: c.fd_t, buf: []const u8) fs.WriteError!void {
    handle.writeAll(fd, buf) catch return error.WriteFailed;
}

pub fn syncFile(fd: c.fd_t) error{ SyncFailed, Unsupported }!void {
    if (is_darwin) {
        // fsync on macOS only reaches the drive cache; F_FULLFSYNC flushes it.
        if (c.fcntl(fd, c.F.FULLFSYNC, @as(c_int, 0)) == 0) return;
    }
    if (c.fsync(fd) != 0) return error.SyncFailed;
}

pub fn syncDir(dir: [*:0]const u8) void {
    const fd = openRaw(dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return;
    defer _ = c.close(fd);
    _ = c.fsync(fd);
}

pub fn atomicReplace(src: [*:0]const u8, dst: [*:0]const u8) error{ RenameFailed, Unsupported }!void {
    if (c.rename(src, dst) != 0) return error.RenameFailed;
}

pub fn unlink(path: [*:0]const u8) void {
    _ = c.unlink(path);
}

pub fn symlink(target: [*:0]const u8, link: [*:0]const u8) error{ SymlinkFailed, Unsupported }!void {
    if (c.symlink(target, link) != 0) return error.SymlinkFailed;
}

pub fn linkNoReplace(old: [*:0]const u8, new: [*:0]const u8) error{ PathAlreadyExists, LinkFailed, Unsupported }!void {
    const rc = c.link(old, new);
    if (rc == 0) return;
    if (std.posix.errno(rc) == .EXIST) return error.PathAlreadyExists;
    return error.LinkFailed;
}

/// macOS asks the kernel for the path of a descriptor (F_GETPATH). Other POSIX
/// systems have no portable equivalent here, so they report `Unsupported`.
pub fn fdPath(fd: c.fd_t, out: *fs.PathBuf) error{ PathFailed, Unsupported }![]const u8 {
    if (!is_darwin) return error.Unsupported;
    if (c.fcntl(fd, c.F.GETPATH, &out.*) != 0) return error.PathFailed;
    return std.mem.sliceTo(out, 0);
}

pub fn readDirNames(allocator: std.mem.Allocator, dir: c.fd_t) error{ ListFailed, OutOfMemory, Unsupported }![][]u8 {
    // fdopendir takes ownership of `dir`: closedir closes it, and a failed
    // call must close it here.
    const d = c.fdopendir(dir) orelse {
        _ = c.close(dir);
        return error.ListFailed;
    };
    defer _ = c.closedir(d);
    var names = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    while (c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        try names.append(try allocator.dupe(u8, name));
    }
    return names.toOwnedSlice();
}

/// Generic pread + write copy. Writes at `dst`'s current position.
pub fn copyRangeGeneric(src: c.fd_t, src_offset: u64, dst: c.fd_t, count: u64, scratch: []u8) fs.CopyError!void {
    var offset = src_offset;
    var remaining = count;
    while (remaining > 0) {
        const to_read: usize = @intCast(@min(remaining, scratch.len));
        const n = fs.preadAll(src, scratch[0..to_read], offset) catch return error.ReadFailed;
        if (n == 0) return error.UnexpectedEof;
        writeAll(dst, scratch[0..n]) catch return error.WriteFailed;
        offset += n;
        remaining -= n;
    }
}

pub fn copyRange(src: c.fd_t, src_offset: u64, dst: c.fd_t, count: u64, scratch: []u8) fs.CopyError!void {
    if (builtin.os.tag == .freebsd) {
        var in_off: c.off_t = @intCast(src_offset);
        var remaining = count;
        while (remaining > 0) {
            const step: usize = @intCast(@min(remaining, @as(u64, 64 * 1024 * 1024)));
            const rc = c.copy_file_range(src, &in_off, dst, null, step, 0);
            if (rc < 0) {
                switch (std.posix.errno(rc)) {
                    .INTR => continue,
                    .XDEV, .INVAL, .NOSYS, .OPNOTSUPP => break,
                    else => return error.CopyFailed,
                }
            }
            if (rc == 0) return error.UnexpectedEof;
            remaining -= @intCast(rc);
        }
        if (remaining == 0) return;
        return copyRangeGeneric(src, @intCast(in_off), dst, remaining, scratch);
    }
    return copyRangeGeneric(src, src_offset, dst, count, scratch);
}

/// Generic sliced send: one pread into `scratch`, one write to `out`. A short
/// write is fine: the caller advances by the returned count and the next call
/// re-reads from there, so no bytes are lost and memory stays at `scratch`.
pub fn sendFileSliceGeneric(out: handle.Handle, in: c.fd_t, offset: u64, count: usize, scratch: []u8) fs.SendError!usize {
    if (count == 0 or scratch.len == 0) return 0;
    const want = @min(count, scratch.len);
    const n = pread(in, scratch[0..want], offset) catch return error.IoFailed;
    if (n == 0) return 0;
    return handle.write(out, scratch[0..n]) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.Unsupported => error.Unsupported,
        else => error.IoFailed,
    };
}

/// UNVERIFIED on real macOS/FreeBSD hardware (compile-checked only). Falls
/// back to `sendFileSliceGeneric` when the OS refuses (not a socket, etc.).
fn sendFileSliceBsd(out: handle.Handle, in: c.fd_t, offset: u64, count: usize, scratch: []u8) fs.SendError!usize {
    var sent: c.off_t = 0;
    const rc: c_int = if (is_darwin) blk: {
        sent = @intCast(count);
        break :blk c.sendfile(in, out, @intCast(offset), &sent, null, 0);
    } else c.sendfile(in, out, @intCast(offset), count, null, &sent, 0);
    if (rc == 0) return @intCast(sent);
    switch (std.posix.errno(rc)) {
        .AGAIN, .INTR => {
            if (sent > 0) return @intCast(sent);
            return error.WouldBlock;
        },
        .NOTSOCK, .INVAL, .OPNOTSUPP, .NOSYS => return sendFileSliceGeneric(out, in, offset, count, scratch),
        else => return error.IoFailed,
    }
}

pub fn sendFileSlice(out: handle.Handle, in: c.fd_t, offset: u64, count: usize, scratch: []u8) fs.SendError!usize {
    if (count == 0) return 0;
    if (is_darwin or builtin.os.tag == .freebsd) return sendFileSliceBsd(out, in, offset, count, scratch);
    return sendFileSliceGeneric(out, in, offset, count, scratch);
}

/// No portable read-ahead hint on macOS; FreeBSD's posix_fadvise is not
/// worth a separate code path for a hint.
pub fn adviseWillNeed(fd: c.fd_t, offset: u64, len: u64) void {
    _ = fd;
    _ = offset;
    _ = len;
}

pub fn memoryTempDir(io: std.Io) ?[]const u8 {
    _ = io;
    return null;
}
