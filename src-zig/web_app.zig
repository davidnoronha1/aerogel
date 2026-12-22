//! `aerogel app`: runs a front-end-only web app from a folder. The app gets no bridge, no
//! shim and no secret: the server is the plain static file server, and the app is ordinary web
//! code. Two modes:
//!
//!   aerogel app --dir <webroot> [--port N] [--profile <dir>] [--browser <chromium>]
//!     Serves the folder and opens an --app window on the profile. The server runs for as long
//!     as that profile's Chromium runs. A busy port is replaced by a free one (said on stderr).
//!     Nothing is installed. If the window is handed to a Chromium that is already running on
//!     the profile, the server keeps serving until that browser exits.
//!
//!   aerogel app --dir <webroot> --port N --file <path> [--profile <dir>] [--browser <chromium>]
//!     Installs the folder as a web app on localhost:N when the profile does not have it yet
//!     (the port is the app's identity, so a busy port is an error), then opens the installed app
//!     with the file's real path in its URL as `?file=<path>`. The installed app needs no server.
//!
//! The default profile is `<aerogel data dir>/webapps`, the same profile `install-pwa` uses.

const std = @import("std");
const server_mod = @import("server/http_server.zig");
const pwa = @import("protocol/pwa.zig");
const pwa_install = @import("pwa_install.zig");
const platform = @import("platform/platform.zig");
const socket_mod = @import("net/socket.zig");
const log_mod = @import("util/log.zig");
const time_mod = @import("util/time.zig");

pub const Options = struct {
    dir: ?[]const u8 = null,
    /// 0 means any free port (serve mode only; --file needs a fixed port).
    port: u16 = 0,
    profile: ?[]const u8 = null,
    file: ?[]const u8 = null,
    browser: ?[]const u8 = null,
};

const default_browser = "/usr/bin/chromium";

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, opts: Options) !void {
    const dir = opts.dir orelse return usage("--dir is required");
    const profile = opts.profile orelse try platform.process.userDataDir(allocator, environ, &.{ "aerogel", "webapps" });
    const browser = opts.browser orelse default_browser;
    try std.Io.Dir.cwd().createDirPath(io, profile);

    if (opts.file) |file| {
        if (opts.port == 0) return usage("--port is required with --file (the port is the app's identity)");
        return openFile(allocator, io, environ, .{ .dir = dir, .port = opts.port, .file = file, .profile = profile, .browser = browser });
    }
    return serveWindow(allocator, io, dir, opts.port, profile, browser);
}

/// Serve `dir` for as long as the profile's Chromium runs, with a window open on it.
fn serveWindow(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, wanted_port: u16, profile: []const u8, browser: []const u8) !void {
    const wanted = if (wanted_port == 0) socket_mod.findFreePort(io) else wanted_port;
    const origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{wanted});
    var srv = try server_mod.HTTPServer.init(allocator, io, wanted, origin, .{ .disk = dir }, null, null);
    defer srv.deinit();
    try srv.addDefaultMiddleware();
    try srv.start();
    if (srv.port != wanted) {
        log_mod.logger.warn("port {d} is in use; serving on port {d} instead", .{ wanted, srv.port });
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(allocator, "aerogel app: port {d} is in use, serving on port {d}\n", .{ wanted, srv.port }));
    }
    const url = try std.fmt.allocPrint(allocator, "http://localhost:{d}/", .{srv.port});

    var serving = try io.concurrent(serveThread, .{srv});
    defer {
        srv.stop();
        _ = serving.await(io);
    }

    const lock_path = try std.fmt.allocPrint(allocator, "{s}/SingletonLock", .{profile});
    const log_path = try std.fmt.allocPrint(allocator, "{s}/aerogel-app.log", .{profile});
    const udir_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile});
    const app_arg = try std.fmt.allocPrint(allocator, "--app={s}", .{url});
    const argv = [_][]const u8{ browser, udir_arg, "--no-first-run", "--no-default-browser-check", "--new-window", app_arg };
    try platform.process.spawnDetached(allocator, browser, &argv, log_path);

    // Chromium keeps SingletonLock (a link to "<host>-<pid>") while a browser runs on the profile.
    // That pid is the one to wait for: it is the window's process even when our own child handed
    // the window over and exited at once.
    const holder = (try awaitLockHolder(io, lock_path, 20_000)) orelse {
        log_mod.logger.err("browser did not start on profile {s}", .{profile});
        return error.BrowserNotStarted;
    };
    while (platform.process.isAlive(holder)) time_mod.sleepMs(500);
    log_mod.logger.info("browser closed; stopping the app server", .{});
}

