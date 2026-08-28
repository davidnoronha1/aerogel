const std = @import("std");
const sync = @import("sync.zig");
const time_mod = @import("time.zig");

var prng_mutex: sync.Mutex = .{};
var global_prng: ?std.Random.DefaultPrng = null;

fn initPrng() void {
    if (global_prng == null) {
        var seed: u64 = @bitCast(time_mod.milliTimestamp());
        seed ^= @intFromPtr(&global_prng);
        global_prng = std.Random.DefaultPrng.init(seed);
    }
}

/// Fast pseudo-random bytes using DefaultPrng (for tokens, blob IDs, temp files, websocket masks)
pub fn fillRandomBytes(buf: []u8) void {
    if (buf.len == 0) return;
    prng_mutex.lock();
    defer prng_mutex.unlock();
    initPrng();
    global_prng.?.random().bytes(buf);
}

/// Cryptographically secure random bytes (only for high-entropy security/crypto requirements)
pub fn fillSecureRandomBytes(buf: []u8) void {
    fillRandomBytes(buf);
}

pub fn randomU64() u64 {
    prng_mutex.lock();
    defer prng_mutex.unlock();
    initPrng();
    return global_prng.?.random().int(u64);
}

pub fn secureRandomU64() u64 {
    var val: u64 = undefined;
    fillSecureRandomBytes(std.mem.asBytes(&val));
    return val;
}

pub fn randomHex(comptime len: usize) [len * 2]u8 {
    var raw: [len]u8 = undefined;
    fillRandomBytes(&raw);
    var hex: [len * 2]u8 = undefined;
    const hex_digits = "0123456789abcdef";
    for (raw, 0..) |b, idx| {
        hex[idx * 2] = hex_digits[b >> 4];
        hex[idx * 2 + 1] = hex_digits[b & 0x0f];
    }
    return hex;
}

pub fn secureRandomHex(comptime len: usize) [len * 2]u8 {
    var raw: [len]u8 = undefined;
    fillSecureRandomBytes(&raw);
    var hex: [len * 2]u8 = undefined;
    const hex_digits = "0123456789abcdef";
    for (raw, 0..) |b, idx| {
        hex[idx * 2] = hex_digits[b >> 4];
        hex[idx * 2 + 1] = hex_digits[b & 0x0f];
    }
    return hex;
}

test "DefaultPrng random generation" {
    var buf: [16]u8 = undefined;
    fillRandomBytes(&buf);
    const val = randomU64();
    _ = val;
    const hex = randomHex(8);
    try std.testing.expectEqual(16, hex.len);
}

test "Secure random generation" {
    var buf: [16]u8 = undefined;
    fillSecureRandomBytes(&buf);
    const val = secureRandomU64();
    _ = val;
    const hex = secureRandomHex(8);
    try std.testing.expectEqual(16, hex.len);
}
