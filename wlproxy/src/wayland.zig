//! The parts of md-layer-proxy that a small Wayland client needs too, as the package's `wayland`
//! module: the wire format and the connection's socket. Linux only.

pub const wire = @import("wire.zig");
pub const socket = @import("socket.zig");
pub const Layer = @import("layer").Layer;
