//! Single-threaded non-blocking pipe-based CDP host for the Aerogel daemon.
//!
//! Runs entirely on the daemon's main `poll()` event-loop thread:
//!   - Zero background reader thread (saves a thread stack and eliminates mutexes).
//!   - `readFd()` is polled alongside the control, HTTP, and WebSocket fds.
//!   - `pumpReadable()` drains events (`Target.targetDestroyed`,
//!     `Target.detachedFromTarget`) and detects pipe EOF as a browser crash.
//!   - `sendJson()` loops on `poll(read_fd)` until the matching response `id`
//!     arrives, dispatching any interleaved events without dropping them.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const pwa = @import("../protocol/pwa.zig");
const cdp = @import("../protocol/cdp.zig");
const wrapper_mod = @import("../browser/wrapper.zig");

pub const OpenWindowResult = struct {
    target_id: []u8,
    session_id: []u8,
    used_pwa: bool,
};

pub const EventHandler = struct {
    ctx: *anyopaque,
    on_target_destroyed: *const fn (ctx: *anyopaque, target_id: []const u8) void,
    on_target_detached: *const fn (ctx: *anyopaque, session_id: []const u8, target_id: ?[]const u8) void,
    on_browser_disconnected: *const fn (ctx: *anyopaque) void,
    on_response: ?*const fn (ctx: *anyopaque, id: u32, raw_json: []const u8) void = null,
    on_target_attached: ?*const fn (
        ctx: *anyopaque,
        parent_session_id: ?[]const u8,
        child_session_id: []const u8,
        target_id: []const u8,
        target_type: []const u8,
    ) void = null,
    on_target_info: ?*const fn (
        ctx: *anyopaque,
        target_id: []const u8,
        target_type: []const u8,
        url: []const u8,
    ) void = null,
};

const RawEnvelope = struct {
    id: ?u32 = null,
    method: ?[]const u8 = null,
    params: ?std.json.Value = null,
    sessionId: ?[]const u8 = null,
};

