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

pub fn milliTimestampIo(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

pub fn nanoTimestamp() i64 {
    if (global_io) |io| {
        return @intCast(std.Io.Clock.real.now(io).toNanoseconds());
    }
    return 0;
}

pub fn nanoTimestampIo(io: std.Io) i64 {
    return @intCast(std.Io.Clock.real.now(io).toNanoseconds());
}

pub fn sleepMs(ms: u32) void {
    if (global_io) |io| {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
    }
}

pub fn sleepMsIo(io: std.Io, ms: u32) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}
