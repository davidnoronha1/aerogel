//! Wayland wire-format parser and encoder (pure, no I/O).
//!
//! Opcodes, argument orders, and enum values verified against upstream XML:
//!   - wayland.xml                     (wayland 1.26.0)
//!   - linux-dmabuf-v1.xml             (wayland-protocols 1.49, v6)
//!   - viewporter.xml                  (wayland-protocols 1.49, v1)
//!   - xdg-shell.xml                   (wayland-protocols 1.49, v7)
//!   - xdg-decoration-unstable-v1.xml  (wayland-protocols 1.49, v2)
//!   - cursor-shape-v1.xml             (wayland-protocols 1.49, v2)
//!   - wlr-layer-shell-unstable-v1.xml (wlroots/wlr-protocols master, v5)

const std = @import("std");

pub const Error = error{
    MalformedMessage,
};

pub const Header = struct {
    object_id: u32,
    opcode: u16,
    size: u16,
};

pub const max_message_size: usize = 0xFFFC; // largest multiple of 4 in u16
pub const header_size: usize = 8;

/// Parse an 8-byte Wayland message header. Assumes `bytes.len >= 8`.
pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len < header_size) return error.MalformedMessage;
    const obj = std.mem.readInt(u32, bytes[0..4], .little);
    const word = std.mem.readInt(u32, bytes[4..8], .little);
    const size: u16 = @intCast(word >> 16);
    const op: u16 = @intCast(word & 0xFFFF);
    if (size < header_size or (size & 3) != 0) return error.MalformedMessage;
    return .{
        .object_id = obj,
        .opcode = op,
        .size = size,
    };
}

pub const Message = struct { header: Header, bytes: []const u8 };

/// The whole messages at the start of `buf`. After the last one, `pos` is where a partial one starts.
pub const Messages = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn next(self: *Messages) Error!?Message {
        const rest = self.buf[self.pos..];
        if (rest.len < header_size) return null;
        const header = try parseHeader(rest);
        if (rest.len < header.size) return null;
        self.pos += header.size;
        return .{ .header = header, .bytes = rest[0..header.size] };
    }
};

/// Safe reader over a single message's payload (bytes after the 8-byte header).
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(msg: []const u8) Error!Reader {
        if (msg.len < header_size or (msg.len & 3) != 0) return error.MalformedMessage;
        return .{ .buf = msg[header_size..] };
    }

    pub fn readU32(self: *Reader) Error!u32 {
        if (self.buf.len - self.pos < 4) return error.MalformedMessage;
        const v = std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn readI32(self: *Reader) Error!i32 {
        return @bitCast(try self.readU32());
    }

    /// A signed number in 256ths.
    pub fn readFixed(self: *Reader) Error!f32 {
        return @as(f32, @floatFromInt(try self.readI32())) / 256;
    }

    /// Reads a Wayland string (excluding the trailing NUL).
    /// A wire length of 0 represents a null string.
    pub fn readString(self: *Reader) Error!?[]const u8 {
        const raw = try self.readArray();
        if (raw.len == 0) return null;
        if (raw[raw.len - 1] != 0) return error.MalformedMessage;
        return raw[0 .. raw.len - 1];
    }

    pub fn readArray(self: *Reader) Error![]const u8 {
        const len: usize = try self.readU32();
        const rem = self.buf.len - self.pos;
        if (len > rem) return error.MalformedMessage;
        const padded = std.mem.alignForward(usize, len, 4);
        if (padded > rem) return error.MalformedMessage;
        const raw = self.buf[self.pos .. self.pos + len];
        self.pos += padded;
        return raw;
    }
};

// Message encoding helpers.

/// A whole message whose arguments are all 32-bit words (signed ones bit-cast).
pub fn writeMessage(out: *std.ArrayList(u8), alloc: std.mem.Allocator, object_id: u32, opcode: u16, args: []const u32) !void {
    const start = try beginMessage(out, alloc, object_id, opcode);
    for (args) |a| try writeU32(out, alloc, a);
    endMessage(out, start);
}

