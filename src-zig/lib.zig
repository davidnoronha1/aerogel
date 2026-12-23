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
//!     try app.server.?.get("/api/health", health);
//!     try app.run();
//! }
//!
//! fn health(req: *aerogel.Request, res: *aerogel.Response) anyerror!void {
//!     _ = req;
//!     try res.text("ok");
//! }
//! ```
//!
//! Middleware runs in registration order. `App.init` registers everything
//! during config setup: the bridge (`bridge/http_mount.zig`, only when a bridge
//! exists) first, then the static `file_server` via
//! `BridgeHttpServer.addDefaultMiddleware()`. Middleware added after `App.init` runs
//! after them, so it only sees requests they pass through. `App` creates the
//! server inside `init`, so there is currently no way to insert middleware
//! ahead of the built-ins through the `App` API.

const app_mod = @import("app.zig");
const config_mod = @import("config.zig");
const bridge_mod = @import("bridge/bridge.zig");
const server_mod = @import("server/bridge_http_server.zig");
const package_mod = @import("packager/package.zig");
const installer_mod = @import("installer.zig");
const sandbox_mod = @import("security/sandbox.zig");
const files_mod = @import("files/grants.zig");
const daemon_mod = @import("daemon/daemon.zig");
const client_mod = @import("daemon/client.zig");
const daemon_protocol_mod = @import("daemon/protocol.zig");

pub const AEROGEL_VERSION = "0.0.1";

/// App lifecycle, config loading, embedded package detection, browser launch,
/// native library loading, and default installer hooks.
pub const App = app_mod.App;
pub const Options = app_mod.Options;

/// Configuration types.
pub const Config = config_mod.Config;
pub const PermissionsConfig = config_mod.PermissionsConfig;
pub const PermissionsDisk = config_mod.PermissionsDisk;
pub const SandboxConfig = sandbox_mod.SandboxConfig;
pub const SandboxDisk = sandbox_mod.SandboxDisk;

/// Express-style HTTP server and middleware types.
pub const BridgeHttpServer = server_mod.BridgeHttpServer;
pub const Request = server_mod.Request;
pub const Response = server_mod.Response;
pub const Middleware = server_mod.Middleware;
pub const Next = server_mod.Next;
pub const AssetSource = server_mod.AssetSource;
pub const MiddlewareHandlerFn = server_mod.MiddlewareHandlerFn;
pub const SimpleMiddlewareFn = server_mod.SimpleMiddlewareFn;
pub const RouteHandlerFn = server_mod.RouteHandlerFn;
pub const PlainHandlerFn = server_mod.PlainHandlerFn;

/// Bridge and package access for advanced consumers/custom hooks.
pub const BridgeServer = bridge_mod.BridgeServer;
pub const Bridge = BridgeServer;
pub const PackageReader = package_mod.PackageReader;

/// Built-in `fs_*` bridge functions; set `Config.builtinFs` to turn them on.
pub const builtin_fs = @import("files/builtin_fs.zig");

/// File capability grants (`/_aerogel/file/<token>`).
pub const FileGrants = files_mod.FileGrants;
pub const GrantFlags = files_mod.GrantFlags;
pub const GrantInfo = files_mod.GrantInfo;
pub const FileToken = files_mod.Token;
pub const FileIdentity = files_mod.FileIdentity;
pub const AG_FILE_READ = files_mod.AG_FILE_READ;
pub const AG_FILE_WRITE = files_mod.AG_FILE_WRITE;

/// Installer helpers used by the default install/uninstall hooks.
pub const installer = installer_mod;

/// Shared daemon host and thin client API for launchers.
pub const daemon = daemon_mod;
pub const client = client_mod;
pub const daemon_protocol = daemon_protocol_mod;

/// Path, asset-directory and port helpers for launchers.
pub const utils = @import("utils.zig");