pub const CdpHost = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    events: EventHandler,

    pid: platform.process.Pid = platform.process.no_pid,
    read_fd: platform.Handle = platform.invalid_handle,
    write_fd: platform.Handle = platform.invalid_handle,
    browser_path: ?[]u8 = null,
    alive: bool = false,
    shutting_down: bool = false,

    next_id: u32 = 1,
    read_buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, events: EventHandler) CdpHost {
        return .{
            .allocator = allocator,
            .io = io,
            .events = events,
        };
    }

    pub fn isAlive(self: *const CdpHost) bool {
        return self.alive and platform.handle.isValid(self.read_fd);
    }

    pub fn readFd(self: *const CdpHost) ?platform.Handle {
        if (!self.alive or !platform.handle.isValid(self.read_fd)) return null;
        return self.read_fd;
    }

    /// Spawn Chromium with `--remote-debugging-pipe` and attach without extra threads.
    pub fn start(
        self: *CdpHost,
        environ: *const std.process.Environ.Map,
        profile_dir: []const u8,
        browser_path_override: ?[]const u8,
        browser_wrapper: ?[]const []const u8,
        browser_args: ?[]const []const u8,
    ) !void {
        self.cleanupDead();
        try std.Io.Dir.cwd().createDirPath(self.io, profile_dir);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const browser_path = blk: {
            if (browser_path_override) |bp| break :blk try a.dupe(u8, bp);
            const found = try platform.findBrowser(a, self.io, .chrome, environ);
            if (found) |f| break :blk f.path;
            return error.BrowserNotFound;
        };

        if (self.browser_path) |old| self.allocator.free(old);
        self.browser_path = try self.allocator.dupe(u8, browser_path);

        const udir_arg = try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile_dir});
        var browser_argv: std.ArrayList([]const u8) = .empty;
        try browser_argv.appendSlice(a, &.{
            browser_path,
            "--remote-debugging-pipe",
            udir_arg,
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-features=OutdatedBuildDetector",
            "--enable-features=WindowControlsOverlay",
            "--enable-devtools-pwa-handler",
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
            "--no-startup-window",
        });
        if (browser_args) |extra| {
            try browser_argv.appendSlice(a, extra);
        }

        const spawn_argv = try wrapper_mod.prependArgv(a, browser_wrapper, browser_argv.items);
        if (browser_wrapper) |w| {
            if (w.len > 0) {
                const wrap_str = try wrapper_mod.formatArgv(a, w);
                log_mod.logger.info("Daemon spawning Chromium via wrapper {s}: {s} --user-data-dir={s}", .{ wrap_str, browser_path, profile_dir });
            } else {
                log_mod.logger.info("Daemon spawning Chromium: {s} --user-data-dir={s}", .{ browser_path, profile_dir });
            }
        } else {
            log_mod.logger.info("Daemon spawning Chromium: {s} --user-data-dir={s}", .{ browser_path, profile_dir });
        }
        const spawned = try platform.spawnBrowserWithPipes(a, spawn_argv);

        self.pid = spawned.pid;
        self.read_fd = spawned.read_fd;
        self.write_fd = spawned.write_fd;
        platform.handle.setNonBlocking(self.read_fd);
        self.shutting_down = false;
        self.alive = true;
        self.read_buf.clearRetainingCapacity();

        // Verify pipe handshake with Browser.getVersion.
        const ver = self.sendJson("Browser.getVersion", null, null, 10_000) catch |err| {
            log_mod.logger.err("Daemon Chromium CDP handshake failed: {any}", .{err});
            self.shutdown();
            return err;
        };
        self.allocator.free(ver);

        // Enable target discovery so Target.targetDestroyed / detachedFromTarget arrive.
        const disc = self.sendJson("Target.setDiscoverTargets", null, "{\"discover\":true}", 5_000) catch null;
        if (disc) |d| self.allocator.free(d);

        log_mod.logger.info("Daemon Chromium ready (pid={d})", .{self.pid});
    }

    fn closePipes(self: *CdpHost) void {
        platform.handle.close(self.read_fd);
        self.read_fd = platform.invalid_handle;
        platform.handle.close(self.write_fd);
        self.write_fd = platform.invalid_handle;
    }

    fn cleanupDead(self: *CdpHost) void {
        self.closePipes();
        if (self.pid != platform.process.no_pid) {
            platform.process.waitExit(self.pid);
            self.pid = platform.process.no_pid;
        }
        self.read_buf.clearRetainingCapacity();
    }

    fn markDisconnected(self: *CdpHost) void {
        if (!self.alive) return;
        self.alive = false;
        self.closePipes();
        if (!self.shutting_down) {
            log_mod.logger.warn("Daemon Chromium CDP pipe closed unexpectedly (browser crashed or exited)", .{});
            self.events.on_browser_disconnected(self.events.ctx);
        }
    }

    /// Read all currently available bytes from the CDP pipe and dispatch events.
    pub fn pumpReadable(self: *CdpHost) void {
        if (!self.alive or !platform.handle.isValid(self.read_fd)) return;

        var temp: [8192]u8 = undefined;
        while (true) {
            const n = platform.handle.read(self.read_fd, &temp) catch |err| {
                if (err == error.WouldBlock) break;
                self.markDisconnected();
                return;
            };
            if (n == 0) {
                self.markDisconnected();
                return;
            }
            self.read_buf.appendSlice(self.allocator, temp[0..@intCast(n)]) catch return;
        }

        while (std.mem.indexOfScalar(u8, self.read_buf.items, 0) != null) {
            _ = self.extractMessage(null);
        }
    }

    /// Pop the next complete null-delimited JSON message. If `match_id` is set
    /// and the message matches that id, returns an owned slice of the JSON;
    /// otherwise dispatches it as an event and returns null.
    fn extractMessage(self: *CdpHost, match_id: ?u32) ?[]u8 {
        const nul = std.mem.indexOfScalar(u8, self.read_buf.items, 0) orelse return null;
        const msg_len = nul;

        var matched: ?[]u8 = null;
        if (msg_len > 0) {
            const msg = self.read_buf.items[0..msg_len];
            if (self.processMessage(msg, match_id)) |owned| {
                matched = owned;
            }
        }

        const remaining = self.read_buf.items.len - (nul + 1);
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.read_buf.items[0..remaining], self.read_buf.items[nul + 1 ..]);
        }
        self.read_buf.items.len = remaining;
        return matched;
    }

    fn processMessage(self: *CdpHost, msg: []const u8, match_id: ?u32) ?[]u8 {
        const parsed = std.json.parseFromSlice(RawEnvelope, self.allocator, msg, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();

        if (parsed.value.id) |id| {
            if (match_id) |want| {
                if (id == want) {
                    return self.allocator.dupe(u8, msg) catch null;
                }
            }
            if (self.events.on_response) |cb| {
                cb(self.events.ctx, id, msg);
            }
            return null;
        }

        const method = parsed.value.method orelse return null;
        const params = parsed.value.params orelse return null;
        if (params != .object) return null;

        if (std.mem.eql(u8, method, "Target.targetDestroyed")) {
            if (params.object.get("targetId")) |tid_val| {
                if (tid_val == .string) {
                    self.events.on_target_destroyed(self.events.ctx, tid_val.string);
                }
            }
        } else if (std.mem.eql(u8, method, "Target.detachedFromTarget")) {
            const sid = if (params.object.get("sessionId")) |v| (if (v == .string) v.string else "") else "";
            const tid: ?[]const u8 = if (params.object.get("targetId")) |v| (if (v == .string) v.string else null) else null;
            if (sid.len > 0) {
                self.events.on_target_detached(self.events.ctx, sid, tid);
            }
        } else if (std.mem.eql(u8, method, "Target.attachedToTarget")) {
            if (self.events.on_target_attached) |cb| {
                const child_sid = if (params.object.get("sessionId")) |v| (if (v == .string) v.string else "") else "";
                const info = if (params.object.get("targetInfo")) |v| (if (v == .object) v.object else null) else null;
                const tid = if (info) |ti| (if (ti.get("targetId")) |v| (if (v == .string) v.string else "") else "") else "";
                const ttype = if (info) |ti| (if (ti.get("type")) |v| (if (v == .string) v.string else "") else "") else "";
                if (child_sid.len > 0 and tid.len > 0) {
                    cb(self.events.ctx, parsed.value.sessionId, child_sid, tid, ttype);
                }
            }
        } else if (std.mem.eql(u8, method, "Target.targetCreated") or std.mem.eql(u8, method, "Target.targetInfoChanged")) {
            if (self.events.on_target_info) |cb| {
                const info = if (params.object.get("targetInfo")) |v| (if (v == .object) v.object else null) else null;
                const tid = if (info) |ti| (if (ti.get("targetId")) |v| (if (v == .string) v.string else "") else "") else "";
                const ttype = if (info) |ti| (if (ti.get("type")) |v| (if (v == .string) v.string else "") else "") else "";
                const url = if (info) |ti| (if (ti.get("url")) |v| (if (v == .string) v.string else "") else "") else "";
                if (tid.len > 0) {
                    cb(self.events.ctx, tid, ttype, url);
                }
            }
        }
        return null;
    }

    /// Send a raw CDP command without blocking for the reply. Returns the CDP
    /// message `id` so the event loop can correlate the reply in `on_response`.
    pub fn sendAsync(
        self: *CdpHost,
        method: []const u8,
        session_id: ?[]const u8,
        params_json: ?[]const u8,
    ) !u32 {
        if (!self.alive or !platform.handle.isValid(self.write_fd) or !platform.handle.isValid(self.read_fd)) return error.BrowserNotRunning;

        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;

        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(self.allocator);
        try req_buf.print(self.allocator, "{{\"id\":{d},\"method\":{f}", .{ id, std.json.fmt(method, .{}) });
        if (session_id) |sid| {
            try req_buf.print(self.allocator, ",\"sessionId\":{f}", .{std.json.fmt(sid, .{})});
        }
        if (params_json) |pj| {
            try req_buf.print(self.allocator, ",\"params\":{s}", .{pj});
        }
        try req_buf.appendSlice(self.allocator, "}\x00");

        var off: usize = 0;
        while (off < req_buf.items.len) {
            const n = platform.handle.write(self.write_fd, req_buf.items[off..]) catch {
                self.markDisconnected();
                return error.ConnectionClosed;
            };
            if (n == 0) {
                self.markDisconnected();
                return error.ConnectionClosed;
            }
            off += @intCast(n);
        }
        return id;
    }

    pub fn sendAsyncTyped(
        self: *CdpHost,
        comptime P: type,
        method: []const u8,
        session_id: ?[]const u8,
        params: ?P,
    ) !u32 {
        const params_json: ?[]u8 = if (params) |p|
            try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(p, .{ .emit_null_optional_fields = false })})
        else
            null;
        defer if (params_json) |pj| self.allocator.free(pj);
        return self.sendAsync(method, session_id, params_json);
    }

    /// Send a raw CDP command and wait for its matching response synchronously.
    /// Safe ONLY for browser-scoped commands that never trigger HTTP requests back
    /// to this daemon (e.g. `Browser.getVersion` during startup). For window
    /// opening/navigation/PWA install, always use `sendAsync` so the event loop
    /// keeps serving HTTP and WebSocket traffic.
    pub fn sendJson(
        self: *CdpHost,
        method: []const u8,
        session_id: ?[]const u8,
        params_json: ?[]const u8,
        timeout_ms: u32,
    ) ![]u8 {
        const id = try self.sendAsync(method, session_id, params_json);

        const deadline = time_mod.milliTimestamp() + @as(i64, @intCast(timeout_ms));
        var temp: [8192]u8 = undefined;
        while (true) {
            // Check already-buffered messages first.
            while (std.mem.indexOfScalar(u8, self.read_buf.items, 0) != null) {
                if (self.extractMessage(id)) |resp| return resp;
            }

            const now = time_mod.milliTimestamp();
            if (now >= deadline) return error.Timeout;
            const wait_ms: i32 = @intCast(@min(@as(i64, 1000), deadline - now));

            var pfd = [_]platform.event.PollFd{platform.event.pollFd(self.read_fd, platform.event.POLL.IN)};
            const prc = platform.event.poll(&pfd, wait_ms) catch |err| {
                if (err == error.Interrupted) continue;
                self.markDisconnected();
                return error.ConnectionClosed;
            };
            if (prc == 0) continue;

            while (true) {
                const n = platform.handle.read(self.read_fd, &temp) catch |err| {
                    if (err == error.WouldBlock) break;
                    self.markDisconnected();
                    return error.ConnectionClosed;
                };
                if (n == 0) {
                    self.markDisconnected();
                    return error.ConnectionClosed;
                }
                try self.read_buf.appendSlice(self.allocator, temp[0..@intCast(n)]);
            }
        }
    }

    pub fn sendTyped(
        self: *CdpHost,
        comptime P: type,
        comptime R: type,
        method: []const u8,
        session_id: ?[]const u8,
        params: ?P,
        timeout_ms: u32,
    ) !std.json.Parsed(cdp.CdpResponse(R)) {
        const params_json: ?[]u8 = if (params) |p|
            try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(p, .{ .emit_null_optional_fields = false })})
        else
            null;
        defer if (params_json) |pj| self.allocator.free(pj);

        const raw = try self.sendJson(method, session_id, params_json, timeout_ms);
        defer self.allocator.free(raw);

        var parsed = try std.json.parseFromSlice(cdp.CdpResponse(R), self.allocator, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        if (parsed.value.@"error") |e| {
            log_mod.logger.warn("CDP error for {s}: code={?d} message={s}", .{ method, e.code, e.message orelse "unknown" });
            parsed.deinit();
            return error.CdpFailed;
        }
        return parsed;
    }

    /// Open a new window for `url` and inject `shim_source` BEFORE any page script runs.
    pub fn openWindow(
        self: *CdpHost,
        origin: []const u8,
        url: []const u8,
        shim_source: []const u8,
        use_pwa: bool,
    ) !OpenWindowResult {
        if (use_pwa) {
            if (self.openPwaWindow(origin, url, shim_source)) |res| {
                return res;
            } else |err| {
                log_mod.logger.warn("PWA.launch failed for {s}: {any} — falling back to Target.createTarget", .{ origin, err });
            }
        }
        return self.openStandardWindow(url, shim_source);
    }

    fn openStandardWindow(self: *CdpHost, url: []const u8, shim_source: []const u8) !OpenWindowResult {
        const CreateParams = struct {
            url: []const u8,
            newWindow: bool = true,
        };
        const CreateResult = struct {
            targetId: []const u8 = "",
        };

        const created = try self.sendTyped(CreateParams, CreateResult, "Target.createTarget", null, .{
            .url = "about:blank",
            .newWindow = true,
        }, 10_000);
        defer created.deinit();

        const tid_raw = if (created.value.result) |r| r.targetId else "";
        if (tid_raw.len == 0) return error.TargetNotFound;
        const target_id = try self.allocator.dupe(u8, tid_raw);
        errdefer self.allocator.free(target_id);

        const attach = try self.sendTyped(cdp.AttachToTargetParams, cdp.AttachToTargetResult, "Target.attachToTarget", null, .{
            .targetId = target_id,
            .flatten = true,
        }, 10_000);
        defer attach.deinit();

        const sid_raw = if (attach.value.result) |r| r.sessionId else "";
        if (sid_raw.len == 0) return error.TargetNotFound;
        const session_id = try self.allocator.dupe(u8, sid_raw);
        errdefer self.allocator.free(session_id);

        if (self.sendJson("Page.enable", session_id, null, 5_000)) |r| self.allocator.free(r) else |_| {}
        if (self.sendJson("Runtime.enable", session_id, null, 5_000)) |r| self.allocator.free(r) else |_| {}

        const add_script = try self.sendTyped(cdp.AddScriptParams, cdp.AddScriptResult, "Page.addScriptToEvaluateOnNewDocument", session_id, .{
            .source = shim_source,
        }, 10_000);
        add_script.deinit();

        const NavigateParams = struct { url: []const u8 };
        const nav = try self.sendTyped(NavigateParams, cdp.EmptyResult, "Page.navigate", session_id, .{
            .url = url,
        }, 10_000);
        nav.deinit();

        return .{
            .target_id = target_id,
            .session_id = session_id,
            .used_pwa = false,
        };
    }

    fn openPwaWindow(self: *CdpHost, origin: []const u8, url: []const u8, shim_source: []const u8) !OpenWindowResult {
        const manifest_id = try pwa.resolveManifestId(self.allocator, origin, "/");
        defer self.allocator.free(manifest_id);
        const install_url = try std.fmt.allocPrint(self.allocator, "{s}/", .{std.mem.trimEnd(u8, origin, "/")});
        defer self.allocator.free(install_url);

        var launched_tid = self.tryPwaLaunch(manifest_id, url) catch null;
        if (launched_tid == null) {
            const inst = try self.sendTyped(pwa.InstallParams, cdp.EmptyResult, "PWA.install", null, .{
                .manifestId = manifest_id,
                .installUrlOrBundleUrl = install_url,
            }, 15_000);
            inst.deinit();

            const cfg_resp = self.sendTyped(pwa.ChangeAppUserSettingsParams, cdp.EmptyResult, "PWA.changeAppUserSettings", null, .{
                .manifestId = manifest_id,
                .displayMode = .standalone,
            }, 10_000) catch null;
            if (cfg_resp) |r| r.deinit();

            launched_tid = try self.tryPwaLaunch(manifest_id, url);
        }

        const target_id = launched_tid.?;
        errdefer self.allocator.free(target_id);

        const attach = try self.sendTyped(cdp.AttachToTargetParams, cdp.AttachToTargetResult, "Target.attachToTarget", null, .{
            .targetId = target_id,
            .flatten = true,
        }, 10_000);
        defer attach.deinit();

        const sid_raw = if (attach.value.result) |r| r.sessionId else "";
        if (sid_raw.len == 0) return error.TargetNotFound;
        const session_id = try self.allocator.dupe(u8, sid_raw);
        errdefer self.allocator.free(session_id);

        if (self.sendJson("Page.enable", session_id, null, 5_000)) |r| self.allocator.free(r) else |_| {}
        if (self.sendJson("Runtime.enable", session_id, null, 5_000)) |r| self.allocator.free(r) else |_| {}

        const add_script = try self.sendTyped(cdp.AddScriptParams, cdp.AddScriptResult, "Page.addScriptToEvaluateOnNewDocument", session_id, .{
            .source = shim_source,
        }, 10_000);
        add_script.deinit();

        if (self.sendJson("Page.reload", session_id, null, 5_000)) |r| self.allocator.free(r) else |_| {}

        return .{
            .target_id = target_id,
            .session_id = session_id,
            .used_pwa = true,
        };
    }

    fn tryPwaLaunch(self: *CdpHost, manifest_id: []const u8, url: []const u8) ![]u8 {
        const resp = try self.sendTyped(pwa.LaunchParams, pwa.LaunchResult, "PWA.launch", null, .{
            .manifestId = manifest_id,
            .url = url,
        }, 10_000);
        defer resp.deinit();
        const tid = if (resp.value.result) |r| r.targetId else "";
        if (tid.len == 0) return error.TargetNotFound;
        return try self.allocator.dupe(u8, tid);
    }

    pub fn focusTarget(self: *CdpHost, target_id: []const u8) !void {
        const Params = struct { targetId: []const u8 };
        const resp = try self.sendTyped(Params, cdp.EmptyResult, "Target.activateTarget", null, .{
            .targetId = target_id,
        }, 5_000);
        resp.deinit();
    }

    pub fn closeTarget(self: *CdpHost, target_id: []const u8) void {
        const resp = self.sendTyped(cdp.CloseTargetParams, cdp.CloseTargetResult, "Target.closeTarget", null, .{
            .targetId = target_id,
        }, 5_000) catch return;
        resp.deinit();
    }

    pub fn shutdown(self: *CdpHost) void {
        self.shutting_down = true;
        if (self.alive) {
            if (self.sendJson("Browser.close", null, null, 2_000)) |r| {
                self.allocator.free(r);
            } else |_| {}
        }
        if (self.pid != platform.process.no_pid) {
            const proc = platform.process;
            var waited: usize = 0;
            while (waited < 30) : (waited += 1) {
                if (proc.hasExited(self.pid)) break;
                time_mod.sleepMs(50);
            }
            if (!proc.hasExited(self.pid)) {
                proc.terminate(self.pid);
                waited = 0;
                while (waited < 20) : (waited += 1) {
                    if (proc.hasExited(self.pid)) break;
                    time_mod.sleepMs(50);
                }
                if (!proc.hasExited(self.pid)) {
                    proc.forceKill(self.pid);
                }
            }
        }
        self.alive = false;
        self.cleanupDead();
    }

    pub fn deinit(self: *CdpHost) void {
        self.shutdown();
        if (self.browser_path) |bp| {
            self.allocator.free(bp);
            self.browser_path = null;
        }
        self.read_buf.deinit(self.allocator);
    }
};
