//! Tests of the daemon's routing, grants and window bookkeeping.

const std = @import("std");
const platform = @import("../../src-zig/platform/platform.zig");
const bridge_mod = @import("../../src-zig/bridge/bridge.zig");
const BridgeServer = bridge_mod.BridgeServer;
const server_mod = @import("../../src-zig/server/bridge_http_server.zig");
const BridgeHttpServer = server_mod.BridgeHttpServer;
const launch_args = @import("../../src-zig/daemon/launch_args.zig");
const files_mod = @import("../../src-zig/files/grants.zig");
const FileGrants = files_mod.FileGrants;
const protocol = @import("../../src-zig/daemon/protocol.zig");
const origin_mod = @import("../../src-zig/daemon/origin.zig");
const idle_mod = @import("../../src-zig/daemon/idle.zig");
const apps_mod = @import("../../src-zig/daemon/hosted_app.zig");
const TargetEntry = apps_mod.TargetEntry;
const DaemonApp = apps_mod.DaemonApp;
const revokeWindowGrants = apps_mod.revokeWindowGrants;
const launch_mod = @import("../../src-zig/daemon/launch.zig");
const appendConfiguredLaunchFiles = launch_mod.appendConfiguredLaunchFiles;
const windows_mod = @import("../../src-zig/daemon/windows.zig");
const PendingWindow = windows_mod.PendingWindow;
const daemon_mod = @import("../../src-zig/daemon/daemon.zig");
const dispatchByHost = daemon_mod.dispatchByHost;
const Daemon = daemon_mod.Daemon;

fn makeTestDaemonApp(
    alloc: std.mem.Allocator,
    io: std.Io,
    slug: []const u8,
    port: u16,
    dir: []const u8,
) !*DaemonApp {
    const app = try alloc.create(DaemonApp);
    errdefer alloc.destroy(app);
    const slug_owned = try alloc.dupe(u8, slug);
    errdefer alloc.free(slug_owned);
    const config_key = try alloc.dupe(u8, slug);
    errdefer alloc.free(config_key);
    const app_id = try alloc.dupe(u8, slug);
    errdefer alloc.free(app_id);
    const origin = try origin_mod.formatOrigin(alloc, slug, port);
    errdefer alloc.free(origin);
    const ws_url = try std.fmt.allocPrint(alloc, "ws://{s}.localhost:{d}{s}", .{ slug, port, bridge_mod.WsPath });
    errdefer alloc.free(ws_url);
    const working_dir = try alloc.dupe(u8, dir);
    errdefer alloc.free(working_dir);

    const fg = try FileGrants.init(alloc, io);
    errdefer fg.deinit();

    app.* = .{
        .allocator = alloc,
        .io = io,
        .slug = slug_owned,
        .config_key = config_key,
        .app_id = app_id,
        .origin = origin,
        .ws_url = ws_url,
        .working_dir = working_dir,
        .config = .{},
        .native_caps = @import("../../src-zig/native.zig").LibraryList.init(alloc),
        .files = fg,
        .bridge = undefined,
        .sub_server = undefined,
    };

    const br = try BridgeServer.init(alloc, io, &.{}, null);
    errdefer br.deinit();
    br.files = fg;
    br.secret = platform.random.hex16();
    app.bridge = br;

    const sub = try BridgeHttpServer.init(alloc, io, .{
        .port = port,
        .origin = origin,
        .assets = .{ .disk = dir },
        .working_dir = dir,
        .listen = false,
        .bridge = br,
    });
    errdefer sub.deinit();
    try sub.addDefaultMiddleware();
    app.sub_server = sub;
    return app;
}

const TestRouterCtx = struct {
    port: u16,
    apps: std.StringHashMap(*DaemonApp),
};

const test_http = @import("../support/http.zig");

fn testRouterHandler(
    ctx: ?*anyopaque,
    req: *server_mod.Request,
    res: *server_mod.Response,
    next: *const server_mod.Next,
) anyerror!void {
    _ = next;
    const self: *TestRouterCtx = @ptrCast(@alignCast(ctx.?));
    return dispatchByHost(self.port, &self.apps, req, res);
}

const ServerEventLoop = @import("../../src-zig/server/event_loop.zig").EventLoop;

/// A request for a file grant, addressed to `app`'s own origin.
fn fileRequest(
    alloc: std.mem.Allocator,
    io: std.Io,
    port: u16,
    app: []const u8,
    method: std.http.Method,
    token: []const u8,
    extra: []const std.http.Header,
) !test_http.Reply {
    const path = try std.fmt.allocPrint(alloc, "/_aerogel/file/{s}", .{token});
    defer alloc.free(path);
    const host = try std.fmt.allocPrint(alloc, "{s}.localhost:{d}", .{ app, port });
    defer alloc.free(host);
    const headers = try std.mem.concat(alloc, std.http.Header, &.{ &.{.{ .name = "Host", .value = host }}, extra });
    defer alloc.free(headers);
    return test_http.fetch(alloc, io, port, .{ .method = method, .path = path, .headers = headers });
}