pub fn beginMessage(out: *std.ArrayList(u8), alloc: std.mem.Allocator, object_id: u32, opcode: u16) !usize {
    const start = out.items.len;
    try out.resize(alloc, start + header_size);
    std.mem.writeInt(u32, out.items[start..][0..4], object_id, .little);
    std.mem.writeInt(u32, out.items[start + 4 ..][0..4], opcode, .little);
    return start;
}

pub fn endMessage(out: *std.ArrayList(u8), start: usize) void {
    const len = out.items.len - start;
    std.debug.assert(len >= header_size and len <= max_message_size and (len & 3) == 0);
    const op = std.mem.readInt(u32, out.items[start + 4 ..][0..4], .little) & 0xFFFF;
    const word: u32 = (@as(u32, @intCast(len)) << 16) | op;
    std.mem.writeInt(u32, out.items[start + 4 ..][0..4], word, .little);
}

pub fn writeU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
    const start = out.items.len;
    try out.resize(alloc, start + 4);
    std.mem.writeInt(u32, out.items[start..][0..4], v, .little);
}

pub fn writeString(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    const len_with_nul: usize = s.len + 1;
    const padded = std.mem.alignForward(usize, len_with_nul, 4);
    try writeU32(out, alloc, @intCast(len_with_nul));
    const start = out.items.len;
    try out.resize(alloc, start + padded);
    @memcpy(out.items[start .. start + s.len], s);
    @memset(out.items[start + s.len .. start + padded], 0);
}

pub fn writeArrayU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, vals: []const u32) !void {
    try writeU32(out, alloc, @intCast(vals.len * 4));
    for (vals) |v| {
        try writeU32(out, alloc, v);
    }
}

// ---------------------------------------------------------------------------
// Verified protocol constants
// ---------------------------------------------------------------------------

/// wayland.xml (wayland 1.26.0)
pub const wl_display_id: u32 = 1;

pub const wl_display = struct {
    // requests
    pub const req_sync: u16 = 0; // (callback: new_id<wl_callback>)
    pub const req_get_registry: u16 = 1; // (registry: new_id<wl_registry>)
    // events
    pub const ev_error: u16 = 0; // (object_id: object, code: uint, message: string)
    pub const ev_delete_id: u16 = 1; // (id: uint)
};

pub const wl_registry = struct {
    // requests
    pub const req_bind: u16 = 0; // (name: uint, interface: string, version: uint, id: new_id)
    // events
    pub const ev_global: u16 = 0; // (name: uint, interface: string, version: uint)
    pub const ev_global_remove: u16 = 1; // (name: uint)
};

pub const wl_compositor = struct {
    // requests
    pub const req_create_surface: u16 = 0; // (id: new_id<wl_surface>)
    pub const req_create_region: u16 = 1; // (id: new_id<wl_region>)
};

pub const wl_surface = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_attach: u16 = 1; // (buffer: object<wl_buffer>?, x: int, y: int)
    pub const req_frame: u16 = 3; // (callback: new_id<wl_callback>)
    pub const req_set_opaque_region: u16 = 4; // (region: object<wl_region>?)
    pub const req_set_input_region: u16 = 5; // (region: object<wl_region>?)
    pub const req_commit: u16 = 6;
    pub const req_set_buffer_transform: u16 = 7; // (since v2) (transform: int, of enum wl_output.transform)
    pub const req_damage_buffer: u16 = 9; // (since v4) (x: int, y: int, width: int, height: int)
};

pub const wl_region = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_add: u16 = 1; // (x: int, y: int, width: int, height: int)
    pub const req_subtract: u16 = 2; // (x: int, y: int, width: int, height: int)
};

pub const wl_shm = struct {
    // requests
    pub const req_create_pool: u16 = 0; // (id: new_id<wl_shm_pool>, fd, size: int)
    // enum format
    pub const format_xrgb8888: u32 = 1;
};

pub const wl_shm_pool = struct {
    // requests
    pub const req_create_buffer: u16 = 0; // (id: new_id<wl_buffer>, offset, width, height, stride: int, format: uint)
    pub const req_destroy: u16 = 1;
    pub const req_resize: u16 = 2; // (size: int)
};

pub const wl_buffer = struct {
    // requests
    pub const req_destroy: u16 = 0;
};

