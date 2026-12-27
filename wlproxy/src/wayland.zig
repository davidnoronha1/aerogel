//! The parts of md-layer-proxy that a small Wayland client needs too, as the package's `wayland`
//! module: the wire format, the connection's socket and the client's side of it. Linux only.

pub const wire = @import("wire.zig");
pub const socket = @import("socket.zig");
pub const Client = @import("Client.zig");
pub const Layer = @import("layer").Layer;