const RouterHarness = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    router: *BridgeHttpServer,
    port: u16,
    ctx: *TestRouterCtx,
    loop: *ServerEventLoop,

    fn start(alloc: std.mem.Allocator, io: std.Io) !*RouterHarness {
        const self = try alloc.create(RouterHarness);
        errdefer alloc.destroy(self);

        const router = try BridgeHttpServer.init(alloc, io, .{ .origin = "http://127.0.0.1:0", .assets = .{ .disk = "." } });
        errdefer router.deinit();
        const port = router.port;

        const ctx = try alloc.create(TestRouterCtx);
        errdefer alloc.destroy(ctx);
        ctx.* = .{
            .port = port,
            .apps = std.StringHashMap(*DaemonApp).init(alloc),
        };
        errdefer ctx.apps.deinit();

        try router.use(ctx, testRouterHandler);
        try router.addDefaultMiddleware();

        const loop = try ServerEventLoop.init(alloc, io, router, null);
        errdefer loop.stopAndDestroy();
        try loop.startThread();
        self.* = .{
            .alloc = alloc,
            .io = io,
            .router = router,
            .port = port,
            .ctx = ctx,
            .loop = loop,
        };
        return self;
    }

    fn addApp(self: *RouterHarness, app: *DaemonApp) !void {
        try self.ctx.apps.put(app.slug, app);
    }

    fn deinit(self: *RouterHarness) void {
        self.loop.stopAndDestroy();
        self.router.deinit();
        self.ctx.apps.deinit();
        self.alloc.destroy(self.ctx);
        self.alloc.destroy(self);
    }
};

test "daemon: file grants are isolated across app origins" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "HELLO_DAEMON_FILE" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "a.txt" });
    defer alloc.free(file_abs);

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();

    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    const app_b = try makeTestDaemonApp(alloc, io, "app-b", h.port, dir_abs);
    defer app_b.deinit();
    try h.addApp(app_a);
    try h.addApp(app_b);

    const tok_a = try app_a.files.grant(file_abs, .{ .read = true, .write = true });
    const tok_b = try app_b.files.grant(file_abs, .{ .read = true });

    // App A's own origin resolves its token.
    {
        const origin = try std.fmt.allocPrint(alloc, "http://app-a.localhost:{d}", .{h.port});
        defer alloc.free(origin);
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &tok_a, &.{.{ .name = "Origin", .value = origin }});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        try std.testing.expectEqualStrings("HELLO_DAEMON_FILE", r.body);
    }

    // App B's origin presenting App A's valid token -> 404.
    {
        const origin = try std.fmt.allocPrint(alloc, "http://app-b.localhost:{d}", .{h.port});
        defer alloc.free(origin);
        const r = try fileRequest(alloc, io, h.port, "app-b", .GET, &tok_a, &.{.{ .name = "Origin", .value = origin }});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }

    // Same for HEAD and PUT: never cross origins.
    {
        const r = try fileRequest(alloc, io, h.port, "app-b", .HEAD, &tok_a, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }
    {
        const r = try fileRequest(alloc, io, h.port, "app-b", .PUT, &tok_a, &.{.{ .name = "X-Aerogel-Force", .value = "1" }});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }

    // App A's token also splits by method/rights and ranges as expected.
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &tok_a, &.{.{ .name = "Range", .value = "bytes=0-4" }});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.partial_content, r.status);
        try std.testing.expectEqualStrings("HELLO", r.body);
    }
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &tok_b, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }
}

test "daemon: window close and app unload revoke file grants" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "w.txt", .data = "WINDOW_SCOPED" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "w.txt" });
    defer alloc.free(file_abs);

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();

    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    try h.addApp(app_a);

    const app_tok = try app_a.files.grant(file_abs, .{ .read = true });
    const win_info = try app_a.files.grantWithInfoScoped(file_abs, .{ .read = true }, 42);
    defer alloc.free(win_info.path);

    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &win_info.token, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
    }

    // Window close (Target.targetDestroyed / detached -> removeTarget) revokes
    // that window's scope only.
    var entry: TargetEntry = .{
        .target_id = undefined,
        .session_id = undefined,
        .grant_scope = 42,
    };
    revokeWindowGrants(app_a, &entry);
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &win_info.token, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &app_tok, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
    }

    // App unload (DaemonApp.deinit -> files.deinit -> revokeAll) drops
    // everything, including app-wide/native grants.
    app_a.files.revokeAll();
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, &app_tok, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.not_found, r.status);
    }
    try std.testing.expectEqual(@as(usize, 0), app_a.files.grants.count());
}

