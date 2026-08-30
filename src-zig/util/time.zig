const std = @import("std");

var global_io: ?std.Io = null;

pub fn setIo(io: std.Io) void {
    global_io = io;
}

pub fn milliTimestamp() i64 {
    if (global_io) |io| {
        return std.Io.Clock.real.now(io).toMilliseconds();
    }
    return 0;
}

pub fn sleepMs(ms: u32) void {
    if (global_io) |io| {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
    }
}

