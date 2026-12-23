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
const browser_flags = @import("../browser/flags.zig");
const platform = @import("../platform/platform.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const wrapper_mod = @import("../browser/wrapper.zig");
const cdp = @import("../protocol/cdp.zig");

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
    params: ?EventParams = null,
    sessionId: ?[]const u8 = null,
};

/// The parameters of the `Target.*` events the daemon reads.
const EventParams = struct {
    targetId: ?[]const u8 = null,
    sessionId: []const u8 = "",
    targetInfo: cdp.TargetInfo = .{},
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
        return if (self.isAlive()) self.read_fd else null;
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
            break :blk try platform.browser.findBrowser(a, self.io, environ) orelse return error.BrowserNotFound;
        };

        if (self.browser_path) |old| self.allocator.free(old);
        self.browser_path = try self.allocator.dupe(u8, browser_path);

        const udir_arg = try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile_dir});
        var browser_argv: std.ArrayList([]const u8) = .empty;
        try browser_argv.appendSlice(a, &.{
            browser_path,
            "--remote-debugging-pipe",
            udir_arg,
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
            "--no-startup-window",
        });
        try browser_argv.appendSlice(a, &browser_flags.app_windows);
        if (browser_args) |extra| {
            try browser_argv.appendSlice(a, extra);
        }

        const spawn_argv = try std.mem.concat(a, []const u8, &.{ browser_wrapper orelse &.{}, browser_argv.items });
        const wrapper = browser_wrapper orelse &.{};
        if (wrapper.len > 0) {
            const wrap_str = try wrapper_mod.formatArgv(a, wrapper);
            log_mod.logger.info("Daemon spawning Chromium via wrapper {s}: {s} --user-data-dir={s}", .{ wrap_str, browser_path, profile_dir });
        } else {
            log_mod.logger.info("Daemon spawning Chromium: {s} --user-data-dir={s}", .{ browser_path, profile_dir });
        }
        const spawned = try platform.process.spawnBrowserWithPipes(a, spawn_argv);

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

    /// Append everything the pipe has ready to `read_buf`.
    fn drain(self: *CdpHost) error{ ConnectionClosed, OutOfMemory }!void {
        var temp: [8192]u8 = undefined;
        while (true) {
            const n = platform.handle.read(self.read_fd, &temp) catch |err| {
                if (err == error.WouldBlock) return;
                return error.ConnectionClosed;
            };
            if (n == 0) return error.ConnectionClosed;
            try self.read_buf.appendSlice(self.allocator, temp[0..@intCast(n)]);
        }
    }

    /// Read all currently available bytes from the CDP pipe and dispatch events.
    pub fn pumpReadable(self: *CdpHost) void {
        if (!self.isAlive()) return;
        self.drain() catch |err| {
            if (err == error.ConnectionClosed) self.markDisconnected();
            return;
        };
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
        if (std.mem.eql(u8, method, "Target.targetDestroyed")) {
            if (params.targetId) |tid| self.events.on_target_destroyed(self.events.ctx, tid);
        } else if (std.mem.eql(u8, method, "Target.detachedFromTarget")) {
            if (params.sessionId.len > 0) {
                self.events.on_target_detached(self.events.ctx, params.sessionId, params.targetId);
            }
        } else if (std.mem.eql(u8, method, "Target.attachedToTarget")) {
            if (self.events.on_target_attached) |cb| {
                const info = params.targetInfo;
                if (params.sessionId.len > 0 and info.targetId.len > 0) {
                    cb(self.events.ctx, parsed.value.sessionId, params.sessionId, info.targetId, info.type);
                }
            }
        } else if (std.mem.eql(u8, method, "Target.targetCreated") or std.mem.eql(u8, method, "Target.targetInfoChanged")) {
            if (self.events.on_target_info) |cb| {
                const info = params.targetInfo;
                if (info.targetId.len > 0) cb(self.events.ctx, info.targetId, info.type, info.url);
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

        platform.handle.writeAll(self.write_fd, req_buf.items) catch {
            self.markDisconnected();
            return error.ConnectionClosed;
        };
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

    /// Ask the browser to close a target, without waiting for the reply.
    pub fn closeTarget(self: *CdpHost, target_id: []const u8) !void {
        _ = try self.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{ .targetId = target_id });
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

            self.drain() catch |err| {
                if (err == error.ConnectionClosed) self.markDisconnected();
                return err;
            };
        }
    }

    /// Whether `pid` exits within `tries` waits of 50 ms.
    fn waitExited(pid: platform.process.Pid, tries: usize) bool {
        for (0..tries) |_| {
            if (platform.process.hasExited(pid)) return true;
            time_mod.sleepMs(50);
        }
        return platform.process.hasExited(pid);
    }

    pub fn shutdown(self: *CdpHost) void {
        self.shutting_down = true;
        if (self.alive) {
            if (self.sendJson("Browser.close", null, null, 2_000)) |r| {
                self.allocator.free(r);
            } else |_| {}
        }
        if (self.pid != platform.process.no_pid and !waitExited(self.pid, 30)) {
            platform.process.terminate(self.pid);
            if (!waitExited(self.pid, 20)) platform.process.forceKill(self.pid);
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
