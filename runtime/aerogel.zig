// Aerogel pure Zig native runtime — flat-arena messages, no codegen.
// Mirrors runtime/aerogel.h layout exactly; the JS runtime (runtime/aerogel.js)
// compiles accessors from the descriptors the native library exports.
//
// Wire layout (same as C):
//   0x00  root struct, fixed size
//   tail: strings, bytes, array bodies, nested structs
//   All references are u32 offsets from buffer start; 0 == null/empty.

const std = @import("std");
const builtin = @import("builtin");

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

// Single allocator for aerogel — native lib controls both alloc and free.
// Use DebugAllocator (backed by page_allocator) for leak detection in Debug.
var _debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }){};
const _gpa_allocator = _debug_allocator.allocator();

/// Single provided allocator for aerogel — use this for all heap allocations
/// instead of `std.c.malloc`. Native lib controls both alloc and free.
///
/// Do not pass its buffers to `AG_BLOB_OWNED`: the host frees those with
/// `__aerogel_free_ptr`, which expects the length header that only `blobBuf`
/// and `Arena` write. Use `blobBuf` (or an `Arena` + `takeBuf`) for blob payloads.
pub const aerogel_allocator: std.mem.Allocator = _gpa_allocator;

/// Backwards-compat alias for single allocator.
pub fn getAllocator() std.mem.Allocator {
    return _gpa_allocator;
}

fn gpaAlloc(cap: u32) ?[*]u8 {
    const total = @as(usize, cap) + @sizeOf(usize);
    const slice = _gpa_allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(@alignOf(usize)), total) catch return null;
    @as(*usize, @ptrCast(@alignCast(slice.ptr))).* = cap;
    return @ptrCast(slice.ptr + @sizeOf(usize));
}

fn gpaFree(ptr: [*]u8) void {
    const header_ptr = ptr - @sizeOf(usize);
    const cap = @as(*usize, @ptrCast(@alignCast(header_ptr))).*;
    const total = cap + @sizeOf(usize);
    const aligned_ptr: [*]align(@alignOf(usize)) u8 = @alignCast(header_ptr);
    const slice = aligned_ptr[0..total];
    _gpa_allocator.free(slice);
}

fn gpaRealloc(old_ptr: [*]u8, new_cap: u32) ?[*]u8 {
    const header_ptr = old_ptr - @sizeOf(usize);
    const old_cap = @as(*usize, @ptrCast(@alignCast(header_ptr))).*;
    const old_total = old_cap + @sizeOf(usize);
    const aligned_ptr: [*]align(@alignOf(usize)) u8 = @alignCast(header_ptr);
    const old_slice = aligned_ptr[0..old_total];
    const new_total = @as(usize, new_cap) + @sizeOf(usize);
    const new_slice = _gpa_allocator.realloc(old_slice, new_total) catch return null;
    @as(*usize, @ptrCast(@alignCast(new_slice.ptr))).* = new_cap;
    return @ptrCast(new_slice.ptr + @sizeOf(usize));
}

/// A buffer for an `AG_BLOB_OWNED` payload. The host frees it with `__aerogel_free_ptr`
/// once served, so it must carry the header `gpaAlloc` writes. Memory from
/// `aerogel_allocator` has no such header.
pub fn blobBuf(len: u32) ?[]u8 {
    const p = gpaAlloc(len) orelse return null;
    return p[0..len];
}

pub export fn __aerogel_free_ptr(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |p| {
        gpaFree(@ptrCast(p));
    }
}