pub const wl_output = struct {
    // requests
    pub const req_release: u16 = 0; // (since v3)
    // events
    pub const ev_geometry: u16 = 0; // (x, y, physical_width, physical_height, subpixel: int, make, model: string, transform: int)
    pub const ev_mode: u16 = 1; // (flags: uint, width: int, height: int, refresh: int)
    pub const ev_done: u16 = 2; // (since v2)
    pub const ev_name: u16 = 4; // (since v4) (name: string)
    // enum mode (bitfield)
    pub const mode_current: u32 = 1;
    // enum transform
    pub const transform_flipped_180: u32 = 6;
};

pub const wl_seat = struct {
    // requests
    pub const req_get_pointer: u16 = 0; // (id: new_id<wl_pointer>)
    pub const req_get_keyboard: u16 = 1; // (id: new_id<wl_keyboard>)
    // events
    pub const ev_capabilities: u16 = 0; // (capabilities: uint)
    // enum capability (bitfield)
    pub const capability_pointer: u32 = 1;
};

pub const wl_pointer = struct {
    // events
    pub const ev_enter: u16 = 0; // (serial: uint, surface: object, surface_x: fixed, surface_y: fixed)
    pub const ev_leave: u16 = 1; // (serial: uint, surface: object)
    pub const ev_motion: u16 = 2; // (time: uint, surface_x: fixed, surface_y: fixed)
    pub const ev_button: u16 = 3; // (serial: uint, time: uint, button: uint, state: uint)
};

pub const wl_keyboard = struct {
    // events
    pub const ev_enter: u16 = 1; // (serial: uint, surface: object, keys: array)
    pub const ev_leave: u16 = 2; // (serial: uint, surface: object)
};

/// linux-dmabuf-v1.xml (wayland-protocols 1.49, v6)
pub const zwp_linux_dmabuf_v1 = struct {
    // requests
    pub const req_create_params: u16 = 1; // (params_id: new_id<zwp_linux_buffer_params_v1>)
    pub const req_get_default_feedback: u16 = 2; // (since v4) (id: new_id<zwp_linux_dmabuf_feedback_v1>)
};

pub const zwp_linux_dmabuf_feedback_v1 = struct {
    // events
    pub const ev_done: u16 = 0;
    pub const ev_format_table: u16 = 1; // (fd, size: uint)
    pub const ev_main_device: u16 = 2; // (device: array)
};

pub const zwp_linux_buffer_params_v1 = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_add: u16 = 1; // (fd, plane_idx, offset, stride, modifier_hi, modifier_lo: uint)
    pub const req_create: u16 = 2; // (width: int, height: int, format: uint, flags: uint)
    // events
    pub const ev_created: u16 = 0; // (buffer: new_id<wl_buffer>)
};

/// cursor-shape-v1.xml (wayland-protocols 1.49, v2)
pub const wp_cursor_shape_manager_v1 = struct {
    // requests
    pub const req_get_pointer: u16 = 1; // (cursor_shape_device: new_id<wp_cursor_shape_device_v1>, pointer: object<wl_pointer>)
};

pub const wp_cursor_shape_device_v1 = struct {
    // requests
    pub const req_set_shape: u16 = 1; // (serial: uint, shape: uint)
    // enum shape
    pub const shape_default: u32 = 1;
};

/// viewporter.xml (wayland-protocols 1.49, v1)
pub const wp_viewporter = struct {
    // requests
    pub const req_get_viewport: u16 = 1; // (id: new_id<wp_viewport>, surface: object<wl_surface>)
};

pub const wp_viewport = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_set_destination: u16 = 2; // (width: int, height: int)
};

/// xdg-shell.xml (wayland-protocols 1.49, v7)
pub const xdg_wm_base = struct {
    // requests
    pub const req_get_xdg_surface: u16 = 2; // (id: new_id<xdg_surface>, surface: object<wl_surface>)
};

pub const xdg_surface = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_get_toplevel: u16 = 1; // (id: new_id<xdg_toplevel>)
    pub const req_get_popup: u16 = 2; // (id: new_id<xdg_popup>, parent: object<xdg_surface>?, positioner: object<xdg_positioner>)
    pub const req_set_window_geometry: u16 = 3; // (x: int, y: int, width: int, height: int)
    pub const req_ack_configure: u16 = 4; // (serial: uint)
    // events
    pub const ev_configure: u16 = 0; // (serial: uint)
};

