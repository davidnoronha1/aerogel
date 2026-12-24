//! What aerogel and md-layer-proxy say to each other (as `message.zig` messages, one per
//! datagram), and the proxy's config file, which describes widgets the same way. A missing field
//! takes the default here; an unknown one is an error. Both programs compile this file.

const std = @import("std");
pub const message = @import("message.zig");

/// Waits for a reply, which comes once the window may be opened.
pub const Register = struct {
    /// Names the window in later messages.
    window: []const u8,
    /// One of the two.
    widget: ?Widget = null,
    dialog: ?Dialog = null,
};

/// An event.
pub const Unregister = struct { window: []const u8 };

/// An event.
pub const Resize = struct {
    /// Only left out for the widgets of a config file, which change together.
    window: ?[]const u8 = null,
    surface: Surface,
};

pub const Method = enum { register, unregister, resize };

/// How large a widget with popouts is now, and where it takes input besides its own strip.
pub const Surface = struct {
    height: u31,
    /// 1 takes the keyboard on demand.
    keyboard: u1,
    x: ?u31 = null,
    y: ?u31 = null,
    w: ?u31 = null,
    h: ?u31 = null,

    pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

    pub fn area(s: Surface) error{InvalidRegion}!?Rect {
        if (s.x == null and s.y == null and s.w == null and s.h == null) return null;
        const rect: Rect = .{
            .x = s.x orelse return error.InvalidRegion,
            .y = s.y orelse return error.InvalidRegion,
            .w = s.w orelse return error.InvalidRegion,
            .h = s.h orelse return error.InvalidRegion,
        };
        if (rect.w == 0 or rect.h == 0) return error.InvalidRegion;
        _ = std.math.add(i32, rect.x, rect.w) catch return error.InvalidRegion;
        _ = std.math.add(i32, rect.y, rect.h) catch return error.InvalidRegion;
        return rect;
    }
};

/// A window that keeps one size.
pub const Dialog = struct { app_id: []const u8, width: u31, height: u31 };

/// Key colours a widget can have.
pub const max_keys = 4;

/// In the order of zwlr_layer_shell_v1.layer, whose values these are on the wire.
pub const Layer = enum(u32) { background, bottom, top, overlay };

pub const Keyboard = enum { none, on_demand, exclusive };

/// A screen edge to anchor to.
pub const Edge = enum { top, bottom, left, right };

/// 0 stretches between the two opposite edges, which must both be anchored.
pub const Size = struct { width: u32 = 400, height: u32 = 300 };

pub const Margin = struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 };

/// Show pixels of exactly `from` (`RRGGBB`, opaque) as `to` (`RRGGBBAA`).
pub const Key = struct { from: []const u8, to: []const u8 };

pub const Widget = struct {
    /// Exact app_id, or a prefix followed by '*'. The first matching widget wins.
    app_id: []const u8,
    layer: Layer = .top,
    anchor: []const Edge = &.{ .top, .right },
    size: Size = .{},
    margin: Margin = .{},
    /// Exclusive zone, in pixels.
    exclusive: i32 = 0,
    keyboard: Keyboard = .none,
    /// `wl_output` name; the compositor chooses when null.
    output: ?[]const u8 = null,
    /// Static socket path. In dynamic mode any nonempty value enables popout input regions.
    control: ?[]const u8 = null,
    keys: []const Key = &.{},
};

/// The whole file.
pub const File = struct {
    widgets: []const Widget = &.{},
    /// Dialog windows, which keep one size, so niri and sway float them. Each entry is an app_id
    /// prefix that the size follows: `<prefix><width>x<height>`, then nothing or `-...`. The
    /// default is md-dialog's windows, so every config covers them.
    dialogs: []const []const u8 = &.{"chrome-localhost__md-dialog-"},
};