// backwards compat alias used by older host code
pub export fn __aerogel_init(api: ?*const AerogelHostApi) callconv(.c) void {
    __aerogel_set_host(api);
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

    pub fn isEmpty(self: @This()) bool {
        return self.len == 0 or self.off == 0;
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
        pub const _is_aerogel_array = true;

        pub fn slice(self: @This(), raw: []const u8) []const T {
            if (self.count == 0 or self.off == 0) return &[_]T{};
            const ptr: [*]const T = @ptrCast(@alignCast(raw.ptr + self.off));
            return ptr[0..self.count];
        }

        pub fn sliceMut(self: @This(), raw: []u8) []T {
            if (self.count == 0 or self.off == 0) return &[_]T{};
            const ptr: [*]T = @ptrCast(@alignCast(raw.ptr + self.off));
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
// Backed by GPA; also exposes a standard std.mem.Allocator interface so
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
        const ptr = gpaAlloc(cap) orelse {
            self.buf = null;
            self.cap = 0;
            self.len = 0;
            self.failed = true;
            return false;
        };
        self.buf = ptr;
        self.cap = cap;
        self.len = 0;
        self.failed = false;
        return true;
    }

    pub fn deinit(self: *Arena) void {
        if (self.buf) |p| {
            gpaFree(p);
            self.buf = null;
            self.cap = 0;
            self.len = 0;
        }
    }

    // Take ownership — caller must free via __aerogel_free_ptr (GPA).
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
        const new_ptr = gpaRealloc(self.buf.?, cap) orelse {
            self.failed = true;
            return false;
        };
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
        const off: u32 = (self.len + (alignment - 1)) & ~(alignment - 1);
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

    pub fn reserveRoot(self: *Arena, comptime T: type) u32 {
        return self.alloc(@sizeOf(T), @alignOf(T));
    }

    pub fn string(self: *Arena, s: []const u8) !String {
        if (s.len == 0) return .{};
        const off = self.alloc(@intCast(s.len), 1);
        if (self.failed) return error.OutOfMemory;
        if (off == 0 and s.len != 0 and self.failed) return error.OutOfMemory;
        @memcpy(self.buf.?[off .. off + s.len], s);
        return .{ .off = off, .len = @intCast(s.len) };
    }

    // C-string convenience
    pub fn stringZ(self: *Arena, cstr: [*:0]const u8) !String {
        return self.string(std.mem.span(cstr));
    }

    pub fn bytes(self: *Arena, b: []const u8) !Bytes {
        if (b.len == 0) return .{};
        const off = self.alloc(@intCast(b.len), 1);
        if (self.failed) return error.OutOfMemory;
        @memcpy(self.buf.?[off .. off + b.len], b);
        return .{ .off = off, .len = @intCast(b.len) };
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
        if (off == 0 and self.failed) return 0;
        out.off = off;
        out.count = @intCast(n);
        return off;
    }

    pub fn copyArray(self: *Arena, comptime T: type, items: []const T) !Array(T) {
        var out: Array(T) = .{};
        if (items.len == 0) return out;
        const off = self.allocArray(T, items.len, &out);
        if (self.failed) return error.OutOfMemory;
        const dst: [*]T = @ptrCast(@alignCast(self.buf.? + off));
        @memcpy(dst[0..items.len], items);
        return out;
    }

    // --- Regular Zig slice helpers via the arena's Allocator ---
    // These allocate inside the flat buffer and return normal slices.
    // For wire types use `string`/`bytes`/`copyArray` which return offset/len structs.
    pub fn allocSlice(self: *Arena, comptime T: type, n: usize) ![]T {
        return try self.allocator().alloc(T, n);
    }

    pub fn dupeSlice(self: *Arena, comptime T: type, items: []const T) ![]T {
        return try self.allocator().dupe(T, items);
    }

    pub fn dupeStringSlice(self: *Arena, s: []const u8) ![]u8 {
        return try self.allocator().dupe(u8, s);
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

// Standalone helpers matching C's ag_blob / ag_send (optional)
pub fn ag_blob(data: ?*anyopaque, len: u32, mime: [*:0]const u8, owned: c_int) Blob {
    if (_host) |h| if (h.publish_blob) |pb| if (data != null and len != 0) {
        return .{ .id = pb(h.ctx, data, len, mime, owned) };
    };
    return .{ .id = 0 };
}

pub fn ag_send(topic: [*:0]const u8, data: ?*const anyopaque, len: u32) void {
    if (_host) |h| if (h.send_message) |sm| sm(h.ctx, topic, data, len);
}

// explicit host-owned blob flags
pub const AG_BLOB_BORROWED: c_int = 0;
pub const AG_BLOB_OWNED: c_int = 1;

// File capability flags and helpers (`/_aerogel/file/<token>`).
pub const AG_FILE_READ: c_int = 1;
pub const AG_FILE_WRITE: c_int = 2;
pub const AG_FILE_TOKEN_LEN: usize = 32;

pub fn ag_file_grant(path: [*:0]const u8, flags: c_int, out_token: *[AG_FILE_TOKEN_LEN]u8) bool {
    const h = _host orelse return false;
    const gf = h.grant_file orelse return false;
    return gf(h.ctx, path, flags, out_token, AG_FILE_TOKEN_LEN) == 0;
}

pub fn ag_file_revoke(token: [*:0]const u8) bool {
    const h = _host orelse return false;
    const rf = h.revoke_file orelse return false;
    return rf(h.ctx, token) == 0;
}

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

pub fn validate(msg: *const AgMsg, buf: []const u8) bool {
    return validateRoot(msg, buf) != null;
}

// ---------------------------------------------------------------------------
// Comptime schema reflection
// ---------------------------------------------------------------------------

// type -> AG_* mapping
fn agTypeOf(comptime T: type) u8 {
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
        else => blk: {
            if (isArrayType(T)) break :blk AG_ARRAY;
            // any other extern struct => AG_MSG
            const ti = @typeInfo(T);
            if (ti == .@"struct") break :blk AG_MSG;
            @compileError("unsupported aerogel field type: " ++ @typeName(T));
        },
    };
}

// Detect Array(T) via decl tag
fn isArrayType(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .@"struct") return false;
    if (!@hasDecl(T, "_is_aerogel_array")) return false;
    return T._is_aerogel_array;
}

fn arrayElemType(comptime T: type) type {
    if (!isArrayType(T)) return void;
    return T._aerogel_array_elem;
}

// Short type name for ABI (strip module prefix)
fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    if (std.mem.lastIndexOfScalar(u8, full, '.')) |idx| {
        return full[idx + 1 ..];
    }
    return full;
}

