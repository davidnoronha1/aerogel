//! The md-layer-proxy config file (JSON), as typed structs. A missing field takes the default
//! here; an unknown one is an error. Aerogel uses the same Widget schema at runtime.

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
