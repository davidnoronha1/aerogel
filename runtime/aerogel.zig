// Aerogel pure Zig native runtime — flat-arena messages, no codegen.
// Mirrors runtime/aerogel.h layout exactly; the JS runtime (runtime/aerogel.js)
// compiles accessors from the descriptors the native library exports.
//
// Wire layout (same as C):
//   0x00  root struct, fixed size
//   tail: strings, bytes, array bodies, nested structs
//   All references are u32 offsets from buffer start; 0 == null/empty.

const std = @import("std");

// ---------------------------------------------------------------------------
// Wire type constants — must match runtime/aerogel.h enum ag_type + aerogel.js T
// ---------------------------------------------------------------------------
pub const AG_BOOL: u8 = 1;
pub const AG_I32: u8 = 2;
pub const AG_U32: u8 = 3;
pub const AG_I64: u8 = 4;
pub const AG_U64: u8 = 5;
pub const AG_F32: u8 = 6;
pub const AG_F64: u8 = 7;
pub const AG_STR: u8 = 8;
pub const AG_BYTES: u8 = 9;
pub const AG_BLOB: u8 = 10;
pub const AG_MSG: u8 = 11;
pub const AG_ARRAY: u8 = 12;

// ---------------------------------------------------------------------------
// ABI structs — exact extern layout must match src-zig/native.zig
// ---------------------------------------------------------------------------
pub const AgField = extern struct {
    name: ?[*:0]const u8 = null,
    type: u8 = 0,
    elem_type: u8 = 0,
    offset: u32 = 0,
    msg: ?*const AgMsg = null,
};

pub const AgMsg = extern struct {
    name: ?[*:0]const u8 = null,
    size: u32 = 0,
    align_: u32 = 0,
    n_fields: u32 = 0,
    fields: ?[*]const AgField = null,
};

pub const AerogelFnDef = extern struct {
    funcPtr: ?*const anyopaque = null,
    name: ?[*:0]const u8 = null,
    inputType: ?[*:0]const u8 = null,
    outputType: ?[*:0]const u8 = null,
};

pub const AerogelAsyncFnDef = extern struct {
    funcPtr: ?*const anyopaque = null,
    name: ?[*:0]const u8 = null,
    inputType: ?[*:0]const u8 = null,
    outputType: ?[*:0]const u8 = null,
};

