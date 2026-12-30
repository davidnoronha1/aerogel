//! Learn which folders had names added, removed or renamed in them.
//!
//! | Piece          | Linux   | everything else                                   |
//! |----------------|---------|---------------------------------------------------|
//! | folder watcher | inotify | `error.Unsupported` (kqueue, ReadDirectoryChangesW) |
//!
//! Events wait in the OS until `drain`, so a watcher needs no thread and causes no wakeups.
//! Callers must work without one, by listing folders again.

const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .linux => @import("linux/watch.zig"),
    else => struct {
        pub fn init() Error!i32 {
            return error.Unsupported;
        }
        pub fn deinit(_: i32) void {}
        pub fn add(_: i32, _: [*:0]const u8) ?Id {
            return null;
        }
        pub fn remove(_: i32, _: Id) void {}
        pub fn drain(_: i32, _: anytype, comptime _: anytype) error{Overflow}!void {}
    },
};

pub const Error = error{ Unsupported, WatchFailed };
pub const Id = i32;

pub const Event = struct {
    folder: Id,
    /// `gone`: the folder itself was moved or deleted.
    what: enum { changed, gone },
    /// What appeared or disappeared in it; empty for `gone`.
    name: []const u8,
};

pub const FolderWatcher = struct {
    fd: i32,

    pub fn init() Error!FolderWatcher {
        return .{ .fd = try impl.init() };
    }

    pub fn deinit(self: FolderWatcher) void {
        impl.deinit(self.fd);
    }

    /// Null if it cannot be watched, for example because the user has too many watches.
    /// A folder already watched, under whatever path, returns the same id.
    pub fn add(self: FolderWatcher, path: [*:0]const u8) ?Id {
        return impl.add(self.fd, path);
    }

    pub fn remove(self: FolderWatcher, id: Id) void {
        impl.remove(self.fd, id);
    }

    /// Call `on(ctx, event)` for all that happened since the last time, without waiting.
    /// `error.Overflow`: events were lost, so anything may have changed.
    pub fn drain(self: FolderWatcher, ctx: anytype, comptime on: fn (@TypeOf(ctx), Event) void) error{Overflow}!void {
        return impl.drain(self.fd, ctx, on);
    }
};
