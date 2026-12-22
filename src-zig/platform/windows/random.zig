//! Windows CSPRNG: RtlGenRandom (advapi32 SystemFunction036).
//! Compile-checked only.

const std = @import("std");
const windows = std.os.windows;

extern "advapi32" fn SystemFunction036(buf: [*]u8, len: windows.ULONG) callconv(.winapi) u8;

pub fn fill(buf: []u8) error{RandomFailed}!void {
    var off: usize = 0;
    while (off < buf.len) {
        const chunk: u32 = @intCast(@min(buf.len - off, std.math.maxInt(u32)));
        if (SystemFunction036(buf[off..].ptr, chunk) == 0) return error.RandomFailed;
        off += chunk;
    }
}