fn serveThread(srv: *server_mod.HTTPServer) void {
    srv.run() catch |err| log_mod.logger.err("aerogel app server: {any}", .{err});
}

const OpenFileOptions = struct {
    dir: []const u8,
    port: u16,
    file: []const u8,
    profile: []const u8,
    browser: []const u8,
};

fn openFile(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, opts: OpenFileOptions) !void {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, opts.file, allocator);
    const origin = try std.fmt.allocPrint(allocator, "http://localhost:{d}", .{opts.port});
    const manifest_id = try pwa.resolveManifestId(allocator, origin, "/");

    // Install on first use. The install step refuses a busy port with its own error.
    if ((try pwa.findInstalledAppId(allocator, io, opts.profile, manifest_id)) == null) {
        try pwa_install.run(allocator, io, environ, .{
            .dir = opts.dir,
            .port = opts.port,
            .profile = opts.profile,
            .browser = opts.browser,
        });
    }
    const app_id = (try pwa.findInstalledAppId(allocator, io, opts.profile, manifest_id)) orelse {
        log_mod.logger.err("web app for {s} is not installed in {s}", .{ origin, opts.profile });
        return error.AppNotInstalled;
    };

    const url = try std.fmt.allocPrint(allocator, "{s}/?file={s}", .{ origin, try encodeComponent(allocator, real) });
    const udir_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{opts.profile});
    const id_arg = try std.fmt.allocPrint(allocator, "--app-id={s}", .{app_id});
    const log_path = try std.fmt.allocPrint(allocator, "{s}/aerogel-app.log", .{opts.profile});
    const argv = [_][]const u8{ opts.browser, udir_arg, id_arg, url };
    try platform.process.spawnDetached(allocator, opts.browser, &argv, log_path);
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(allocator, "{s}\n", .{url}));
}

/// The pid in SingletonLock ("<host>-<pid>"), or null if there is no live holder in `timeout_ms`.
fn awaitLockHolder(io: std.Io, lock_path: []const u8, timeout_ms: u64) !?platform.process.Pid {
    var waited: u64 = 0;
    while (true) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().readLink(io, lock_path, &buf)) |n| {
            if (lockPid(buf[0..n])) |pid| {
                if (platform.process.isAlive(pid)) return pid;
            }
        } else |_| {}
        if (waited >= timeout_ms) return null;
        time_mod.sleepMs(100);
        waited += 100;
    }
}

/// Parses the pid out of a SingletonLock target such as "hostname-12345".
pub fn lockPid(target: []const u8) ?platform.process.Pid {
    const dash = std.mem.lastIndexOfScalar(u8, target, '-') orelse return null;
    return std.fmt.parseInt(platform.process.Pid, target[dash + 1 ..], 10) catch null;
}

/// Percent-encodes everything except the RFC 3986 unreserved characters (for a query value).
pub fn encodeComponent(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') {
            try out.append(allocator, ch);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[ch >> 4], hex[ch & 15] });
        }
    }
    return out.toOwnedSlice(allocator);
}

fn usage(msg: []const u8) error{UsageError} {
    log_mod.logger.err("app: {s}", .{msg});
    return error.UsageError;
}

test "web app: SingletonLock target yields the holder pid" {
    try std.testing.expectEqual(@as(?platform.process.Pid, 4242), lockPid("my-host-4242"));
    try std.testing.expectEqual(@as(?platform.process.Pid, null), lockPid("nodash"));
}

test "web app: ?file= value is percent-encoded" {
    const alloc = std.testing.allocator;
    const enc = try encodeComponent(alloc, "/home/a b/x&y=z.pdf");
    defer alloc.free(enc);
    try std.testing.expectEqualStrings("%2Fhome%2Fa%20b%2Fx%26y%3Dz.pdf", enc);
}

test "web app: a dead pid is not a live lock holder" {
    // Pid 0 never names a live process in this probe; the serve loop relies on this to stop.
    try std.testing.expect(!platform.process.isAlive(platform.process.no_pid));
}
