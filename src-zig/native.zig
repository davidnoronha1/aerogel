const std = @import("std");
const platform = @import("platform/platform.zig");
const builtin = @import("builtin");
const log_mod = @import("util/log.zig");

fn checkLibcDependency(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
    defer file.close(io);
    var buf: [128 * 1024]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return false;
    const slice = buf[0..n];
    if (std.mem.find(u8, slice, "libc.so") != null or
        std.mem.find(u8, slice, "GLIBC_") != null or
        std.mem.find(u8, slice, "libm.so") != null or
        std.mem.find(u8, slice, "libpthread.so") != null)
    {
        return true;
    }
    return false;
}

// Mirrors runtime/aerogel.h structs exactly — extern layout must match C.
pub const AgField = extern struct {
    name: ?[*:0]const u8,
    type: u8,
    elem_type: u8,
    offset: u32,
    msg: ?*const AgMsg,
};

pub const AgMsg = extern struct {
    name: ?[*:0]const u8,
    size: u32,
    align_: u32,
    n_fields: u32,
    fields: ?[*]const AgField,
};

pub const AerogelFnDef = extern struct {
    funcPtr: ?*const anyopaque,
    name: ?[*:0]const u8,
    inputType: ?[*:0]const u8,
    outputType: ?[*:0]const u8,
};

pub const AerogelAsyncFnDef = extern struct {
    funcPtr: ?*const anyopaque,
    name: ?[*:0]const u8,
    inputType: ?[*:0]const u8,
    outputType: ?[*:0]const u8,
};

pub const AerogelHostApi = extern struct {
    publish_blob: ?*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64,
    send_message: ?*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void,
    async_result: ?*const fn (u32, ?*const anyopaque, u32) callconv(.c) void,
    // Optional file-capability hooks (appended for ABI backwards compatibility).
    grant_file: ?*const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = null,
    revoke_file: ?*const fn ([*:0]const u8) callconv(.c) c_int = null,
};

// Function wrappers
pub const SyncFn = struct {
    name: []const u8,
    inputType: []const u8,
    outputType: []const u8,
    func: *const fn ([*]const u8, u32, *?*anyopaque, *u32) callconv(.c) void,
    is_async: bool = false,
};

pub const AsyncFn = struct {
    name: []const u8,
    inputType: []const u8,
    outputType: []const u8,
    func: *const fn ([*]const u8, u32, u32) callconv(.c) void,
    is_async: bool = true,
};

pub const MessageFieldDef = struct {
    name: []const u8,
    type: u8,
    elem_type: u8,
    offset: u32,
    msg: ?[]const u8 = null,
};

pub const MessageDef = struct {
    name: []const u8,
    size: u32,
    align_: u32,
    fields: []const MessageFieldDef,
};

