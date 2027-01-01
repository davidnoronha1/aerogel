//! Folder watcher on inotify.

const std = @import("std");
const linux = std.os.linux;
const watch = @import("../watch.zig");

const IN = linux.IN;

pub fn init() watch.Error!i32 {
    const rc = linux.inotify_init1(IN.CLOEXEC | IN.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.WatchFailed;
    return @intCast(rc);
}

pub fn deinit(fd: i32) void {
    _ = linux.close(fd);
}

pub fn add(fd: i32, path: [*:0]const u8) ?watch.Id {
    const mask = IN.CREATE | IN.DELETE | IN.MOVED_FROM | IN.MOVED_TO | IN.MOVE_SELF | IN.DELETE_SELF |
        IN.ONLYDIR | IN.DONT_FOLLOW | IN.EXCL_UNLINK;
    const rc = linux.inotify_add_watch(fd, path, mask);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else null;
}

pub fn remove(fd: i32, id: watch.Id) void {
    _ = linux.inotify_rm_watch(fd, id);
}

pub fn drain(fd: i32, ctx: anytype, comptime on: anytype) error{Overflow}!void {
    var buf: [16 * 1024]u8 align(@alignOf(linux.inotify_event)) = undefined;
    var overflow = false;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => break,
        }
        if (rc == 0) break;
        var at: usize = 0;
        while (at < rc) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&buf[at]));
            at += @sizeOf(linux.inotify_event) + event.len;
            if (event.mask & IN.Q_OVERFLOW != 0) {
                overflow = true;
            } else if (event.mask & (IN.MOVE_SELF | IN.DELETE_SELF | IN.IGNORED | IN.UNMOUNT) != 0) {
                on(ctx, .{ .folder = event.wd, .what = .gone, .name = "" });
            } else {
                on(ctx, .{ .folder = event.wd, .what = .changed, .name = event.getName() orelse "" });
            }
        }
    }
    if (overflow) return error.Overflow;
}