pub const AerogelHostApi = extern struct {
    ctx: ?*anyopaque = null,
    publish_blob: ?*const fn (?*anyopaque, ?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 = null,
    send_message: ?*const fn (?*anyopaque, [*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = null,
    async_result: ?*const fn (?*anyopaque, u32, ?*const anyopaque, u32) callconv(.c) void = null,
    grant_file: ?*const fn (?*anyopaque, [*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = null,
    revoke_file: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) c_int = null,
};

// ---------------------------------------------------------------------------
// Host API global — set by __aerogel_set_host
// ---------------------------------------------------------------------------
var _host: ?*const AerogelHostApi = null;

pub export fn __aerogel_set_host(api: ?*const AerogelHostApi) callconv(.c) void {
    _host = api;
}

// Buffers come from libc's allocator, as in aerogel.h: the native library
// controls both alloc and free.

/// A buffer for an `AG_BLOB_OWNED` payload. The host frees it with
/// `__aerogel_free_ptr` once served, so it must come from here (or `malloc`).
pub fn blobBuf(len: u32) ?[]u8 {
    const p: [*]u8 = @ptrCast(std.c.malloc(@max(len, 1)) orelse return null);
    return p[0..len];
}

pub export fn __aerogel_free_ptr(ptr: ?*anyopaque) callconv(.c) void {
    std.c.free(ptr);
}

// ---------------------------------------------------------------------------
// Wire types exposed to user
// ---------------------------------------------------------------------------
pub const String = extern struct {
    off: u32 = 0,
    len: u32 = 0,

    pub fn slice(self: @This(), raw: []const u8) []const u8 {
        if (self.len == 0 or self.off == 0) return "";
        // raw is the entire message buffer; off is message-relative.
        // Caller guarantees raw was validated.
        return raw[self.off .. self.off + self.len];
    }
};

pub const Bytes = extern struct {
    off: u32 = 0,
    len: u32 = 0,

    pub fn slice(self: @This(), raw: []const u8) []const u8 {
        if (self.len == 0 or self.off == 0) return &[_]u8{};
        return raw[self.off .. self.off + self.len];
    }
};

pub const Blob = extern struct {
    id: u64 = 0,
};

pub fn Array(comptime T: type) type {
    return extern struct {
        off: u32 = 0,
        count: u32 = 0,

        pub const _aerogel_array_elem = T;

        pub fn slice(self: @This(), raw: []const u8) []const T {
            if (self.count == 0 or self.off == 0) return &[_]T{};
            const ptr: [*]const T = @ptrCast(@alignCast(raw.ptr + self.off));
            return ptr[0..self.count];
        }

        pub fn get(self: @This(), raw: []const u8, idx: usize) T {
            const s = self.slice(raw);
            return s[idx];
        }
    };
}

// ---------------------------------------------------------------------------
// Arena — flat bump allocator whose buffer IS the message.
// Backed by malloc; also exposes a standard std.mem.Allocator interface so
// callers can use `arena.allocator().dupe()`, `std.ArrayList`, `std.fmt`, etc.
// Matches C's aerogel_arena semantics (zero padding, sticky failed).
// Wire types (String/Bytes/Array) remain offset/len for JS flat-arena decoding,
// but `slice()` / `allocator()` make them ergonomic as regular Zig slices.
// ---------------------------------------------------------------------------
pub const Arena = struct {
    buf: ?[*]u8 = null,
    cap: u32 = 0,
    len: u32 = 0,
    failed: bool = false,

    pub fn init(self: *Arena, hint: u32) bool {
        const cap: u32 = if (hint < 256) 256 else hint;
        const ptr: [*]u8 = @ptrCast(std.c.malloc(cap) orelse {
            self.buf = null;
            self.cap = 0;
            self.len = 0;
            self.failed = true;
            return false;
        });
        self.buf = ptr;
        self.cap = cap;
        self.len = 0;
        self.failed = false;
        return true;
    }

    pub fn deinit(self: *Arena) void {
        if (self.buf) |p| {
            std.c.free(p);
            self.buf = null;
            self.cap = 0;
            self.len = 0;
        }
    }

    // Take ownership — caller must free via __aerogel_free_ptr.
    pub fn takeBuf(self: *Arena) struct { ptr: ?[*]u8, len: u32 } {
        const p = self.buf;
        const l = self.len;
        self.buf = null;
        self.cap = 0;
        self.len = 0;
        return .{ .ptr = p, .len = l };
    }

    fn grow(self: *Arena, need: u32) bool {
        if (self.failed) return false;
        var cap = self.cap;
        while (cap < need) {
            if (cap > 0x7fffffff) {
                self.failed = true;
                return false;
            }
            cap *= 2;
        }
        const new_ptr: [*]u8 = @ptrCast(std.c.realloc(self.buf, cap) orelse {
            self.failed = true;
            return false;
        });
        self.buf = new_ptr;
        self.cap = cap;
        return true;
    }

    // Standard Zig allocator interface — bump allocation inside the flat buffer.
    pub fn allocator(self: *Arena) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocFn,
        .resize = resizeFn,
        .free = freeFn,
        .remap = remapFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (len == 0) return @as([*]u8, @ptrFromInt(0x1)); // non-null sentinel for 0-len
        if (len > 0xffffffff) return null;
        const aln: u32 = @intCast(alignment.toByteUnits());
        const off = self.alloc(@intCast(len), aln);
        if (self.failed or off == 0 and len != 0) return null;
        return self.buf.? + off;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.buf == null) return false;
        if (memory.len == 0) return new_len == 0;
        const buf_start = @intFromPtr(self.buf.?);
        const mem_start = @intFromPtr(memory.ptr);
        if (mem_start < buf_start or mem_start >= buf_start + self.len) return false;
        const off = mem_start - buf_start;
        if (off + memory.len != self.len) return false; // only last allocation can resize
        if (new_len <= memory.len) {
            self.len = @intCast(off + new_len);
            return true;
        }
        const new_end: u32 = @intCast(off + new_len);
        if (new_end > self.cap) {
            if (!self.grow(new_end)) return false;
        }
        @memset(self.buf.?[self.len..new_end], 0);
        self.len = new_end;
        return true;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.buf == null or memory.len == 0) return;
        const buf_start = @intFromPtr(self.buf.?);
        const mem_start = @intFromPtr(memory.ptr);
        if (mem_start < buf_start or mem_start >= buf_start + self.len) return;
        const off = mem_start - buf_start;
        if (off + memory.len == self.len) {
            // free == shrink to before this allocation (bump pop)
            self.len = @intCast(off);
        }
        // otherwise bump has no individual free — no-op
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (resizeFn(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
        // fallback: alloc new, copy, free old (if old was last, free will shrink)
        const new_ptr = allocFn(ctx, new_len, alignment, ret_addr) orelse return null;
        const copy_len = @min(memory.len, new_len);
        @memcpy(new_ptr[0..copy_len], memory[0..copy_len]);
        return new_ptr;
    }

    pub fn alloc(self: *Arena, size: u32, alignment: u32) u32 {
        if (self.failed) return 0;
        const off = std.mem.alignForward(u32, self.len, alignment);
        const end: u64 = @as(u64, off) + size;
        if (end > 0xffffffff) {
            self.failed = true;
            return 0;
        }
        if (end > self.cap and !self.grow(@intCast(end))) return 0;
        const buf = self.buf.?;
        // zero padding gap + zero new region (C does memset both)
        if (self.len < off) @memset(buf[self.len..off], 0);
        @memset(buf[off .. off + size], 0);
        self.len = @intCast(end);
        return off;
    }

    pub fn string(self: *Arena, s: []const u8) !String {
        return self.append(String, s);
    }

    pub fn bytes(self: *Arena, b: []const u8) !Bytes {
        return self.append(Bytes, b);
    }

    fn append(self: *Arena, comptime Ref: type, data: []const u8) !Ref {
        if (data.len == 0) return .{};
        const off = self.alloc(@intCast(data.len), 1);
        if (self.failed) return error.OutOfMemory;
        @memcpy(self.buf.?[off .. off + data.len], data);
        return .{ .off = off, .len = @intCast(data.len) };
    }

    pub fn allocArray(self: *Arena, comptime T: type, n: usize, out: *Array(T)) u32 {
        out.off = 0;
        out.count = 0;
        if (n == 0) return 0;
        const total: u64 = @as(u64, @sizeOf(T)) * n;
        if (total > 0xffffffff) {
            self.failed = true;
            return 0;
        }
        const off = self.alloc(@intCast(total), @alignOf(T));
        if (self.failed) return 0;
        out.off = off;
        out.count = @intCast(n);
        return off;
    }

    // Blob helper — mirrors C's ag_blob
    pub fn blob(self: *Arena, data: ?*anyopaque, len: u32, mime: [*:0]const u8, owned: c_int) Blob {
        _ = self;
        if (_host) |h| if (h.publish_blob) |pb| if (data != null and len != 0) {
            const id = pb(h.ctx, data, len, mime, owned);
            return .{ .id = id };
        };
        return .{ .id = 0 };
    }
};

// `owned` values for `Arena.blob`.
pub const AG_BLOB_BORROWED: c_int = 0;
pub const AG_BLOB_OWNED: c_int = 1;

// ---------------------------------------------------------------------------
// Validation — mirrors C's ag_validate_at
// ---------------------------------------------------------------------------
fn scalarSize(t: u8) u32 {
    return switch (t) {
        AG_BOOL => 1,
        AG_I32, AG_U32, AG_F32 => 4,
        AG_I64, AG_U64, AG_F64, AG_BLOB => 8,
        AG_STR, AG_BYTES, AG_ARRAY => 8,
        else => 0,
    };
}

fn scalarAlign(t: u8) u32 {
    return switch (t) {
        AG_BOOL => 1,
        AG_I32, AG_U32, AG_F32, AG_STR, AG_BYTES, AG_ARRAY => 4,
        AG_I64, AG_U64, AG_F64, AG_BLOB => 8,
        else => 1,
    };
}

fn validateSpan(buf_len: u32, off: u32, size: u64) bool {
    if (size == 0) return true;
    if (off == 0) return false;
    return @as(u64, off) + size <= buf_len;
}

fn validateAt(msg: *const AgMsg, buf: [*]const u8, len: u32, off: u32, depth: u8) bool {
    if (depth > 16) return false;
    if (@as(u64, off) + msg.size > len) return false;
    if (off % msg.align_ != 0) return false;
    const fields = msg.fields orelse return true;
    for (0..msg.n_fields) |i| {
        const f = fields[i];
        const p = buf + off + f.offset;
        if (f.type == AG_STR or f.type == AG_BYTES) {
            const s = @as(*align(1) const String, @ptrCast(p)).*;
            if (!validateSpan(len, s.off, s.len)) return false;
        } else if (f.type == AG_MSG) {
            const sub = f.msg orelse return false;
            if (!validateAt(sub, buf, len, off + f.offset, depth + 1)) return false;
        } else if (f.type == AG_ARRAY) {
            const arr = @as(*align(1) const Array(u8), @ptrCast(p)).*;
            // use generic array layout (off,count) — same for all
            if (arr.count == 0) continue;
            var esz: u32 = 0;
            var ealign: u32 = 1;
            var sub_msg: ?*const AgMsg = null;
            if (f.elem_type == AG_MSG or (f.elem_type == 0 and f.msg != null)) {
                sub_msg = f.msg orelse return false;
                esz = sub_msg.?.size;
                ealign = sub_msg.?.align_;
            } else {
                esz = scalarSize(f.elem_type);
                ealign = scalarAlign(f.elem_type);
                if (esz == 0) return false;
            }
            if (!validateSpan(len, arr.off, @as(u64, esz) * arr.count)) return false;
            if (arr.off % ealign != 0) return false;
            if (sub_msg != null and (f.elem_type == AG_MSG or f.elem_type == 0)) {
                for (0..arr.count) |k| {
                    if (!validateAt(sub_msg.?, buf, len, arr.off + @as(u32, @intCast(k)) * esz, depth + 1)) return false;
                }
            }
        }
    }
    return true;
}

pub fn validateRoot(msg: *const AgMsg, buf: []const u8) ?*const anyopaque {
    if (buf.len < msg.size) return null;
    if (!validateAt(msg, buf.ptr, @intCast(buf.len), 0, 0)) return null;
    return @ptrCast(buf.ptr);
}

// ---------------------------------------------------------------------------
// Comptime schema reflection
// ---------------------------------------------------------------------------

/// An empty message: no input or no output.
pub const VoidMsg = extern struct {};

fn isArrayType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "_aerogel_array_elem");
}

/// Short type name for the ABI (module prefix stripped).
fn shortName(comptime T: type) [:0]const u8 {
    const full = @typeName(T);
    return if (std.mem.lastIndexOfScalar(u8, full, '.')) |idx| full[idx + 1 ..] else full;
}

/// The wire type of a field that is not a message or an array, else 0.
fn scalarType(comptime T: type) u8 {
    return switch (T) {
        bool => AG_BOOL,
        i32 => AG_I32,
        u32 => AG_U32,
        i64 => AG_I64,
        u64 => AG_U64,
        f32 => AG_F32,
        f64 => AG_F64,
        String => AG_STR,
        Bytes => AG_BYTES,
        Blob => AG_BLOB,
        else => 0,
    };
}

/// The static descriptor of the message `T` (an extern struct).
pub fn descriptor(comptime T: type) *const AgMsg {
    const Holder = struct {
        const msg: AgMsg = if (T == void or T == VoidMsg)
            .{ .name = "void", .align_ = 1 }
        else
            .{
                .name = shortName(T).ptr,
                .size = @sizeOf(T),
                .align_ = @alignOf(T),
                .n_fields = fields.len,
                .fields = if (fields.len == 0) null else &fields,
            };

        const fields = blk: {
            if (@typeInfo(T) != .@"struct") @compileError("message must be extern struct, got " ++ @typeName(T));
            const info = @typeInfo(T).@"struct";
            var out: [info.field_names.len]AgField = undefined;
            for (info.field_names, info.field_types, &out) |name, FT, *f| {
                f.* = .{ .name = name.ptr, .type = scalarType(FT), .offset = @offsetOf(T, name) };
                if (f.type != 0) continue;
                if (isArrayType(FT)) {
                    const Elem = FT._aerogel_array_elem;
                    f.type = AG_ARRAY;
                    f.elem_type = scalarType(Elem);
                    if (f.elem_type == 0) {
                        f.elem_type = AG_MSG;
                        f.msg = descriptor(Elem);
                    }
                } else {
                    f.type = AG_MSG;
                    f.msg = descriptor(FT);
                }
            }
            break :blk out;
        };
    };
    return &Holder.msg;
}

/// `seen` plus every message type reachable from `T` whose name is new.
fn messageTypes(comptime seen: []const type, comptime T: type) []const type {
    if (T == void or T == VoidMsg or scalarType(T) != 0 or @typeInfo(T) != .@"struct") return seen;
    if (isArrayType(T)) return messageTypes(seen, T._aerogel_array_elem);
    for (seen) |S| if (std.mem.eql(u8, shortName(S), shortName(T))) return seen;
    var out: []const type = seen ++ [_]type{T};
    for (@typeInfo(T).@"struct".field_types) |FT| out = messageTypes(out, FT);
    return out;
}

// ---------------------------------------------------------------------------
// Export helpers
// ---------------------------------------------------------------------------

/// Fail the build with a readable message unless `FT` is a function the glue
/// can call.
fn checkExport(comptime name: []const u8, comptime FT: type) void {
    const shapes = "; expected fn () !Out, fn (*aerogel.Arena) !Out, " ++
        "fn (*aerogel.Arena, *const In) !Out or fn (*aerogel.Arena, *const In, []const u8) !Out";
    const prefix = "exported function '" ++ name ++ "': ";
    const info = @typeInfo(FT);
    if (info != .@"fn") @compileError(prefix ++ "not a function, got " ++ @typeName(FT) ++ shapes);
    const params = info.@"fn".param_types;
    if (params.len > 3) @compileError(prefix ++ "too many parameters" ++ shapes);
    for (params) |param| {
        if (param == null) @compileError(prefix ++ "generic parameters are not supported" ++ shapes);
    }
    if (params.len >= 1 and params[0].? != *Arena)
        @compileError(prefix ++ "first parameter must be *aerogel.Arena, got " ++ @typeName(params[0].?) ++ shapes);
    if (params.len >= 2) {
        const In = @typeInfo(params[1].?);
        if (In != .pointer or !In.pointer.attrs.@"const" or @typeInfo(In.pointer.child) != .@"struct")
            @compileError(prefix ++ "input must be a *const struct, got " ++ @typeName(params[1].?) ++ shapes);
    }
    if (params.len == 3 and params[2].? != []const u8)
        @compileError(prefix ++ "third parameter must be []const u8, got " ++ @typeName(params[2].?) ++ shapes);
    const Ret = info.@"fn".return_type orelse @compileError(prefix ++ "needs a concrete return type" ++ shapes);
    if (@typeInfo(Ret) != .error_union)
        @compileError(prefix ++ "must return an error union, got " ++ @typeName(Ret) ++ shapes);
    const Out = @typeInfo(Ret).error_union.payload;
    if (Out != void and @typeInfo(Out) != .@"struct")
        @compileError(prefix ++ "output must be a struct or void, got " ++ @typeName(Out) ++ shapes);
}

/// The C ABI thunk around one exported function.
fn Glue(comptime func: anytype) type {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    const n_params = info.param_types.len;
    return struct {
        const Input = if (n_params >= 2) @typeInfo(info.param_types[1].?).pointer.child else void;
        const Output = @typeInfo(info.return_type.?).error_union.payload;

        fn typeName(comptime T: type) ?[*:0]const u8 {
            return if (T == void or T == VoidMsg) null else shortName(T).ptr;
        }

        /// Leaves `out_ptr` null on failure, which is what the host checks.
        fn call(in_ptr: [*]const u8, in_len: u32, out_ptr: *?*anyopaque, out_len: *u32) callconv(.c) void {
            out_ptr.* = null;
            out_len.* = 0;
            var arena: Arena = .{};
            if (!arena.init(256)) return;
            const has_output = Output != void and Output != VoidMsg;
            // Reserve the root struct at the start of the arena.
            if (has_output) _ = arena.alloc(@sizeOf(Output), @alignOf(Output));

            var args: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
            if (n_params >= 1) args[0] = &arena;
            if (n_params >= 2) args[1] = @ptrCast(@alignCast(in_ptr));
            if (n_params == 3) args[2] = in_ptr[0..in_len];
            const result = @call(.auto, func, args) catch return arena.deinit();

            if (has_output) {
                if (arena.buf) |buf| @memcpy(buf[0..@sizeOf(Output)], std.mem.asBytes(&result));
                out_len.* = arena.len;
            }
            // With nothing to return, success is an empty (non-null) buffer.
            out_ptr.* = arena.takeBuf().ptr;
        }
    };
}

// ---------------------------------------------------------------------------
// exportLibrary — generates all required C ABI exports for an aerogel native
// library written in pure Zig.
//
// Usage (Zig 0.17+):
//   const _aerogel_exports = aerogel.exportLibrary(.{
//       .functions = .{ .hello = hello }, // exported under the field name
//       .on_message = onMessage,
//   });
//   comptime { _ = _aerogel_exports; }
//
//   NOTE: `pub usingnamespace` was removed in Zig 0.14+. Use the comptime
//   constant reference pattern above to bring C exports into the binary.
//
// Generated C-exported symbols:
//   __aerogel_export_functions()
//   __aerogel_export_async_functions()
//   __aerogel_export_messages()
//   __aerogel_on_message(topic, data, len)
//   __aerogel_set_host(api)  ← from module-level export
//   __aerogel_free_ptr(ptr)  ← from module-level export
// ---------------------------------------------------------------------------

pub fn exportLibrary(comptime opts: anytype) type {
    const funcs_tuple = if (@hasField(@TypeOf(opts), "functions")) opts.functions else .{};
    const has_on_message = @hasField(@TypeOf(opts), "on_message");

    const FuncsInfo = @TypeOf(funcs_tuple);
    if (@typeInfo(FuncsInfo) != .@"struct" or (@typeInfo(FuncsInfo).@"struct".is_tuple and @typeInfo(FuncsInfo).@"struct".field_names.len != 0))
        @compileError("exportLibrary: .functions must be .{ .name = function, ... }, got " ++ @typeName(FuncsInfo));
    const funcs = @typeInfo(FuncsInfo).@"struct";
    const N = funcs.field_names.len;

    return struct {
        /// Null-terminated by a zeroed entry.
        const fn_defs: [N + 1]AerogelFnDef = blk: {
            var defs: [N + 1]AerogelFnDef = @splat(.{});
            for (funcs.field_names, defs[0..N]) |name, *def| {
                const func = @field(funcs_tuple, name);
                checkExport(name, @TypeOf(func));
                const G = Glue(func);
                def.* = .{
                    .funcPtr = @ptrCast(&G.call),
                    .name = name.ptr,
                    .inputType = G.typeName(G.Input),
                    .outputType = G.typeName(G.Output),
                };
            }
            break :blk defs;
        };
        const async_defs: [1]AerogelAsyncFnDef = .{.{}};
        const msg_ptrs = blk: {
            @setEvalBranchQuota(100_000);
            var types: []const type = &.{};
            for (funcs.field_names) |name| {
                const G = Glue(@field(funcs_tuple, name));
                types = messageTypes(messageTypes(types, G.Input), G.Output);
            }
            var ptrs: [types.len + 1]?*const AgMsg = @splat(null);
            for (types, ptrs[0..types.len]) |T, *ptr| ptr.* = descriptor(T);
            break :blk ptrs;
        };

        // ---------------------------------------------------------------
        // C ABI exports
        // ---------------------------------------------------------------
        pub export fn __aerogel_export_functions() callconv(.c) ?[*]const AerogelFnDef {
            return &fn_defs;
        }

        pub export fn __aerogel_export_async_functions() callconv(.c) ?[*]const AerogelAsyncFnDef {
            return &async_defs;
        }

        pub export fn __aerogel_export_messages() callconv(.c) ?[*]const ?*const AgMsg {
            return &msg_ptrs;
        }

        // Exported only with an `on_message`: without the symbol the host
        // tells pages not to send messages at all.
        comptime {
            if (has_on_message) @export(&onPageMessage, .{ .name = "__aerogel_on_message" });
        }

        fn onPageMessage(
            topic: [*:0]const u8,
            data: ?*const anyopaque,
            len: u32,
        ) callconv(.c) void {
            const topic_slice: [:0]const u8 = std.mem.span(topic);
            const data_slice: []const u8 = if (data != null and len > 0)
                @as([*]const u8, @ptrCast(data.?))[0..len]
            else
                &[_]u8{};
            opts.on_message(topic_slice, data_slice);
        }
    };
}

const TestOut = extern struct { value: i32 };

fn testAnswer(arena: *Arena) !TestOut {
    _ = arena;
    return .{ .value = 42 };
}

fn testNothing() !void {}

// One test, because a binary can only export one library.
test "exportLibrary: names from the fields, and what each kind of function returns" {
    const exports = exportLibrary(.{ .functions = .{ .answer = testAnswer, .nothing = testNothing, .fails = testFails } });
    const defs = exports.__aerogel_export_functions().?;
    try std.testing.expectEqualStrings("answer", std.mem.span(defs[0].name.?));
    try std.testing.expectEqualStrings("nothing", std.mem.span(defs[1].name.?));
    try std.testing.expect(defs[3].name == null);
    try std.testing.expectEqualStrings("TestOut", std.mem.span(defs[0].outputType.?));

    var out: ?*anyopaque = null;
    var len: u32 = 0;
    const call: *const fn ([*]const u8, u32, *?*anyopaque, *u32) callconv(.c) void = @ptrCast(@alignCast(defs[0].funcPtr.?));
    call("", 0, &out, &len);
    defer __aerogel_free_ptr(out);
    const got: *const TestOut = @ptrCast(@alignCast(out.?));
    try std.testing.expectEqual(@as(i32, 42), got.value);

    // A void function returns an empty buffer, and null only when it fails.
    for (defs[1..3], [_]bool{ true, false }) |def, succeeds| {
        var void_out: ?*anyopaque = null;
        const void_call: @TypeOf(call) = @ptrCast(@alignCast(def.funcPtr.?));
        void_call("", 0, &void_out, &len);
        defer __aerogel_free_ptr(void_out);
        try std.testing.expectEqual(succeeds, void_out != null);
        try std.testing.expectEqual(@as(u32, 0), len);
    }
}

fn testFails() !void {
    return error.Failed;
}

test "blobBuf payloads are freed by __aerogel_free_ptr" {
    const buf = blobBuf(64) orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(usize, 64), buf.len);
    @memset(buf, 7);
    __aerogel_free_ptr(buf.ptr);
}