pub const xdg_toplevel = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_set_parent: u16 = 1; // (parent: object<xdg_toplevel>?)
    pub const req_set_title: u16 = 2; // (title: string)
    pub const req_set_app_id: u16 = 3; // (app_id: string)
    pub const req_set_max_size: u16 = 7; // (width: int, height: int)
    pub const req_set_min_size: u16 = 8; // (width: int, height: int)
    pub const req_set_maximized: u16 = 9;
    pub const req_unset_maximized: u16 = 10;
    pub const req_set_fullscreen: u16 = 11; // (output: object<wl_output>?)
    pub const req_unset_fullscreen: u16 = 12;
    pub const req_set_minimized: u16 = 13;
    // events
    pub const ev_configure: u16 = 0; // (width: int, height: int, states: array)
    pub const ev_close: u16 = 1;
    // enum state
    pub const state_activated: u32 = 4;
    pub const state_tiled_left: u32 = 5;
    pub const state_tiled_right: u32 = 6;
    pub const state_tiled_top: u32 = 7;
    pub const state_tiled_bottom: u32 = 8;
};

pub const xdg_popup = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_grab: u16 = 1; // (seat: object<wl_seat>, serial: uint)
    pub const req_reposition: u16 = 2; // (since v3) (positioner: object, token: uint)
    // events
    pub const ev_configure: u16 = 0; // (x: int, y: int, width: int, height: int)
    pub const ev_popup_done: u16 = 1;
    pub const ev_repositioned: u16 = 2; // (since v3) (token: uint)
};

/// xdg-decoration-unstable-v1.xml (wayland-protocols 1.49, v2)
pub const zxdg_decoration_manager_v1 = struct {
    // requests
    pub const req_get_toplevel_decoration: u16 = 1; // (id: new_id, toplevel: object<xdg_toplevel>)
};

pub const zxdg_toplevel_decoration_v1 = struct {
    // requests
    pub const req_destroy: u16 = 0;
    pub const req_set_mode: u16 = 1; // (mode: uint)
    // events
    pub const ev_configure: u16 = 0; // (mode: uint)
    // enum mode
    pub const mode_server_side: u32 = 2;
};

/// wlr-layer-shell-unstable-v1.xml (wlroots/wlr-protocols master, v5)
pub const zwlr_layer_shell_v1 = struct {
    pub const interface_name = "zwlr_layer_shell_v1";
    pub const max_version: u32 = 5;
    // requests
    pub const req_get_layer_surface: u16 = 0; // (id: new_id, surface: wl_surface, output: wl_output?, layer: uint, namespace: string)
    pub const req_destroy: u16 = 1; // (since v3)
};

pub const zwlr_layer_surface_v1 = struct {
    // requests
    pub const req_set_size: u16 = 0; // (width: uint, height: uint)
    pub const req_set_anchor: u16 = 1; // (anchor: uint)
    pub const req_set_exclusive_zone: u16 = 2; // (zone: int)
    pub const req_set_margin: u16 = 3; // (top: int, right: int, bottom: int, left: int)
    pub const req_set_keyboard_interactivity: u16 = 4; // (keyboard_interactivity: uint)
    pub const req_get_popup: u16 = 5; // (popup: object<xdg_popup>)
    pub const req_ack_configure: u16 = 6; // (serial: uint)
    pub const req_destroy: u16 = 7;
    // events
    pub const ev_configure: u16 = 0; // (serial: uint, width: uint, height: uint)
    pub const ev_closed: u16 = 1;
    // enum anchor (bitfield)
    pub const anchor_top: u32 = 1;
    pub const anchor_bottom: u32 = 2;
    pub const anchor_left: u32 = 4;
    pub const anchor_right: u32 = 8;
    // enum keyboard_interactivity
    pub const kb_none: u32 = 0;
    pub const kb_exclusive: u32 = 1;
    pub const kb_on_demand: u32 = 2; // (since v4)
};