// For void (no input/output) we treat as empty message
pub const VoidMsg = extern struct {};

// Compatibility shim: a simple pair of (name, type) for struct fields
// because Zig 0.17 changed Type.Struct.fields to field_names/field_types.
pub const FieldInfo = struct {
    name: [:0]const u8,
    type: type,
};

// Returns a comptime slice of FieldInfo for an extern struct T.
// Compatible with Zig 0.17's field_names/field_types layout.
fn fieldsOf(comptime T: type) []const FieldInfo {
    if (T == void or T == VoidMsg) return &[_]FieldInfo{};
    const ti = @typeInfo(T);
    if (ti != .@"struct") @compileError("message must be extern struct, got " ++ @typeName(T));
    const s = ti.@"struct";
    const Holder = struct {
        const storage: [s.field_names.len]FieldInfo = blk: {
            var arr: [s.field_names.len]FieldInfo = undefined;
            for (0..s.field_names.len) |i| {
                arr[i] = .{ .name = s.field_names[i], .type = s.field_types[i] };
            }
            break :blk arr;
        };
    };
    return &Holder.storage;
}



// Generate a single AgField at comptime — msg pointer resolved later via descriptorFor
// We can't resolve msg pointers before all descriptors exist, so we generate placeholders
// and patch at runtime init. Simpler: generate full descriptor tree at comptime where
// msg pointers are comptime-known addresses of other descs (since we use &Holder.msg).

// But we can also generate everything comptime if we make descriptorFor recursive and
// have it return a comptime-known *const AgMsg whose address is stable.
// That works if we define Holder as a struct with const msg inside.

