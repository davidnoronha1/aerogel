//! Function registry, permission checks, and invocation for native (sync/async)
//! and built-in `fs_*` functions. Purely executes calls and returns their
//! outputs; knows nothing about peers, frames, queues, or transports.
//!
//! Function ids span every loaded library in load order: library 0's sync
//! functions, library 0's async functions, library 1's sync functions, and so
//! on, followed by the built-in `fs_*` ones. An output remembers which library
//! allocated it, so `freeOutput` always frees with that library's
//! `__aerogel_free_ptr` — freeing library B's memory with library A's would be
//! a cross-allocator free.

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
    /// The library that owns the function. Meaningless for a built-in one.
    lib_idx: usize,
};

pub const OutputOwner = enum {
    native,
    allocator,
};

pub const CallOutput = struct {
    bytes: []const u8,
    owner: OutputOwner,
    /// The library that allocated `bytes` (`.native` only).
    lib_idx: usize = 0,
};

pub const CallResult = union(enum) {
    output: CallOutput,
    /// Async native call started; its result will arrive via `async_result`.
    pending,
    err: []const u8,
};

/// Verify none of the built-in `fs_*` names collide with any library's exports.
pub fn checkBuiltinCollisions(natives: []const NativeCapability) !void {
    for (natives) |nat| {
        for (builtin_fs_mod.function_names) |name| {
            for (nat.functions.items) |f| {
                if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
            }
            for (nat.async_functions.items) |f| {
                if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
            }
        }
    }
}

/// The id of the built-in function that takes and returns JSON under this name.
pub fn findJson(natives: []const NativeCapability, builtin: ?*const BuiltinFs, name: []const u8) ?u16 {
    if (builtin == null or !builtin_fs_mod.takesJson(name)) return null;
    for (builtin_fs_mod.function_names, nativeFunctionCount(natives)..) |n, id| {
        if (std.mem.eql(u8, n, name)) return @intCast(id);
    }
    return null;
}

pub fn nativeFunctionCount(natives: []const NativeCapability) usize {
    var count: usize = 0;
    for (natives) |nat| count += nat.functions.items.len + nat.async_functions.items.len;
    return count;
}

/// Every callable function, in id order: each library's (sync, then async) in
/// load order, and then the built-in ones. Caller frees the slice.
pub fn listFunctions(
    allocator: std.mem.Allocator,
    natives: []const NativeCapability,
    builtin: ?*const BuiltinFs,
) ![]FunctionInfo {
    var list = std.array_list.Managed(FunctionInfo).init(allocator);
    errdefer list.deinit();
    for (natives) |nat| {
        for (nat.functions.items) |f| {
            try list.append(.{ .id = @intCast(list.items.len), .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = false });
        }
        for (nat.async_functions.items) |f| {
            try list.append(.{ .id = @intCast(list.items.len), .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = true });
        }
    }
    if (builtin != null) {
        for (builtin_fs_mod.function_names) |name| {
            try list.append(.{
                .id = @intCast(list.items.len),
                .name = name,
                .inputType = if (builtin_fs_mod.takesJson(name)) "json" else "bytes",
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

const NativeLookup = struct {
    nat: *NativeCapability,
    lib_idx: usize,
    is_async: bool,
    idx: usize,
};

fn lookupNative(natives: []NativeCapability, fn_id: u16) ?NativeLookup {
    var idx: usize = fn_id;
    for (natives, 0..) |*nat, lib_idx| {
        if (idx < nat.functions.items.len) return .{ .nat = nat, .lib_idx = lib_idx, .is_async = false, .idx = idx };
        idx -= nat.functions.items.len;
        if (idx < nat.async_functions.items.len) return .{ .nat = nat, .lib_idx = lib_idx, .is_async = true, .idx = idx };
        idx -= nat.async_functions.items.len;
    }
    return null;
}

/// Look up a function by id in the same order as `listFunctions` without allocating.
pub fn resolve(
    natives: []const NativeCapability,
    builtin: ?*const BuiltinFs,
    fn_id: u16,
) ResolveError!Target {
    if (natives.len == 0 and builtin == null) return error.NoCapabilities;

    if (lookupNative(@constCast(natives), fn_id)) |hit| {
        const name = if (hit.is_async) hit.nat.async_functions.items[hit.idx].name else hit.nat.functions.items[hit.idx].name;
        return .{ .name = name, .is_async = hit.is_async, .lib_idx = hit.lib_idx };
    }
    const n_native = nativeFunctionCount(natives);
    if (builtin != null and fn_id - n_native < builtin_fs_mod.function_names.len) {
        return .{ .name = builtin_fs_mod.function_names[fn_id - n_native], .is_async = false, .lib_idx = 0 };
    }
    return error.UnknownFunction;
}

/// Invoke a native (sync/async) or built-in function by id.
/// For `.output`, the caller must release it via `freeOutput`.
pub fn call(
    allocator: std.mem.Allocator,
    natives: []NativeCapability,
    builtin: ?*BuiltinFs,
    fn_id: u16,
    is_async: bool,
    token: u32,
    payload: []const u8,
) CallResult {
    const in_ptr: [*]const u8 = if (payload.len > 0) payload.ptr else @ptrFromInt(0x1);

    if (is_async) {
        const hit = lookupNative(natives, fn_id) orelse return .{ .err = "Async function not found" };
        if (!hit.is_async) return .{ .err = "Invalid async function id" };
        hit.nat.async_functions.items[hit.idx].func(in_ptr, @intCast(payload.len), token);
        return .pending;
    }

    const n_native = nativeFunctionCount(natives);
    if (fn_id >= n_native) {
        // Built-in filesystem function; its id is after every native one.
        const b = builtin orelse return .{ .err = "Unknown function id" };
        const bi = fn_id - n_native;
        if (bi >= builtin_fs_mod.function_names.len) return .{ .err = "Unknown function id" };
        const out = b.call(builtin_fs_mod.function_names[bi], payload, allocator) catch |err| {
            return .{ .err = @errorName(err) };
        };
        return .{ .output = .{ .bytes = out, .owner = .allocator } };
    }

    const hit = lookupNative(natives, fn_id) orelse return .{ .err = "Unknown function id" };
    if (hit.is_async) return .{ .err = "Unknown function id" };
    var out_ptr: ?*anyopaque = null;
    var out_len: u32 = 0;
    hit.nat.functions.items[hit.idx].func(in_ptr, @intCast(payload.len), &out_ptr, &out_len);
    const out = out_ptr orelse return .{ .err = "Native function returned null pointer" };
    return .{ .output = .{
        .bytes = @as([*]const u8, @ptrCast(out))[0..out_len],
        .owner = .native,
        .lib_idx = hit.lib_idx,
    } };
}

/// Release a call's output: with the allocator that produced it, or with the
/// `__aerogel_free_ptr` of the library that allocated it.
pub fn freeOutput(allocator: std.mem.Allocator, natives: []NativeCapability, out: CallOutput) void {
    switch (out.owner) {
        .allocator => allocator.free(out.bytes),
        .native => if (out.lib_idx < natives.len) natives[out.lib_idx].freeOutput(@ptrCast(@constCast(out.bytes.ptr))),
    }
}
