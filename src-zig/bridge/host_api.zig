//! The C callbacks a native library calls back into, parameterized by `ctx`.
//!
//! Every loaded library gets its own `HostCtx`, so a callback knows which
//! library it came from: an async reply or a blob published by library B must
//! be released with library B's `__aerogel_free_ptr`, never library A's.

const std = @import("std");
const log_mod = @import("../util/log.zig");
const files_mod = @import("../files/grants.zig");
const BridgeServer = @import("bridge.zig").BridgeServer;

/// What a library's `ctx` points at. Owned by the bridge, one per library, and
/// stable for as long as the library may call back.
pub const HostCtx = struct {
    bridge: *BridgeServer,
    lib_idx: usize,
};

fn hostCtxFrom(ctx: ?*anyopaque) ?*HostCtx {
    const ptr = ctx orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn publishBlobCb(ctx: ?*anyopaque, data: ?*anyopaque, len: u32, mime_ptr: [*:0]const u8, owned: c_int) callconv(.c) u64 {
    const host = hostCtxFrom(ctx) orelse return 0;
    if (data == null or len == 0) return 0;
    return host.bridge.blobs.register(data, len, std.mem.span(mime_ptr), owned != 0, host.lib_idx);
}

pub fn sendMessageCb(ctx: ?*anyopaque, topic_ptr: [*:0]const u8, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const host = hostCtxFrom(ctx) orelse return;
    const data_slice: []const u8 = if (data_ptr != null and len > 0)
        @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
    else
        &.{};
    host.bridge.outbox.sendBytes(std.mem.span(topic_ptr), data_slice);
}

fn asyncResultCb(ctx: ?*anyopaque, token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const host = hostCtxFrom(ctx) orelse return;
    host.bridge.deliverAsyncResult(token, host.lib_idx, data_ptr, len);
}

fn grantFileCb(ctx: ?*anyopaque, path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
    const host = hostCtxFrom(ctx) orelse return -1;
    const br = host.bridge;
    const fg = br.files orelse return -1;
    if (out_cap < files_mod.TokenLen) return -1;
    const token = fg.grant(std.mem.span(path_ptr), files_mod.GrantFlags.fromC(flags)) catch return -1;
    @memcpy(out_token[0..files_mod.TokenLen], &token);
    if (out_cap > files_mod.TokenLen) out_token[files_mod.TokenLen] = 0;
    return 0;
}

fn revokeFileCb(ctx: ?*anyopaque, token_ptr: [*:0]const u8) callconv(.c) c_int {
    const host = hostCtxFrom(ctx) orelse return -1;
    const br = host.bridge;
    const fg = br.files orelse return -1;
    return if (fg.revoke(std.mem.span(token_ptr))) 0 else -1;
}

/// Point every loaded library's callbacks at this bridge, each through its own
/// context.
pub fn install(self: *BridgeServer) void {
    for (self.natives, self.host_ctxs, 0..) |*nat, *host_ctx, lib_idx| {
        host_ctx.* = .{ .bridge = self, .lib_idx = lib_idx };
        nat.installHostApi(.{
            .ctx = host_ctx,
            .publish_blob = &publishBlobCb,
            .send_message = &sendMessageCb,
            .async_result = &asyncResultCb,
            .grant_file = &grantFileCb,
            .revoke_file = &revokeFileCb,
        });

        const total = nat.functions.items.len + nat.async_functions.items.len;
        if (total > 0) {
            log_mod.logger.info("Bridge loaded {d} native function(s) from library {d}:", .{ total, lib_idx });
            for (nat.functions.items, 0..) |f, idx| {
                log_mod.logger.info("  [{d}] {s}({s}) -> {s} (sync)", .{ idx, f.name, f.inputType, f.outputType });
            }
            for (nat.async_functions.items, 0..) |f, idx| {
                log_mod.logger.info("  [{d}] {s}({s}) -> {s} (async)", .{ nat.functions.items.len + idx, f.name, f.inputType, f.outputType });
            }
        } else {
            log_mod.logger.warn("Bridge: 0 native functions found in library {d}", .{lib_idx});
        }
    }
}
