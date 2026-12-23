//! Function registry, permission checks, and invocation for native (sync/async)
//! and built-in `fs_*` functions. Purely executes calls and returns their
//! outputs; knows nothing about peers, frames, queues, or transports.

const std = @import("std");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const FunctionInfo = native_mod.FunctionInfo;
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const BuiltinFs = builtin_fs_mod.BuiltinFs;
const PermissionsConfig = @import("../config.zig").PermissionsConfig;

pub const ResolveError = error{
    NoCapabilities,
    UnknownFunction,
};

pub const Target = struct {
    name: []const u8,
    is_async: bool,
};

pub const OutputOwner = enum {
    native,
    allocator,
};

pub const CallOutput = struct {
    bytes: []const u8,
    owner: OutputOwner,
};

pub const CallResult = union(enum) {
    output: CallOutput,
    /// Async native call started; its result will arrive via `async_result`.
    pending,
    err: []const u8,
};

/// Verify none of the built-in `fs_*` names collide with the native library's exports.
pub fn checkBuiltinCollisions(native: ?*const NativeCapability) !void {
    const nat = native orelse return;
    for (builtin_fs_mod.function_names) |name| {
        for (nat.functions.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
        }
        for (nat.async_functions.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
        }
    }
}

pub fn nativeFunctionCount(native: ?*const NativeCapability) usize {
    const nat = native orelse return 0;
    return nat.functions.items.len + nat.async_functions.items.len;
}

/// Every callable function, in id order: the native library's (sync, then
/// async) and then the built-in ones. Caller frees the slice.
pub fn listFunctions(
    allocator: std.mem.Allocator,
    native: ?*const NativeCapability,
    builtin: ?*const BuiltinFs,
) ![]FunctionInfo {
    var list = std.array_list.Managed(FunctionInfo).init(allocator);
    errdefer list.deinit();
    if (native) |nat| {
        const native_list = try nat.allFunctions(allocator);
        defer allocator.free(native_list);
        try list.appendSlice(native_list);
    }
    if (builtin != null) {
        for (builtin_fs_mod.function_names) |name| {
            try list.append(.{
                .id = @intCast(list.items.len),
                .name = name,
                .inputType = "json",
                .outputType = "json",
                .is_async = false,
            });
        }
    }
    return list.toOwnedSlice();
}

/// Permission for one function. Built-in functions are never implied by a
/// missing or wildcard-free list: each must be named (or `*` listed) in
/// `permissions.functions`.
pub fn isAllowed(
    builtin: ?*const BuiltinFs,
    permissions: *const PermissionsConfig,
    name: []const u8,
) bool {
    if (!builtin_fs_mod.isBuiltinName(name) or builtin == null) {
        return permissions.isFunctionAllowed(name);
    }
    const list = permissions.functions orelse return false;
    for (list) |p| {
        if (std.mem.eql(u8, p, "*") or std.mem.eql(u8, p, name)) return true;
    }
    return false;
}

/// Look up a function by id in the same order as `listFunctions` without allocating.
pub fn resolve(
    native: ?*const NativeCapability,
    builtin: ?*const BuiltinFs,
    fn_id: u16,
) ResolveError!Target {
    if (native == null and builtin == null) return error.NoCapabilities;

    var idx: usize = fn_id;
    if (native) |nat| {
        if (idx < nat.functions.items.len) {
            return .{ .name = nat.functions.items[idx].name, .is_async = false };
        }
        idx -= nat.functions.items.len;
        if (idx < nat.async_functions.items.len) {
            return .{ .name = nat.async_functions.items[idx].name, .is_async = true };
        }
        idx -= nat.async_functions.items.len;
    }
    if (builtin != null and idx < builtin_fs_mod.function_names.len) {
        return .{ .name = builtin_fs_mod.function_names[idx], .is_async = false };
    }
    return error.UnknownFunction;
}

/// Invoke a native (sync/async) or built-in function by id.
/// For `.output`, the caller must release it via `freeOutput`.
pub fn call(
    allocator: std.mem.Allocator,
    native: ?*NativeCapability,
    builtin: ?*BuiltinFs,
    fn_id: u16,
    is_async: bool,
    token: u32,
    payload: []const u8,
) CallResult {
    const native_count = nativeFunctionCount(native);

    if (is_async) {
        const nat = native orelse return .{ .err = "Async function not found" };
        const sync_count = nat.functions.items.len;
        if (fn_id < sync_count) return .{ .err = "Invalid async function id" };
        const async_idx = fn_id - sync_count;
        if (async_idx >= nat.async_functions.items.len) return .{ .err = "Async function not found" };
        const in_ptr: [*]const u8 = if (payload.len > 0) payload.ptr else @ptrFromInt(0x1);
        nat.async_functions.items[async_idx].func(in_ptr, @intCast(payload.len), token);
        return .pending;
    }

    if (fn_id >= native_count) {
        // Built-in filesystem function; its id is after every native one.
        const b = builtin orelse return .{ .err = "Unknown function id" };
        const bi = fn_id - native_count;
        if (bi >= builtin_fs_mod.function_names.len) return .{ .err = "Unknown function id" };
        const out = b.call(builtin_fs_mod.function_names[bi], payload, allocator) catch |err| {
            return .{ .err = @errorName(err) };
        };
        return .{ .output = .{ .bytes = out, .owner = .allocator } };
    }

    const nat = native.?; // `native_count` is zero without a library.
    if (fn_id >= nat.functions.items.len) return .{ .err = "Unknown function id" };
    var out_ptr: ?*anyopaque = null;
    var out_len: u32 = 0;
    const in_ptr: [*]const u8 = if (payload.len > 0) payload.ptr else @ptrFromInt(0x1);
    nat.functions.items[fn_id].func(in_ptr, @intCast(payload.len), &out_ptr, &out_len);
    const out = out_ptr orelse return .{ .err = "Native function returned null pointer" };
    return .{ .output = .{
        .bytes = @as([*]const u8, @ptrCast(out))[0..out_len],
        .owner = .native,
    } };
}

pub fn freeOutput(allocator: std.mem.Allocator, native: ?*NativeCapability, out: CallOutput) void {
    switch (out.owner) {
        .allocator => allocator.free(out.bytes),
        .native => if (native) |nat| nat.freeOutput(@constCast(@ptrCast(out.bytes.ptr))),
    }
}

test "caller: resolve distinguishes missing capabilities and unknown ids" {
    try std.testing.expectError(error.NoCapabilities, resolve(null, null, 0));

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const files = try @import("../files/grants.zig").FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]builtin_fs_mod.Root{.{ .path = "." }};
    const b = (try builtin_fs_mod.BuiltinFs.init(alloc, root, .{ .roots = &roots }, files, null)).?;
    defer b.deinit();

    const first = try resolve(null, b, 0);
    try std.testing.expectEqualStrings(builtin_fs_mod.function_names[0], first.name);
    try std.testing.expect(!first.is_async);

    try std.testing.expectError(error.UnknownFunction, resolve(null, b, @intCast(builtin_fs_mod.function_names.len)));

    const res = call(alloc, null, b, 0, false, 1, "{}");
    switch (res) {
        .output => |out| {
            defer freeOutput(alloc, null, out);
            try std.testing.expectEqual(OutputOwner.allocator, out.owner);
            try std.testing.expect(out.bytes.len > 0);
        },
        else => return error.TestUnexpectedResult,
    }

    const bad = call(alloc, null, b, 0, true, 1, "{}");
    switch (bad) {
        .err => |msg| try std.testing.expectEqualStrings("Async function not found", msg),
        else => return error.TestUnexpectedResult,
    }
}
