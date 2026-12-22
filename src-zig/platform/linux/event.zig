//! Linux wake signal: a single non-blocking, close-on-exec `eventfd`.

const std = @import("std");
const linux = std.os.linux;
const handle = @import("../handle.zig");
const event = @import("../event.zig");

pub fn wakeInit() !event.WakeSignal {
    const EFD_CLOEXEC: u32 = 0o2000000;
    const EFD_NONBLOCK: u32 = 0o4000;
    const rc = linux.eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    const signed: isize = @bitCast(rc);
    if (signed < 0) return error.EventFdFailed;
    const fd: linux.fd_t = @intCast(signed);
    return .{ .read_end = fd, .write_end = fd };
}

pub fn wakeSignal(w: *const event.WakeSignal) void {
    var one: u64 = 1;
    _ = handle.write(w.write_end, std.mem.asBytes(&one)) catch {};
}

pub fn wakeDrain(w: *const event.WakeSignal) void {
    var val: u64 = 0;
    while (true) {
        const n = handle.read(w.read_end, std.mem.asBytes(&val)) catch break;
        if (n == 0) break;
    }
}
