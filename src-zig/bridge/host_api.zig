//! The C callbacks a native library calls back into, one set per bridge.

const std = @import("std");
const sync = @import("../util/sync.zig");
const log_mod = @import("../util/log.zig");
const files_mod = @import("../files/grants.zig");
const BridgeServer = @import("bridge.zig").BridgeServer;

pub const MaxBridgeSlots: usize = 64;

/// Legacy pointer kept pointing at the most recently initialized bridge (used
/// only when a slot cannot be allocated). Prefer per-slot trampolines below so
/// multiple daemon-hosted apps never hijack each other's native callbacks.
pub var global_bridge: ?*BridgeServer = null;

var slot_lock: sync.Mutex = .{};
var slot_bridges: [MaxBridgeSlots]?*BridgeServer = @splat(null);

fn makePublishBlobCb(comptime slot: usize) *const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 {
    return &struct {
        fn cb(data: ?*anyopaque, len: u32, mime_ptr: [*:0]const u8, owned: c_int) callconv(.c) u64 {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return 0;
            if (data == null or len == 0) return 0;
            const mime_str = std.mem.span(mime_ptr);
            return br.blobs.register(data, len, mime_str, owned != 0);
        }
    }.cb;
}

fn makeSendMessageCb(comptime slot: usize) *const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void {
    return &struct {
        fn cb(topic_ptr: [*:0]const u8, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return;
            const topic_str = std.mem.span(topic_ptr);
            const data_slice: []const u8 = if (data_ptr != null and len > 0)
                @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
            else
                &[_]u8{};
            br.enqueueMessage(topic_str, data_slice);
        }
    }.cb;
}

fn makeAsyncResultCb(comptime slot: usize) *const fn (u32, ?*const anyopaque, u32) callconv(.c) void {
    return &struct {
        fn cb(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return;
            br.deliverAsyncResult(token, data_ptr, len);
        }
    }.cb;
}

const slot_publish_blob_cbs: [MaxBridgeSlots]*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 = blk: {
    var arr: [MaxBridgeSlots]*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makePublishBlobCb(i);
    break :blk arr;
};

pub const slot_send_message_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeSendMessageCb(i);
    break :blk arr;
};

const slot_async_result_cbs: [MaxBridgeSlots]*const fn (u32, ?*const anyopaque, u32) callconv(.c) void = blk: {
    var arr: [MaxBridgeSlots]*const fn (u32, ?*const anyopaque, u32) callconv(.c) void = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeAsyncResultCb(i);
    break :blk arr;
};

pub fn allocateBridgeSlot(bridge: *BridgeServer) ?usize {
    slot_lock.lock();
    defer slot_lock.unlock();
    for (0..MaxBridgeSlots) |i| {
        if (slot_bridges[i] == null) {
            slot_bridges[i] = bridge;
            return i;
        }
    }
    return null;
}

pub fn releaseBridgeSlot(slot: ?usize, bridge: *BridgeServer) void {
    const idx = slot orelse return;
    slot_lock.lock();
    defer slot_lock.unlock();
    if (slot_bridges[idx] == bridge) {
        slot_bridges[idx] = null;
    }
}

export fn publishBlobCallback(data: ?*anyopaque, len: u32, mime_ptr: [*:0]const u8, owned: c_int) callconv(.c) u64 {
    const bridge = global_bridge orelse return 0;
    if (data == null or len == 0) return 0;
    const mime_str = std.mem.span(mime_ptr);
    return bridge.blobs.register(data, len, mime_str, owned != 0);
}

export fn sendMessageCallback(topic_ptr: [*:0]const u8, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    const topic_str = std.mem.span(topic_ptr);
    const data_slice: []const u8 = if (data_ptr != null and len > 0)
        @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
    else
        &[_]u8{};
    bridge.enqueueMessage(topic_str, data_slice);
}

export fn asyncResultCallback(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    bridge.deliverAsyncResult(token, data_ptr, len);
}