pub const NativeCapability = struct {
    dll: platform.dynlib.Library,
    allocator: std.mem.Allocator,
    functions: std.array_list.Managed(SyncFn),
    async_functions: std.array_list.Managed(AsyncFn),
    messages: std.array_list.Managed(MessageDef),
    host_api: AerogelHostApi,
    // we keep host_api alive as global
    _on_message: ?*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = null,
    _on_message_resolved: bool = false,
    _free_ptr: ?*const fn (?*anyopaque) callconv(.c) void = null,
    _free_ptr_resolved: bool = false,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !NativeCapability {
        if (!builtin.link_libc) {
            if (checkLibcDependency(io, path)) {
                log_mod.logger.warn("Native library '{s}' depends on libc (glibc/libc.so.6), but this aerogel binary is compiled without libc (aerogel-nolibc). Skipping native library load.", .{path});
                return error.LibcDependencyInNolibcHost;
            }
        }

        var dll = try platform.dynlib.Library.open(path);
        errdefer dll.close();

        var self = NativeCapability{
            .dll = dll,
            .allocator = allocator,
            .functions = std.array_list.Managed(SyncFn).init(allocator),
            .async_functions = std.array_list.Managed(AsyncFn).init(allocator),
            .messages = std.array_list.Managed(MessageDef).init(allocator),
            .host_api = .{ .publish_blob = null, .send_message = null, .async_result = null, .grant_file = null, .revoke_file = null },
        };

        try self.loadFunctions();
        try self.loadMessages();
        try self.loadAsyncFunctions();
        return self;
    }

    fn loadFunctions(self: *NativeCapability) !void {
        const sym = self.dll.lookup(*const fn () callconv(.c) ?[*]const AerogelFnDef, "__aerogel_export_functions") orelse return error.MissingExport;
        const ptr = sym() orelse return;
        var i: usize = 0;
        while (true) : (i += 1) {
            const def = ptr[i];
            const name_ptr = def.name orelse break;
            const name = std.mem.span(name_ptr);
            const inTy = if (def.inputType) |t| std.mem.span(t) else "";
            const outTy = if (def.outputType) |t| std.mem.span(t) else "";
            const func_ptr = def.funcPtr orelse break;
            const func: *const fn ([*]const u8, u32, *?*anyopaque, *u32) callconv(.c) void = @ptrCast(@alignCast(func_ptr));
            try self.functions.append(.{
                .name = name,
                .inputType = inTy,
                .outputType = outTy,
                .func = func,
            });
        }
    }

    fn loadAsyncFunctions(self: *NativeCapability) !void {
        const sym = self.dll.lookup(*const fn () callconv(.c) ?[*]const AerogelAsyncFnDef, "__aerogel_export_async_functions") orelse return;
        const ptr = sym() orelse return;
        var i: usize = 0;
        while (true) : (i += 1) {
            const def = ptr[i];
            const name_ptr = def.name orelse break;
            const name = std.mem.span(name_ptr);
            const inTy = if (def.inputType) |t| std.mem.span(t) else "";
            const outTy = if (def.outputType) |t| std.mem.span(t) else "";
            const func_ptr = def.funcPtr orelse break;
            const func: *const fn ([*]const u8, u32, u32) callconv(.c) void = @ptrCast(@alignCast(func_ptr));
            try self.async_functions.append(.{
                .name = name,
                .inputType = inTy,
                .outputType = outTy,
                .func = func,
            });
        }
    }

    fn loadMessages(self: *NativeCapability) !void {
        const sym = self.dll.lookup(*const fn () callconv(.c) ?[*]const ?*const AgMsg, "__aerogel_export_messages") orelse return;
        const list = sym() orelse return;
        var count: usize = 0;
        while (list[count] != null) count += 1;
        if (count == 0) return;
        // map ptr -> name
        var name_by_ptr = std.AutoHashMap(usize, []const u8).init(self.allocator);
        defer name_by_ptr.deinit();
        for (0..count) |idx| {
            const m = list[idx].?;
            if (m.name) |mn| {
                const name = std.mem.span(mn);
                try name_by_ptr.put(@intFromPtr(m), name);
            }
        }
        for (0..count) |idx| {
            const m = list[idx].?;
            const name = name_by_ptr.get(@intFromPtr(m)) orelse continue;
            const m_fields = m.fields orelse continue;
            var fields = try self.allocator.alloc(MessageFieldDef, m.n_fields);
            for (0..m.n_fields) |fi| {
                const f = m_fields[fi];
                const fname = if (f.name) |fnm| std.mem.span(fnm) else "";
                const msg_name: ?[]const u8 = if (f.msg) |mp| name_by_ptr.get(@intFromPtr(mp)) else null;
                fields[fi] = .{
                    .name = fname,
                    .type = f.type,
                    .elem_type = f.elem_type,
                    .offset = f.offset,
                    .msg = msg_name,
                };
            }
            try self.messages.append(.{
                .name = name,
                .size = m.size,
                .align_ = m.align_,
                .fields = fields,
            });
        }
    }

    pub fn installHostApi(self: *NativeCapability, api: AerogelHostApi) void {
        self.host_api = api;
        if (self.dll.lookup(*const fn (*const AerogelHostApi) callconv(.c) void, "__aerogel_set_host")) |set_host| {
            set_host(&self.host_api);
        } else if (self.dll.lookup(*const fn (*const AerogelHostApi) callconv(.c) void, "__aerogel_init")) |init_fn| {
            init_fn(&self.host_api);
        }
    }

    pub fn callRaw(self: *NativeCapability, name: []const u8, input: []const u8) !struct { ptr: ?*anyopaque, len: u32 } {
        for (self.functions.items) |f| if (std.mem.eql(u8, f.name, name)) {
            var out_ptr: ?*anyopaque = null;
            var out_len: u32 = 0;
            const in_ptr: [*]const u8 = if (input.len > 0) input.ptr else @ptrFromInt(0x1);
            f.func(in_ptr, @intCast(input.len), &out_ptr, &out_len);
            if (out_ptr == null) out_len = 0;
            return .{ .ptr = out_ptr, .len = out_len };
        };
        return error.FunctionNotFound;
    }

    pub fn freeOutput(self: *NativeCapability, ptr: ?*anyopaque) void {
        if (ptr == null) return;
        if (!self._free_ptr_resolved) {
            self._free_ptr_resolved = true;
            self._free_ptr = self.dll.lookup(*const fn (?*anyopaque) callconv(.c) void, "__aerogel_free_ptr");
        }
        if (self._free_ptr) |fp| fp(ptr);
    }

    /// Whether the library exports `__aerogel_on_message`.
    pub fn listensForMessages(self: *NativeCapability) bool {
        if (!self._on_message_resolved) {
            self._on_message_resolved = true;
            self._on_message = self.dll.lookup(*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void, "__aerogel_on_message");
        }
        return self._on_message != null;
    }

    pub fn trySendMessageToNative(self: *NativeCapability, topic: []const u8, data: []const u8) bool {
        if (!self.listensForMessages()) return false;
        const handler = self._on_message.?;
        // need null-terminated topic
        var buf: [512]u8 = undefined;
        const len = @min(topic.len, buf.len - 1);
        @memcpy(buf[0..len], topic[0..len]);
        buf[len] = 0;
        const c_topic: [*:0]const u8 = @ptrCast(&buf[0]);
        const data_ptr: ?*const anyopaque = if (data.len > 0) @ptrCast(data.ptr) else null;
        handler(c_topic, data_ptr, @intCast(data.len));
        return true;
    }

    pub fn deinit(self: *NativeCapability) void {
        self.dll.close();
        self.functions.deinit();
        self.async_functions.deinit();
        for (self.messages.items) |m| {
            self.allocator.free(m.fields);
        }
        self.messages.deinit();
    }

    pub fn allFunctions(self: *const NativeCapability, allocator: std.mem.Allocator) ![]FunctionInfo {
        var list = std.array_list.Managed(FunctionInfo).init(allocator);
        for (self.functions.items, 0..) |f, i| try list.append(.{ .id = @intCast(i), .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = false });
        for (self.async_functions.items) |f| {
            const id: u32 = @intCast(list.items.len);
            try list.append(.{ .id = id, .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = true });
        }
        return list.toOwnedSlice();
    }
};

pub const FunctionInfo = struct {
    id: u32,
    name: []const u8,
    inputType: []const u8,
    outputType: []const u8,
    is_async: bool,
};