test "daemon: launch-argument files are granted and exposed in launchArgs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4 launch arg" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(file_abs);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const h = try RouterHarness.start(alloc, io);
    defer h.deinit();
    const app_a = try makeTestDaemonApp(alloc, io, "app-a", h.port, dir_abs);
    defer app_a.deinit();
    try h.addApp(app_a);

    // Non-absolute and non-regular entries are refused by the daemon.
    const requested = [_]protocol.LaunchFile{
        .{ .path = file_abs, .read = true, .write = true },
        .{ .path = "doc.pdf", .read = true }, // relative -> skipped
        .{ .path = dir_abs, .read = true }, // directory -> skipped
    };
    const grants = launch_args.grantFiles(a, app_a.slug, app_a.files, &requested, 9);
    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings(file_abs, grants[0].path);
    try std.testing.expectEqual(@as(u64, "%PDF-1.4 launch arg".len), grants[0].size);
    try std.testing.expect(grants[0].mtimeMs > 0);
    try std.testing.expect(grants[0].read and grants[0].write);

    // Serialized launchArgs.files carries the token/etag metadata.
    const payload = launch_args.LaunchPayload{
        .launchId = 1,
        .argv = &.{file_abs},
        .cwd = dir_abs,
        .files = grants,
    };
    const json = try std.fmt.allocPrint(a, "{f}", .{
        std.json.fmt(payload, .{ .emit_null_optional_fields = false }),
    });
    const Parsed = struct {
        files: ?[]const struct {
            path: []const u8,
            token: []const u8,
            etag: []const u8,
            size: u64,
            mtimeMs: i64,
            mode: u32,
            read: bool,
            write: bool,
        } = null,
    };
    const parsed = try std.json.parseFromSlice(Parsed, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const jf = parsed.value.files.?;
    try std.testing.expectEqual(@as(usize, 1), jf.len);
    try std.testing.expectEqualStrings(file_abs, jf[0].path);
    try std.testing.expectEqualStrings(grants[0].token, jf[0].token);
    try std.testing.expectEqualStrings(grants[0].etag, jf[0].etag);
    try std.testing.expectEqual(@as(u64, "%PDF-1.4 launch arg".len), jf[0].size);

    // The token from launchArgs resolves on the app's origin.
    {
        const r = try fileRequest(alloc, io, h.port, "app-a", .GET, jf[0].token, &.{});
        defer r.deinit(alloc);
        try std.testing.expectEqual(.ok, r.status);
        try std.testing.expectEqualStrings("%PDF-1.4 launch arg", r.body);
    }
}

test "daemon: config launch.grantArgFiles defaults to none and caps positional access" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ro.txt", .data = "read only" });
    try tmp.dir.setFilePermissions(io, "ro.txt", .fromMode(0o444), .{});
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const file_abs = try std.fs.path.join(alloc, &.{ dir_abs, "doc.pdf" });
    defer alloc.free(file_abs);
    const ro_abs = try std.fs.path.join(alloc, &.{ dir_abs, "ro.txt" });
    defer alloc.free(ro_abs);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const argv = [_][]const u8{ "doc.pdf", "--page=2", "missing.pdf", "ro.txt" };

    // Default: positional argv files are not granted.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .none);
        try std.testing.expectEqual(@as(usize, 0), entries.items.len);
    }

    // Opt-in read: canonical paths, flags/missing skipped, never write.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .read);
        try std.testing.expectEqual(@as(usize, 2), entries.items.len);
        try std.testing.expectEqualStrings(file_abs, entries.items[0].path);
        try std.testing.expect(entries.items[0].read and !entries.items[0].write);
        try std.testing.expectEqualStrings(ro_abs, entries.items[1].path);
        try std.testing.expect(entries.items[1].read and !entries.items[1].write);
    }

    // Opt-in read_write: writable file gets write; read-only file is downgraded.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try appendConfiguredLaunchFiles(a, &entries, &argv, dir_abs, .read_write);
        try std.testing.expectEqual(@as(usize, 2), entries.items.len);
        try std.testing.expect(entries.items[0].read and entries.items[0].write);
        try std.testing.expect(entries.items[1].read and !entries.items[1].write);
    }

    // Duplicates against explicit launch requests are not re-granted/escalated.
    {
        var entries: std.ArrayList(protocol.LaunchFile) = .empty;
        try entries.append(a, .{ .path = file_abs, .read = true, .write = false });
        try appendConfiguredLaunchFiles(a, &entries, &.{file_abs}, dir_abs, .read_write);
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expect(entries.items[0].read and !entries.items[0].write);
    }
}

