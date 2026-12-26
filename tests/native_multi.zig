//! Multi-library native loading: id spanning, per-library ownership on free,
//! manifest listing, duplicate message detection, and permission filtering.

const std = @import("std");
const native_mod = @import("../src-zig/native.zig");
const NativeCapability = native_mod.NativeCapability;
const caller = @import("../src-zig/bridge/caller.zig");
const manifest_mod = @import("../src-zig/bridge/manifest.zig");
const host_api = @import("../src-zig/bridge/host_api.zig");
const BridgeServer = @import("../src-zig/bridge/bridge.zig").BridgeServer;

const alloc = std.testing.allocator;
const io = std.testing.io;

var freed_lib0: usize = 0;
var freed_lib1: usize = 0;
var last_free0: ?*anyopaque = null;
var last_free1: ?*anyopaque = null;
var dummy_out0: u64 = 0x1111;
var dummy_out1: u64 = 0x2222;

fn freeLib0(ptr: ?*anyopaque) callconv(.c) void {
    freed_lib0 += 1;
    last_free0 = ptr;
}

fn freeLib1(ptr: ?*anyopaque) callconv(.c) void {
    freed_lib1 += 1;
    last_free1 = ptr;
}

fn syncLib0(_: [*]const u8, _: u32, out_ptr: *?*anyopaque, out_len: *u32) callconv(.c) void {
    out_ptr.* = @ptrCast(&dummy_out0);
    out_len.* = @sizeOf(u64);
}

fn syncLib1(_: [*]const u8, _: u32, out_ptr: *?*anyopaque, out_len: *u32) callconv(.c) void {
    out_ptr.* = @ptrCast(&dummy_out1);
    out_len.* = @sizeOf(u64);
}

fn asyncLib0(_: [*]const u8, _: u32, _: u32) callconv(.c) void {}

fn mockLib(free_fn: *const fn (?*anyopaque) callconv(.c) void) NativeCapability {
    return .{
        .dll = null,
        .allocator = alloc,
        .functions = std.array_list.Managed(native_mod.SyncFn).init(alloc),
        .async_functions = std.array_list.Managed(native_mod.AsyncFn).init(alloc),
        .messages = std.array_list.Managed(native_mod.MessageDef).init(alloc),
        .host_api = .{},
        ._free_ptr = free_fn,
        ._free_ptr_resolved = true,
    };
}

test "multi-library: ids span libraries and freeOutput uses owning library" {
    freed_lib0 = 0;
    freed_lib1 = 0;
    last_free0 = null;
    last_free1 = null;

    var libs = [_]NativeCapability{ mockLib(&freeLib0), mockLib(&freeLib1) };
    defer for (&libs) |*l| l.deinit();

    try libs[0].functions.append(.{ .name = "lib0_sync", .inputType = "", .outputType = "", .func = &syncLib0 });
    try libs[0].async_functions.append(.{ .name = "lib0_async", .inputType = "", .outputType = "", .func = &asyncLib0 });
    try libs[1].functions.append(.{ .name = "lib1_sync", .inputType = "", .outputType = "", .func = &syncLib1 });

    // Order: lib0 sync (0), lib0 async (1), lib1 sync (2)
    try std.testing.expectEqual(@as(usize, 3), caller.nativeFunctionCount(&libs));
    const list = try caller.listFunctions(alloc, &libs, null);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("lib0_sync", list[0].name);
    try std.testing.expectEqual(@as(u32, 0), list[0].id);
    try std.testing.expectEqualStrings("lib0_async", list[1].name);
    try std.testing.expect(list[1].is_async);
    try std.testing.expectEqualStrings("lib1_sync", list[2].name);
    try std.testing.expectEqual(@as(u32, 2), list[2].id);

    const t2 = try caller.resolve(&libs, null, 2);
    try std.testing.expectEqualStrings("lib1_sync", t2.name);
    try std.testing.expect(!t2.is_async);
    try std.testing.expectEqual(@as(usize, 1), t2.lib_idx);

    const r0 = caller.call(alloc, &libs, null, 0, false, 1, &.{});
    try std.testing.expectEqual(@as(usize, 0), r0.output.lib_idx);
    caller.freeOutput(alloc, &libs, r0.output);
    try std.testing.expectEqual(@as(usize, 1), freed_lib0);
    try std.testing.expectEqual(@as(usize, 0), freed_lib1);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&dummy_out0)), last_free0);

    const r1 = caller.call(alloc, &libs, null, 2, false, 2, &.{});
    try std.testing.expectEqual(@as(usize, 1), r1.output.lib_idx);
    caller.freeOutput(alloc, &libs, r1.output);
    try std.testing.expectEqual(@as(usize, 1), freed_lib0);
    try std.testing.expectEqual(@as(usize, 1), freed_lib1);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&dummy_out1)), last_free1);
}

test "multi-library: manifest lists all libraries, respects permissions, rejects duplicate message names" {
    var libs = [_]NativeCapability{ mockLib(&freeLib0), mockLib(&freeLib1) };
    defer for (&libs) |*l| l.deinit();

    try libs[0].functions.append(.{ .name = "a_fn", .inputType = "", .outputType = "", .func = &syncLib0 });
    try libs[1].functions.append(.{ .name = "b_fn", .inputType = "", .outputType = "", .func = &syncLib1 });
    try libs[0].messages.append(.{ .name = "MsgA", .size = 4, .align_ = 4, .fields = try alloc.alloc(native_mod.MessageFieldDef, 0) });
    try libs[1].messages.append(.{ .name = "MsgB", .size = 8, .align_ = 4, .fields = try alloc.alloc(native_mod.MessageFieldDef, 0) });

    const br = try BridgeServer.init(alloc, io, &libs, .{ .functions = &.{"b_fn"} });
    defer br.deinit();
    host_api.install(br);

    const manifest = try manifest_mod.build(br, 1);
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"a_fn\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"b_fn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"MsgA\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"MsgB\"") != null);

    // Duplicate message struct name across libraries fails cleanly.
    try libs[1].messages.append(.{ .name = "MsgA", .size = 4, .align_ = 4, .fields = try alloc.alloc(native_mod.MessageFieldDef, 0) });
    try std.testing.expectError(error.DuplicateMessageType, manifest_mod.build(br, 2));
}

test "multi-library: blob release routes to owning library" {
    freed_lib0 = 0;
    freed_lib1 = 0;

    var libs = [_]NativeCapability{ mockLib(&freeLib0), mockLib(&freeLib1) };
    defer for (&libs) |*l| l.deinit();

    const br = try BridgeServer.init(alloc, io, &libs, null);
    _ = br.blobs.register(@ptrCast(&dummy_out1), 8, "application/octet-stream", true, 1);
    br.deinit();

    try std.testing.expectEqual(@as(usize, 0), freed_lib0);
    try std.testing.expectEqual(@as(usize, 1), freed_lib1);
}
