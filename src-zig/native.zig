const std = @import("std");

// Mirrors runtime/aerogel.h structs exactly — extern layout must match C.
pub const AgField = extern struct {
    name: [*:0]const u8,
    type: u8,
    elem_type: u8,
    offset: u32,
    msg: ?*const AgMsg,
};

pub const AgMsg = extern struct {
    name: [*:0]const u8,
    size: u32,
    align_: u32,
    n_fields: u32,
    fields: [*]const AgField,
};

pub const AerogelFnDef = extern struct {
    funcPtr: ?*const anyopaque,
    name: [*:0]const u8,
    inputType: [*:0]const u8,
    outputType: [*:0]const u8,
};

pub const AerogelAsyncFnDef = extern struct {
    funcPtr: ?*const anyopaque,
    name: [*:0]const u8,
    inputType: [*:0]const u8,
    outputType: [*:0]const u8,
};

pub const AerogelHostApi = extern struct {
    publish_blob: ?*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64,
    send_message: ?*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void,
    async_result: ?*const fn (u32, ?*const anyopaque, u32) callconv(.c) void,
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
};

pub const MessageField = struct {
    name: []const u8,
    type: u8,
    elem_type: u8,
    offset: u32,
    msg: ?[]const u8,
};

pub const MessageDef = struct {
    name: []const u8,
    size: u32,
    align_: u32,
    fields: []MessageField,
};

pub const NativeCapability = struct {
    dll: std.DynLib,
    allocator: std.mem.Allocator,
    functions: std.ArrayList(SyncFn),
    async_functions: std.ArrayList(AsyncFn),
    messages: std.ArrayList(MessageDef),
    host_api: AerogelHostApi,
    // we keep host_api alive as global
    _on_message: ?*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = null,
    _on_message_resolved: bool = false,
    _free_ptr: ?*const fn (?*anyopaque) callconv(.c) void = null,
    _free_ptr_resolved: bool = false,

    pub fn load(allocator: std.mem.Allocator, path: []const u8) !NativeCapability {
        var dll = try std.DynLib.open(path);
        errdefer dll.close();

        var self = NativeCapability{
            .dll = dll,
            .allocator = allocator,
            .functions = .empty,
            .async_functions = .empty,
            .messages = .empty,
            .host_api = .{ .publish_blob = null, .send_message = null, .async_result = null },
        };

        try self.loadFunctions();
        try self.loadMessages();
        try self.loadAsyncFunctions();
        return self;
    }

    fn loadFunctions(self: *NativeCapability) !void {
        const sym = self.dll.lookup(*const fn () callconv(.c) ?*const AerogelFnDef, "__aerogel_export_functions") orelse return error.MissingExport;
        const ptr = sym() orelse return;
        var i: usize = 0;
        while (true) : (i += 1) {
            const def = ptr[i];
            if (@intFromPtr(def.name) == 0) break;
            const name = std.mem.span(def.name);
            const inTy = std.mem.span(def.inputType);
            const outTy = std.mem.span(def.outputType);
            const func: *const fn ([*]const u8, u32, *?*anyopaque, *u32) callconv(.c) void = @ptrCast(def.funcPtr orelse continue);
            try self.functions.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .inputType = try self.allocator.dupe(u8, inTy),
                .outputType = try self.allocator.dupe(u8, outTy),
                .func = func,
            });
        }
    }

    fn loadAsyncFunctions(self: *NativeCapability) !void {
        const sym = self.dll.lookup(*const fn () callconv(.c) ?*const AerogelAsyncFnDef, "__aerogel_export_async_functions") orelse return;
        const ptr = sym() orelse return;
        var i: usize = 0;
        while (true) : (i += 1) {
            const def = ptr[i];
            if (@intFromPtr(def.name) == 0) break;
            const name = std.mem.span(def.name);
            const inTy = std.mem.span(def.inputType);
            const outTy = std.mem.span(def.outputType);
            const func: *const fn ([*]const u8, u32, u32) callconv(.c) void = @ptrCast(def.funcPtr orelse continue);
            try self.async_functions.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .inputType = try self.allocator.dupe(u8, inTy),
                .outputType = try self.allocator.dupe(u8, outTy),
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
            const name = std.mem.span(m.name);
            try name_by_ptr.put(@intFromPtr(m), try self.allocator.dupe(u8, name));
        }
        for (0..count) |idx| {
            const m = list[idx].?;
            const name = name_by_ptr.get(@intFromPtr(m)).?;
            var fields = try self.allocator.alloc(MessageField, m.n_fields);
            for (0..m.n_fields) |fi| {
                const f = m.fields[fi];
                const fname = std.mem.span(f.name);
                const msg_name: ?[]const u8 = if (f.msg) |mp| name_by_ptr.get(@intFromPtr(mp)) else null;
                fields[fi] = .{
                    .name = try self.allocator.dupe(u8, fname),
                    .type = f.type,
                    .elem_type = f.elem_type,
                    .offset = f.offset,
                    .msg = if (msg_name) |n| try self.allocator.dupe(u8, n) else null,
                };
            }
            try self.messages.append(self.allocator, .{
                .name = name,
                .size = m.size,
                .align_ = m.align_,
                .fields = fields,
            });
        }
    }

    pub fn installHostApi(self: *NativeCapability, publish: ?*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64, send: ?*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void, async_res: ?*const fn (u32, ?*const anyopaque, u32) callconv(.c) void) void {
        self.host_api.publish_blob = publish;
        self.host_api.send_message = send;
        self.host_api.async_result = async_res;
        const set_host = self.dll.lookup(*const fn (*const AerogelHostApi) callconv(.c) void, "__aerogel_set_host") orelse return;
        set_host(&self.host_api);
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
            self._free_ptr = self.dll.lookup(@TypeOf(self._free_ptr), "__aerogel_free_ptr");
        }
        if (self._free_ptr) |fp| fp(ptr);
    }

    pub fn trySendMessageToNative(self: *NativeCapability, topic: []const u8, data: []const u8) bool {
        if (!self._on_message_resolved) {
            self._on_message_resolved = true;
            self._on_message = self.dll.lookup(@TypeOf(self._on_message), "__aerogel_on_message");
        }
        const handler = self._on_message orelse return false;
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
        // leak strings for now — process lifetime
    }

    pub fn allFunctions(self: *const NativeCapability, allocator: std.mem.Allocator) ![]FunctionInfo {
        var list: std.ArrayList(FunctionInfo) = .empty;
        for (self.functions.items, 0..) |f, i| try list.append(allocator, .{ .id = @intCast(i), .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = false });
        for (self.async_functions.items) |f| {
            const id: u32 = @intCast(list.items.len);
            try list.append(allocator, .{ .id = id, .name = f.name, .inputType = f.inputType, .outputType = f.outputType, .is_async = true });
        }
        return list.toOwnedSlice(allocator);
    }
};

pub const FunctionInfo = struct {
    id: u32,
    name: []const u8,
    inputType: []const u8,
    outputType: []const u8,
    is_async: bool,
};
