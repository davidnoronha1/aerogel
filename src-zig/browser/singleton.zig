//! Opens a page in a Chromium that is already running, the way a second `chromium` process would:
//! by passing on its command line through the socket in the profile folder (Chromium's
//! ProcessSingleton). That takes under a millisecond, where starting the process takes about 100.

const std = @import("std");
const platform = @import("../platform/platform.zig");

/// Fails if no browser listens for this profile. That is normal: headless Chromium doesn't, nor
/// does any on Windows. Start a process instead then.
pub fn openInRunning(arena: std.mem.Allocator, io: std.Io, profile_dir: []const u8, argv: []const []const u8) !void {
    // A link to a folder with a short name: the profile's own path can be too long for a socket.
    const link = try std.fs.path.join(arena, &.{ profile_dir, "SingletonSocket" });
    const path = try std.Io.Dir.cwd().realPathFileAlloc(io, link, arena);
    const conn = try platform.ipc.connect(path);
    // The browser acts once we close; its reply would only say that it has.
    defer platform.handle.close(conn);
    if (!platform.ipc.peerIsSameUser(conn)) return error.NotOurBrowser;
    try platform.handle.writeAll(conn, try message(arena, argv));
}

/// `START`, the working directory and the arguments, with a zero between each.
pub fn message(arena: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    const head = [_][]const u8{ "START", "/" };
    return std.mem.join(arena, "\x00", try std.mem.concat(arena, []const u8, &.{ &head, argv }));
}