pub fn descriptor(comptime T: type) *const AgMsg {
    if (T == void or T == VoidMsg) {
        const S = struct {
            const empty_fields: [0]AgField = .{};
            const msg = AgMsg{
                .name = "void",
                .size = 0,
                .align_ = 1,
                .n_fields = 0,
                .fields = null,
            };
        };
        return &S.msg;
    }
    const Holder = struct {
        // comptime compute short name sentinel — use global string literal pool
        // We create a sentinel string by creating a const array with 0 terminator.
        // Since shortName() length is comptime-known, we can create a global via
        // comptime block that returns a [*:0]const u8 pointing into that array storage.
        const sn = shortName(T);
        // Create a null-terminated copy at comptime as a global.
        // Trick: define a const array with extra 0, then take its ptr.
        const name_storage: [sn.len:0]u8 = blk: {
            var arr: [sn.len:0]u8 = undefined;
            @memcpy(arr[0..sn.len], sn);
            arr[sn.len] = 0;
            break :blk arr;
        };
        const name_ptr: [*:0]const u8 = @ptrCast(&name_storage);

        const n_fields: usize = fieldsOf(T).len;

        // We need to generate fields array comptime. This requires for each field
        // to compute offset, type, elem_type, and msg pointer (if nested).
        // msg pointer recursion: descriptor(Elem) for inline msgs or array elem msgs.
        const fields: [n_fields]AgField = blk: {
            var out: [n_fields]AgField = undefined;
            const struct_fields = fieldsOf(T);
            for (struct_fields, 0..) |sf, idx| {
                const FT = sf.type;
                const off: u32 = @intCast(@offsetOf(T, sf.name));
                // field name sentinel
                const fname = sf.name;
                const fname_storage: [fname.len:0]u8 = blk2: {
                    var a: [fname.len:0]u8 = undefined;
                    @memcpy(a[0..fname.len], fname);
                    a[fname.len] = 0;
                    break :blk2 a;
                };
                // Need to store fname_storage globally too — but inside this block
                // fname_storage would be a temporary var per iteration.
                // To get stable pointers we instead create a separate Holder per field?
                // Simpler: we generate name pointers via a global interning table at runtime,
                // not comptime. For comptime we can store pointers to comptime-known
                // literals that live as part of Holder's consts.
                // However loop-local var's address is not stable.
                // So we generate per-field Holder structs externally.
                // Instead of trying to generate sentinel strings inside loop,
                // we use a runtime interning approach: store field names as comptime
                // strings that are already global literals? But sf.name is a comptime
                // string slice pointing into type info's data, which is itself a global?
                // For field names, @typeInfo fields' name slices are slices into the
                // binary's type name table and they are not null-terminated.
                // So we must generate our own sentinel copy.
                // The above per-iteration fname_storage trick won't give stable pointer
                // because it's inside block var, but we can make it a const inside a
                // struct decl per field? That's too complex.
                // Alternative approach: keep field names as runtime-allocated C strings
                // initialized lazily on first __aerogel_export_messages call, instead
                // of comptime sentinel. That avoids needing comptime sentinel generation.
                // For now we generate placeholder with null name and patch at runtime.
                // We'll set name = null here and let init fill it.
                _ = fname_storage;
                var f: AgField = .{
                    .name = null,
                    .type = 0,
                    .elem_type = 0,
                    .offset = off,
                    .msg = null,
                };
                if (FT == String) {
                    f.type = AG_STR;
                } else if (FT == Bytes) {
                    f.type = AG_BYTES;
                } else if (FT == Blob) {
                    f.type = AG_BLOB;
                } else if (FT == bool) {
                    f.type = AG_BOOL;
                } else if (FT == i32) {
                    f.type = AG_I32;
                } else if (FT == u32) {
                    f.type = AG_U32;
                } else if (FT == i64) {
                    f.type = AG_I64;
                } else if (FT == u64) {
                    f.type = AG_U64;
                } else if (FT == f32) {
                    f.type = AG_F32;
                } else if (FT == f64) {
                    f.type = AG_F64;
                } else if (isArrayType(FT)) {
                    f.type = AG_ARRAY;
                    const Elem = arrayElemType(FT);
                    if (Elem == String) {
                        f.elem_type = AG_STR;
                    } else if (Elem == Bytes) {
                        f.elem_type = AG_BYTES;
                    } else if (Elem == Blob) {
                        f.elem_type = AG_BLOB;
                    } else if (Elem == bool) {
                        f.elem_type = AG_BOOL;
                    } else if (Elem == i32) {
                        f.elem_type = AG_I32;
                    } else if (Elem == u32) {
                        f.elem_type = AG_U32;
                    } else if (Elem == i64) {
                        f.elem_type = AG_I64;
                    } else if (Elem == u64) {
                        f.elem_type = AG_U64;
                    } else if (Elem == f32) {
                        f.elem_type = AG_F32;
                    } else if (Elem == f64) {
                        f.elem_type = AG_F64;
                    } else {
                        // array of messages
                        f.elem_type = AG_MSG;
                        f.msg = descriptor(Elem);
                    }
                } else {
                    // nested message inline
                    f.type = AG_MSG;
                    f.msg = descriptor(FT);
                }
                out[idx] = f;
            }
            break :blk out;
        };

        const msg = AgMsg{
            .name = @ptrCast(name_ptr),
            .size = @sizeOf(T),
            .align_ = @alignOf(T),
            .n_fields = @intCast(n_fields),
            .fields = if (n_fields == 0) null else @ptrCast(&fields),
        };
    };
    return &Holder.msg;
}