fn grantFileFor(bridge: *BridgeServer, path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) c_int {
    const fg = bridge.files orelse return -1;
    if (out_cap < files_mod.TokenLen) return -1;
    const path = std.mem.span(path_ptr);
    const token = fg.grant(path, files_mod.GrantFlags.fromC(flags)) catch return -1;
    @memcpy(out_token[0..files_mod.TokenLen], &token);
    if (out_cap > files_mod.TokenLen) out_token[files_mod.TokenLen] = 0;
    return 0;
}

fn revokeFileFor(bridge: *BridgeServer, token_ptr: [*:0]const u8) c_int {
    const fg = bridge.files orelse return -1;
    return if (fg.revoke(std.mem.span(token_ptr))) 0 else -1;
}

export fn grantFileCallback(path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    return grantFileFor(bridge, path_ptr, flags, out_token, out_cap);
}

export fn revokeFileCallback(token_ptr: [*:0]const u8) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    return revokeFileFor(bridge, token_ptr);
}

// Per-slot file-grant callbacks: in daemon mode each app's native library
// must grant into its own app's registry, never the last-initialized bridge.
fn makeGrantFileCb(comptime slot: usize) *const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int {
    return &struct {
        fn cb(path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return -1;
            return grantFileFor(br, path_ptr, flags, out_token, out_cap);
        }
    }.cb;
}

fn makeRevokeFileCb(comptime slot: usize) *const fn ([*:0]const u8) callconv(.c) c_int {
    return &struct {
        fn cb(token_ptr: [*:0]const u8) callconv(.c) c_int {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return -1;
            return revokeFileFor(br, token_ptr);
        }
    }.cb;
}

const slot_grant_file_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeGrantFileCb(i);
    break :blk arr;
};

const slot_revoke_file_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8) callconv(.c) c_int = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8) callconv(.c) c_int = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeRevokeFileCb(i);
    break :blk arr;
};

/// Point the native library's callbacks at `self`.
pub fn install(self: *BridgeServer) void {
    if (self.native) |nat| {
        if (self.callback_slot == null) {
            self.callback_slot = allocateBridgeSlot(self);
        }
        if (self.callback_slot) |slot| {
            nat.installHostApi(.{
                .publish_blob = @ptrCast(slot_publish_blob_cbs[slot]),
                .send_message = @ptrCast(slot_send_message_cbs[slot]),
                .async_result = @ptrCast(slot_async_result_cbs[slot]),
                .grant_file = @ptrCast(slot_grant_file_cbs[slot]),
                .revoke_file = @ptrCast(slot_revoke_file_cbs[slot]),
            });
        } else {
            log_mod.logger.warn("Bridge: all {d} callback slots in use; falling back to global_bridge", .{MaxBridgeSlots});
            nat.installHostApi(.{
                .publish_blob = @ptrCast(&publishBlobCallback),
                .send_message = @ptrCast(&sendMessageCallback),
                .async_result = @ptrCast(&asyncResultCallback),
                .grant_file = @ptrCast(&grantFileCallback),
                .revoke_file = @ptrCast(&revokeFileCallback),
            });
        }

        const total = nat.functions.items.len + nat.async_functions.items.len;
        if (total > 0) {
            log_mod.logger.info("Bridge loaded {d} native function(s):", .{total});
            for (nat.functions.items, 0..) |f, idx| {
                log_mod.logger.info("  [{d}] {s}({s}) -> {s} (sync)", .{ idx, f.name, f.inputType, f.outputType });
            }
            for (nat.async_functions.items, 0..) |f, idx| {
                log_mod.logger.info("  [{d}] {s}({s}) -> {s} (async)", .{ nat.functions.items.len + idx, f.name, f.inputType, f.outputType });
            }
        } else {
            log_mod.logger.warn("Bridge: 0 native functions found in library", .{});
        }
    }
}

/// Detach the library from `self` and give its slot back.
pub fn uninstall(self: *BridgeServer) void {
    if (global_bridge == self) global_bridge = null;
    releaseBridgeSlot(self.callback_slot, self);
    self.callback_slot = null;
    if (self.native) |nat| {
        nat.installHostApi(.{
            .publish_blob = null,
            .send_message = null,
            .async_result = null,
            .grant_file = null,
            .revoke_file = null,
        });
    }
}
