//! Small helpers for launchers and apps (`aerogel.utils`).

const socket_mod = @import("net/socket.zig");

/// A port that was free a moment ago, for one-off servers.
pub const freePort = socket_mod.findFreePort;