// But the above still has placeholder null names for fields because we bypassed.
// To fix field names we need a second pass that actually stores sentinel strings
// globally. Instead of comptime sentinel inside fields array, we can patch field names
// at runtime via a separate init that allocates C strings.
// So we keep Holder.fields with .name = null and at first export call we fill names.
// However the descriptor() currently returns a pointer to Holder.msg whose fields have null names.
// The tool reading the library after dlopen will see null names if we don't patch.
// So we need a runtime patch step that fills names before returning descriptors.
// We can store a separate table of field names that we allocate at init.

// Instead of complicating comptime, we change approach: descriptors are built
// lazily at runtime via an init function that allocates AgMsg/AgField structures
// using C allocator and fills all. The comptime descriptor() is not used directly
// for export; we use a comptime list of types to know what to build.

// We keep the above descriptor() for validation use inside glue? But for export
// we will build a separate list via comptime collection.

// Simplify: Keep descriptor() as is but we will add a comptime helper to get
// message list via collection, and implement __aerogel_export_messages via a
// generated init that allocates heap structs and fills names correctly.

// To make host/tool reading work, we need heap-allocated descs with correct name strings.
// So we implement a generic initDescriptors that at first call walks the type list
// and builds heap descs.

// Implementation approach: exportLibrary will generate at comptime the list of all
// message types (deduped) by traversing function input/output types.
// Then at runtime, on first call to __aerogel_export_messages, it builds AgMsg
// objects on heap with C strings for names/field names, and stores in a global.

pub fn messageDescriptor(comptime T: type) *const AgMsg {
    return descriptor(T);
}

// ---------------------------------------------------------------------------
// Export helpers — fnDef and exportLibrary
// ---------------------------------------------------------------------------

pub const FnDef = struct {
    name: []const u8,
    inputType: type,
    outputType: type,
    func: *const anyopaque,
    // signature tag for glue generation — we store a function pointer to a
    // thunk that knows the exact types; but we need to capture typed func.
    // Instead we store a comptime-known wrapper generator.
};

// An explicit name for a function, for `exportLibrary`'s tuple form. The named
// form (`.functions = .{ .hello = hello }`) needs no such helper.
pub fn fnDef(comptime name: []const u8, comptime func: anytype) FnDefSpec(name, func) {
    return .{};
}

fn FnDefSpec(comptime name: []const u8, comptime func: anytype) type {
    const FT = @TypeOf(func);
    checkExport(name, FT);
    const fn_info = @typeInfo(FT).@"fn";
    // Zig 0.17: Type.Fn uses param_types ([]const ?type) instead of params.
    // Expected signatures:
    // fn(arena: *Arena, input: *const In, raw: []const u8) !Out
    // fn(arena: *Arena, input: *const In) !Out  (raw optional)
    // fn(arena: *Arena) !Out  (void input)
    // Out may be void.
    const param_types = fn_info.param_types;
    const n_params = param_types.len;
    return struct {
        pub const name_str = name;
        pub const func_ptr = func;
        pub const Input = if (n_params >= 2) (param_types[1] orelse void) else void;
        pub const InputDeref = if (Input == void) void else if (@typeInfo(Input) == .pointer) @typeInfo(Input).pointer.child else Input;
        pub const Output = blk: {
            const ret = fn_info.return_type orelse void;
            if (@typeInfo(ret) == .error_union) break :blk @typeInfo(ret).error_union.payload;
            break :blk ret;
        };
        pub const has_arena = n_params >= 1 and param_types[0] != null and param_types[0].? == *Arena;
        pub const has_raw = n_params >= 3;
    };
}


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