test "daemon: external window lifecycle updates idle timer and sends closed event" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const sock_path = "/tmp/aerogel-test-ext-win.sock";
    platform.ipc.removeEndpoint(alloc, sock_path);
    defer platform.ipc.removeEndpoint(alloc, sock_path);

    const listener = try platform.ipc.listen(alloc, sock_path);
    defer platform.handle.close(listener);
    const client_fd = try platform.ipc.connect(sock_path);
    defer platform.handle.close(client_fd);
    const server_fd = platform.ipc.accept(listener) orelse return error.AcceptFailed;

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    var d = Daemon{
        .allocator = alloc,
        .io = io,
        .environ_map = &env,
        .options = .{},
        .file_search = .{ .allocator = alloc, .io = std.testing.io },
        .paths = .{
            .dir = try alloc.dupe(u8, "/tmp"),
            .socket = try alloc.dupe(u8, sock_path),
            .lock = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win.lock"),
            .log = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win.log"),
        },
        .profile_dir = try alloc.dupe(u8, "/tmp/aerogel-test-ext-win-profile"),
        .http_server = undefined,
        .http_port = 23456,
        .cdp = undefined,
        .loop = undefined,
        .apps_by_slug = std.StringHashMap(*DaemonApp).init(alloc),
        .apps_by_config = std.StringHashMap(*DaemonApp).init(alloc),
        .target_to_slug = std.StringHashMap([]u8).init(alloc),
        .idle_timer = idle_mod.IdleTimer.init(5000, 100),
        .started_at_ms = 100,
    };
    defer {
        d.failAllPendingWindows("test", "cleanup");
        d.pending_windows.deinit(alloc);
        d.closeAllExternalWindows();
        d.external_windows.deinit(alloc);
        d.helper_pids.deinit(alloc);
        d.apps_by_slug.deinit();
        d.apps_by_config.deinit();
        d.target_to_slug.deinit();
        alloc.free(d.profile_dir);
        d.paths.?.deinit(alloc);
    }

    const pw = try alloc.create(PendingWindow);
    pw.* = .{
        .allocator = alloc,
        .client = .{ .fd = server_fd, .id = 3 },
        .url = try alloc.dupe(u8, "http://localhost:45678/page.html"),
        .existing_targets = std.StringHashMap(void).init(alloc),
        .stage = .waiting_target,
        .deadline_ms = 9999999999,
    };
    try pw.existing_targets.put(try alloc.dupe(u8, "OLD-TARGET"), {});
    try d.pending_windows.append(alloc, pw);

    // Pre-existing target and wrong URL are ignored.
    Daemon.onTargetInfo(&d, "OLD-TARGET", "page", "http://localhost:45678/page.html");
    Daemon.onTargetInfo(&d, "NEW-OTHER", "page", "http://localhost:45678/other.html");
    Daemon.onTargetInfo(&d, "NEW-IFRAME", "iframe", "http://localhost:45678/page.html");
    try std.testing.expectEqual(@as(usize, 1), d.pending_windows.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.idle_timer.active_windows);

    // Matching new page target completes the open and counts for idle exit.
    Daemon.onTargetInfo(&d, "NEW-PAGE-1", "page", "http://localhost:45678/page.html#ready");
    try std.testing.expectEqual(@as(usize, 0), d.pending_windows.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.external_windows.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.idle_timer.active_windows);
    try std.testing.expect(!d.idle_timer.shouldExit(100_000));

    // A side that sends nothing holds nobody up for good.
    const stopped: std.atomic.Value(bool) = .init(true);
    @import("../../src-zig/util/time.zig").setIo(std.testing.io);
    try std.testing.expectError(error.TimedOut, protocol.readLineFd(alloc, server_fd, 4096, .{ .timeout_ms = 1 }));
    try std.testing.expectError(error.Stopped, protocol.readLineFd(alloc, server_fd, 4096, .{ .stop_flag = &stopped }));

    const open_line = (try protocol.readLineFd(alloc, client_fd, 4096, .{})).?;
    defer alloc.free(open_line);
    const open_parsed = try std.json.parseFromSlice(protocol.Reply, alloc, open_line, .{ .ignore_unknown_fields = true });
    defer open_parsed.deinit();
    try std.testing.expectEqual(3, open_parsed.value.id);
    try std.testing.expectEqualStrings("NEW-PAGE-1", open_parsed.value.result.?.targetId.?);

    // Target destruction sends the `closed` event and decrements idle count.
    d.removeTarget("NEW-PAGE-1");
    try std.testing.expectEqual(@as(usize, 0), d.external_windows.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.idle_timer.active_windows);

    const closed_line = (try protocol.readLineFd(alloc, client_fd, 4096, .{})).?;
    defer alloc.free(closed_line);
    try std.testing.expectEqualStrings("{\"method\":\"closed\",\"params\":{}}", closed_line);
    try std.testing.expectEqual(@as(?[]u8, null), try protocol.readLineFd(alloc, client_fd, 4096, .{}));
}
