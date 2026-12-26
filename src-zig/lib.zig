//! Aerogel public library API.
//!
//! Add Aerogel as a Zig package dependency and build an app with:
//!
//! ```zig
//! const std = @import("std");
//! const aerogel = @import("aerogel");
//!
//! pub fn main(init: std.process.Init) !void {
//!     const app = try aerogel.App.init(init, .{
//!         .config = .{
//!             .appId = "my-app",
//!             .port = 8080,
//!         },
//!         .working_dir = ".",
//!     });
//!     defer app.deinit();
//!
//!     try app.server.?.useFirst(null, health);
//!     try app.run();
//! }
//!
//! fn health(_: ?*anyopaque, req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
//!     if (!std.mem.eql(u8, req.path, "/api/health")) return next.run();
//!     try res.text("ok");
//! }
//! ```
//!
//! `App.init` adds the static file server. `useFirst` puts middleware ahead of
//! it; `use` puts it behind, where it sees only what the file server passes on.
//! The bridge's own `/_aerogel/` paths are answered before any middleware.

const app_mod = @import("app.zig");
const config_mod = @import("config.zig");
const server_mod = @import("server/bridge_http_server.zig");
const sandbox_mod = @import("security/sandbox.zig");
const client_mod = @import("daemon/client.zig");
const tasks_mod = @import("server/tasks.zig");

pub const AEROGEL_VERSION = @import("banner.zig").version;

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

/// App lifecycle, config loading, embedded package detection, browser launch,
/// native library loading, and default installer hooks.
pub const App = app_mod.App;
pub const Options = app_mod.Options;

// ---------------------------------------------------------------------------
// Scheduling
// ---------------------------------------------------------------------------

/// Run native work on a poll loop: the app's (`App.tasks()`), its `worker()` for
/// what takes a while, or one of your own.
pub const Tasks = tasks_mod.Tasks;
pub const Source = tasks_mod.Source;
/// What a `Source` waits on.
pub const PollFd = @import("platform/platform.zig").event.PollFd;

// ---------------------------------------------------------------------------
// Capabilities
// ---------------------------------------------------------------------------

/// A native feature for `Options.capabilities`: pages call its commands and
/// follow its channels.
pub const Capability = @import("capability.zig").Capability;
/// What a capability's `start` receives.
pub const CapabilityHost = @import("capability.zig").Host;
/// Pre-serialized JSON text returned directly from a capability's `run`.
pub const JsonRaw = @import("protocol/message.zig").Raw;

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

/// Configuration types.
pub const Config = config_mod.Config;
pub const PermissionsConfig = config_mod.PermissionsConfig;
pub const PermissionsDisk = config_mod.PermissionsDisk;
pub const SandboxConfig = sandbox_mod.SandboxConfig;
pub const SandboxDisk = sandbox_mod.SandboxDisk;

// ---------------------------------------------------------------------------
// HTTP server
// ---------------------------------------------------------------------------

/// HTTP server and middleware types.
pub const BridgeHttpServer = server_mod.BridgeHttpServer;
pub const Request = server_mod.Request;
pub const Response = server_mod.Response;
pub const Middleware = server_mod.Middleware;
pub const Next = server_mod.Next;
pub const AssetSource = server_mod.AssetSource;
pub const Asset = server_mod.Asset;
pub const MiddlewareHandlerFn = server_mod.MiddlewareHandlerFn;

// ---------------------------------------------------------------------------
// Launcher helpers
// ---------------------------------------------------------------------------

/// Built-in `fs_*` bridge functions; set `Config.builtinFs` to turn them on.
pub const builtin_fs = @import("files/builtin_fs.zig");

/// Dynamically loaded SQLite3 wrapper (`libsqlite3.so.0`, no headers required).
pub const sqlite = @import("util/sqlite.zig");

/// Generic two-tier (in-memory + optional SQLite) cache with TTL and background refresh.
pub const cache = @import("util/cache.zig");

/// Thin client of the shared daemon, for launchers.
pub const client = client_mod;
pub const DesktopWindow = @import("desktop.zig");

/// Port, program, and desktop icon helpers for launchers.
pub const utils = struct {
    /// The absolute path of a program, given the value of `$PATH` and a name.
    pub const findProgram = @import("platform/platform.zig").process.findProgram;
    /// Start a program that outlives this one.
    pub const spawnDetached = @import("platform/platform.zig").process.spawnDetached;
    /// A port that was free a moment ago, for one-off servers.
    pub const freePort = @import("net/socket.zig").findFreePort;
    /// Desktop and theme icon lookup encoded as `data:` URLs.
    pub const icons = @import("util/icons.zig");
};