// For onMessage
pub const OnMessageFn = *const fn (topic: [:0]const u8, data: []const u8) void;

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
//   __aerogel_init(api)      ← backward compat alias
// ---------------------------------------------------------------------------

// Helper: strdup via GPA (result lives for library lifetime)
fn mallocDupeZ(s: []const u8) [*:0]const u8 {
    const buf = _gpa_allocator.alloc(u8, s.len + 1) catch @panic("OOM in mallocDupeZ");
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

// Build a heap AgMsg for type T, filling all field names.
// Uses malloc so memory lives for the library lifetime.
// built_map prevents duplicate allocations for shared nested types.
fn buildHeapMsg(comptime T: type, built_map: *std.StringHashMap(*AgMsg)) *AgMsg {
    const sn = shortName(T);
    if (built_map.get(sn)) |existing| return existing;

    // Guard against non-message types being requested
    if (T == void or T == VoidMsg or T == String or T == Bytes or T == Blob) {
        const dummy = _gpa_allocator.create(AgMsg) catch @panic("OOM");
        dummy.* = .{ .name = mallocDupeZ(sn), .size = 0, .align_ = 1, .n_fields = 0, .fields = null };
        return dummy;
    }
    const ti = @typeInfo(T);
    if (ti != .@"struct" or isArrayType(T)) {
        const dummy = _gpa_allocator.create(AgMsg) catch @panic("OOM");
        dummy.* = .{ .name = mallocDupeZ(sn), .size = 0, .align_ = 1, .n_fields = 0, .fields = null };
        return dummy;
    }

    const heap_msg = _gpa_allocator.create(AgMsg) catch @panic("OOM");
    built_map.put(sn, heap_msg) catch @panic("OOM"); // insert early to break cycles

    const source = descriptor(T);
    heap_msg.name = mallocDupeZ(sn);
    heap_msg.size = source.size;
    heap_msg.align_ = source.align_;
    heap_msg.n_fields = source.n_fields;

    if (source.n_fields == 0) {
        heap_msg.fields = null;
        return heap_msg;
    }

    const fields_slice = _gpa_allocator.alloc(AgField, source.n_fields) catch @panic("OOM");
    const fields_ptr: [*]AgField = fields_slice.ptr;
    const source_fields = source.fields.?;
    const s = ti.@"struct";
    inline for (s.field_names, s.field_types, 0..) |fname, FT, i| {
        fields_ptr[i].type = source_fields[i].type;
        fields_ptr[i].elem_type = source_fields[i].elem_type;
        fields_ptr[i].offset = source_fields[i].offset;
        fields_ptr[i].name = mallocDupeZ(fname);
        // Recursively build nested message descriptors — comptime-guarded
        // to avoid instantiating buildHeapMsg for primitive/array-primitive types.
        if (comptime isArrayType(FT)) {
            const ElemT = arrayElemType(FT);
            const eti = @typeInfo(ElemT);
            if (eti == .@"struct" and ElemT != String and ElemT != Bytes and ElemT != Blob) {
                fields_ptr[i].msg = buildHeapMsg(ElemT, built_map);
            } else {
                fields_ptr[i].msg = null;
            }
        } else if (comptime (@typeInfo(FT) == .@"struct") and FT != String and FT != Bytes and FT != Blob) {
            fields_ptr[i].msg = buildHeapMsg(FT, built_map);
        } else {
            fields_ptr[i].msg = null;
        }
    }
    heap_msg.fields = fields_ptr;
    return heap_msg;
}

// Traverse a type and recursively add all message types to the export list
fn collectMsgTypes(
    comptime T: type,
    built_map: *std.StringHashMap(*AgMsg),
    list: []?*const AgMsg,
    count: *usize,
) void {
    if (T == void or T == VoidMsg or T == String or T == Bytes or T == Blob) return;
    const ti = @typeInfo(T);
    if (ti != .@"struct") return;
    if (isArrayType(T)) {
        collectMsgTypes(arrayElemType(T), built_map, list, count);
        return;
    }
    const sn = shortName(T);
    // Already in list?
    for (0..count.*) |k| {
        if (list[k]) |m| {
            if (m.name) |mn| {
                if (std.mem.eql(u8, std.mem.span(mn), sn)) return;
            }
        }
    }
    // Build and add
    const heap = buildHeapMsg(T, built_map);
    if (count.* < list.len - 1) {
        list[count.*] = heap;
        count.* += 1;
    }
    // Recurse into fields
    const s = @typeInfo(T).@"struct";
    inline for (s.field_types) |FT| {
        if (FT != String and FT != Bytes and FT != Blob) {
            if (!isArrayType(FT)) {
                const fti = @typeInfo(FT);
                if (fti == .@"struct") {
                    collectMsgTypes(FT, built_map, list, count);
                }
            } else {
                const Elem = arrayElemType(FT);
                const eti = @typeInfo(Elem);
                if (eti == .@"struct" and Elem != String and Elem != Bytes and Elem != Blob) {
                    collectMsgTypes(Elem, built_map, list, count);
                }
            }
        }
    }
}

pub fn exportLibrary(comptime opts: anytype) type {
    const funcs_tuple = if (@hasField(@TypeOf(opts), "functions")) opts.functions else .{};
    const has_on_message = @hasField(@TypeOf(opts), "on_message");

    const FuncsInfo = @TypeOf(funcs_tuple);
    if (@typeInfo(FuncsInfo) != .@"struct")
        @compileError("exportLibrary: .functions must be .{ .name = function, ... }, got " ++ @typeName(FuncsInfo));
    const funcs = @typeInfo(FuncsInfo).@"struct";
    const N = funcs.field_names.len;

    return struct {
        /// The spec of the function at `idx`, from either form of `.functions`.
        fn Spec(comptime idx: usize) type {
            const field = funcs.field_names[idx];
            const value = @field(funcs_tuple, field);
            if (!funcs.is_tuple) return FnDefSpec(field, value);
            const Def = @TypeOf(value);
            if (@typeInfo(Def) != .@"struct" or !@hasDecl(Def, "func_ptr"))
                @compileError("exportLibrary: functions need a name: write .functions = .{ .name = function }");
            return Def;
        }

        // ---------------------------------------------------------------
        // Lazily initialized export tables (global to this generated type)
        // ---------------------------------------------------------------
        var fn_defs_inited: bool = false;
        var fn_defs: [N + 1]AerogelFnDef = undefined;
        var async_defs: [1]AerogelAsyncFnDef = .{.{ .funcPtr = null, .name = null, .inputType = null, .outputType = null }};
        var msgs_inited: bool = false;
        var msg_ptrs: [65]?*const AgMsg = undefined;

        // ---------------------------------------------------------------
        // Init fn_defs on first call
        // ---------------------------------------------------------------
        fn ensureFnDefs() void {
            if (fn_defs_inited) return;
            fn_defs_inited = true;
            inline for (0..N) |idx| {
                const F = Spec(idx);
                fn_defs[idx] = .{
                    .funcPtr = @ptrCast(&makeGlue(idx).call),
                    .name = mallocDupeZ(F.name_str),
                    .inputType = if (F.InputDeref == void or F.InputDeref == VoidMsg) null else mallocDupeZ(shortName(F.InputDeref)),
                    .outputType = if (F.Output == void or F.Output == VoidMsg) null else mallocDupeZ(shortName(F.Output)),
                };
            }
            fn_defs[N] = .{ .funcPtr = null, .name = null, .inputType = null, .outputType = null };
        }

        // ---------------------------------------------------------------
        // Per-function glue thunk: comptime idx -> runtime C thunk
        // ---------------------------------------------------------------
        fn makeGlue(comptime idx: usize) type {
            const F = Spec(idx);
            const f: F = .{};
            return struct {
                pub fn call(
                    in_ptr: [*]const u8,
                    in_len: u32,
                    out_ptr: *?*anyopaque,
                    out_len: *u32,
                ) callconv(.c) void {
                    const raw_in: []const u8 = in_ptr[0..in_len];
                    var arena: Arena = .{};
                    if (!arena.init(256)) {
                        out_ptr.* = null;
                        out_len.* = 0;
                        return;
                    }
                    const has_output = F.Output != void and F.Output != VoidMsg;
                    if (has_output) {
                        // Reserve root struct at start of arena
                        _ = arena.reserveRoot(F.Output);
                        const result: F.Output = callFunc(f, &arena, raw_in) orelse {
                            arena.deinit();
                            out_ptr.* = null;
                            out_len.* = 0;
                            return;
                        };
                        // Write result into arena root slot
                        if (arena.buf) |buf| {
                            @memcpy(buf[0..@sizeOf(F.Output)], std.mem.asBytes(&result));
                        }
                        const taken = arena.takeBuf();
                        out_ptr.* = taken.ptr;
                        out_len.* = taken.len;
                    } else {
                        // Null means failure to the host, so success with nothing to
                        // return is an empty buffer.
                        const ok = callFuncVoid(f, &arena, raw_in);
                        if (!ok) arena.deinit();
                        out_ptr.* = arena.takeBuf().ptr;
                        out_len.* = 0;
                    }
                }

                fn callFunc(comptime spec: anytype, arena: *Arena, raw_in: []const u8) ?@TypeOf(spec).Output {
                    const S = @TypeOf(spec);
                    if (S.InputDeref == void or S.InputDeref == VoidMsg) {
                        if (S.has_arena) {
                            return S.func_ptr(arena) catch null;
                        } else {
                            return S.func_ptr() catch null;
                        }
                    } else {
                        const in_struct: *const S.InputDeref = @ptrCast(@alignCast(raw_in.ptr));
                        if (S.has_raw) {
                            return S.func_ptr(arena, in_struct, raw_in) catch null;
                        } else {
                            return S.func_ptr(arena, in_struct) catch null;
                        }
                    }
                }

                fn callFuncVoid(comptime spec: anytype, arena: *Arena, raw_in: []const u8) bool {
                    const S = @TypeOf(spec);
                    if (S.InputDeref == void or S.InputDeref == VoidMsg) {
                        if (S.has_arena) {
                            S.func_ptr(arena) catch return false;
                        } else {
                            S.func_ptr() catch return false;
                        }
                    } else {
                        const in_struct: *const S.InputDeref = @ptrCast(@alignCast(raw_in.ptr));
                        if (S.has_raw) {
                            S.func_ptr(arena, in_struct, raw_in) catch return false;
                        } else {
                            S.func_ptr(arena, in_struct) catch return false;
                        }
                    }
                    return true;
                }
            };
        }

        // ---------------------------------------------------------------
        // Init message descriptors on first call
        // ---------------------------------------------------------------
        fn ensureMessages() void {
            if (msgs_inited) return;
            msgs_inited = true;
            var built_map = std.StringHashMap(*AgMsg).init(std.heap.c_allocator);
            // Intentionally not deinitialized — memory lives for library lifetime
            var count: usize = 0;
            inline for (0..N) |idx| {
                const F = Spec(idx);
                if (F.InputDeref != void and F.InputDeref != VoidMsg) {
                    collectMsgTypes(F.InputDeref, &built_map, &msg_ptrs, &count);
                }
                if (F.Output != void and F.Output != VoidMsg) {
                    collectMsgTypes(F.Output, &built_map, &msg_ptrs, &count);
                }
            }
            msg_ptrs[count] = null;
        }

        // ---------------------------------------------------------------
        // C ABI exports
        // ---------------------------------------------------------------
        pub export fn __aerogel_export_functions() callconv(.c) ?[*]const AerogelFnDef {
            ensureFnDefs();
            return &fn_defs;
        }

        pub export fn __aerogel_export_async_functions() callconv(.c) ?[*]const AerogelAsyncFnDef {
            return &async_defs;
        }

        pub export fn __aerogel_export_messages() callconv(.c) ?[*]const ?*const AgMsg {
            ensureMessages();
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
