//! `window` requests: windows on outside URLs that the daemon only watches.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const window_url = @import("window_url.zig");
const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;

pub const PendingWindowStage = enum {
    get_targets,
    waiting_target,
};

pub const PendingWindow = struct {
    allocator: std.mem.Allocator,
    client_fd: platform.Handle,
    client_disconnected: bool = false,
    url: []u8,
    existing_targets: std.StringHashMap(void),
    stage: PendingWindowStage = .get_targets,
    pending_cdp_id: u32 = 0,
    deadline_ms: i64,

    pub fn closeClient(self: *PendingWindow) void {
        if (platform.handle.isValid(self.client_fd)) {
            platform.handle.close(self.client_fd);
            self.client_fd = platform.invalid_handle;
        }
    }

    pub fn deinit(self: *PendingWindow) void {
        self.closeClient();
        var it = self.existing_targets.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.existing_targets.deinit();
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }
};

pub const ExternalWindow = struct {
    target_id: []u8,
    fd: platform.Handle,
};

pub fn writeBestEffort(fd: platform.Handle, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = platform.handle.write(fd, bytes[off..]) catch return false;
        if (n == 0) return false;
        off += n;
    }
    return true;
}

pub fn sendClosedAndClose(fd: platform.Handle) void {
    if (!platform.handle.isValid(fd)) return;
    _ = writeBestEffort(fd, "{\"event\":\"closed\"}\n");
    platform.handle.close(fd);
}

pub fn findExternalWindowIndex(self: *const Daemon, target_id: []const u8) ?usize {
    for (self.external_windows.items, 0..) |ew, i| {
        if (std.mem.eql(u8, ew.target_id, target_id)) return i;
    }
    return null;
}

pub fn closeExternalWindowByIndex(self: *Daemon, idx: usize, notify_client: bool) void {
    const now = time_mod.milliTimestamp();
    const ew = self.external_windows.swapRemove(idx);
    defer self.allocator.free(ew.target_id);
    self.idle_timer.onWindowClosed(now);
    if (notify_client) {
        sendClosedAndClose(ew.fd);
    } else if (platform.handle.isValid(ew.fd)) {
        platform.handle.close(ew.fd);
    }
    log_mod.logger.info("[daemon] External window closed targetId={s} ({d} total)", .{
        ew.target_id, self.idle_timer.active_windows,
    });
}

pub fn closeAllExternalWindows(self: *Daemon) void {
    while (self.external_windows.items.len > 0) {
        self.closeExternalWindowByIndex(self.external_windows.items.len - 1, true);
    }
}

pub fn failPendingWindow(self: *Daemon, pw: *PendingWindow, code: []const u8, msg: []const u8) void {
    if (!pw.client_disconnected and platform.handle.isValid(pw.client_fd)) {
        self.writeError(pw.client_fd, code, msg);
    }
    pw.deinit();
}

pub fn failAllPendingWindows(self: *Daemon, code: []const u8, msg: []const u8) void {
    if (self.pending_windows.items.len == 0) return;
    const batch = self.pending_windows.toOwnedSlice(self.allocator) catch return;
    defer self.allocator.free(batch);
    for (batch) |pw| self.failPendingWindow(pw, code, msg);
}

pub fn sweepPendingWindows(self: *Daemon) void {
    const now = time_mod.milliTimestamp();
    var i: usize = 0;
    while (i < self.pending_windows.items.len) {
        const pw = self.pending_windows.items[i];
        if (now >= pw.deadline_ms) {
            _ = self.pending_windows.swapRemove(i);
            self.failPendingWindow(pw, "window_open_failed", "Timeout");
        } else {
            i += 1;
        }
    }
}

pub fn isClientDisconnected(fd: platform.Handle, rev: i16) bool {
    const POLL = platform.event.POLL;
    if ((rev & (POLL.ERR | POLL.HUP | POLL.NVAL)) != 0) return true;
    if ((rev & POLL.IN) != 0) {
        var buf: [256]u8 = undefined;
        while (true) {
            const n = platform.handle.read(fd, &buf) catch |err| {
                if (err == error.WouldBlock) return false;
                return true;
            };
            if (n == 0) return true;
        }
    }
    return false;
}

pub fn processPendingWindowPolls(
    self: *Daemon,
    pollfds: []const platform.event.PollFd,
    start: usize,
    count: usize,
) void {
    var i: usize = 0;
    while (i < count and start + i < pollfds.len and i < self.pending_windows.items.len) : (i += 1) {
        const pw = self.pending_windows.items[i];
        if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) continue;
        const rev = pollfds[start + i].revents;
        if (rev == 0) continue;
        if (isClientDisconnected(pw.client_fd, rev)) {
            pw.client_disconnected = true;
            pw.closeClient();
        }
    }
}

pub fn processExternalWindowPolls(
    self: *Daemon,
    pollfds: []const platform.event.PollFd,
    start: usize,
    count: usize,
) void {
    const cdp = @import("../protocol/cdp.zig");
    var to_close: std.ArrayList(usize) = .empty;
    defer to_close.deinit(self.allocator);

    var i: usize = 0;
    while (i < count and start + i < pollfds.len and i < self.external_windows.items.len) : (i += 1) {
        const rev = pollfds[start + i].revents;
        if (rev == 0) continue;
        if (isClientDisconnected(self.external_windows.items[i].fd, rev)) {
            to_close.append(self.allocator, i) catch {};
        }
    }

    // Remove in descending index order so swapRemove never invalidates earlier indices.
    var j = to_close.items.len;
    while (j > 0) {
        j -= 1;
        const idx = to_close.items[j];
        if (idx >= self.external_windows.items.len) continue;
        const tid = self.external_windows.items[idx].target_id;
        if (self.cdp.isAlive()) {
            _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                .targetId = tid,
            }) catch {};
        }
        self.closeExternalWindowByIndex(idx, false);
    }
}

pub fn onTargetInfo(
    ctx: *anyopaque,
    target_id: []const u8,
    target_type: []const u8,
    url: []const u8,
) void {
    const self: *Daemon = @ptrCast(@alignCast(ctx));
    if (!std.mem.eql(u8, target_type, "page")) return;
    if (target_id.len == 0 or url.len == 0) return;
    if (self.target_to_slug.contains(target_id)) return;
    if (self.findExternalWindowIndex(target_id) != null) return;

    var idx_opt: ?usize = null;
    for (self.pending_windows.items, 0..) |pw, i| {
        if (pw.stage != .waiting_target) continue;
        if (pw.existing_targets.contains(target_id)) continue;
        if (window_url.windowUrlMatches(pw.url, url)) {
            idx_opt = i;
            break;
        }
    }
    const idx = idx_opt orelse return;
    const pw = self.pending_windows.swapRemove(idx);
    defer pw.deinit();

    if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) {
        const cdp = @import("../protocol/cdp.zig");
        if (self.cdp.isAlive()) {
            _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                .targetId = target_id,
            }) catch {};
        }
        return;
    }

    const owned_tid = self.allocator.dupe(u8, target_id) catch {
        self.writeError(pw.client_fd, "oom", "OutOfMemory");
        return;
    };

    const reply = protocol.encodeLine(self.allocator, protocol.WindowResponse{
        .targetId = owned_tid,
    }) catch {
        self.allocator.free(owned_tid);
        self.writeError(pw.client_fd, "oom", "OutOfMemory");
        return;
    };
    defer self.allocator.free(reply);

    if (!writeBestEffort(pw.client_fd, reply)) {
        const cdp = @import("../protocol/cdp.zig");
        if (self.cdp.isAlive()) {
            _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                .targetId = owned_tid,
            }) catch {};
        }
        self.allocator.free(owned_tid);
        return;
    }

    const fd = pw.client_fd;
    pw.client_fd = platform.invalid_handle;
    self.external_windows.append(self.allocator, .{
        .target_id = owned_tid,
        .fd = fd,
    }) catch {
        const cdp = @import("../protocol/cdp.zig");
        if (self.cdp.isAlive()) {
            _ = self.cdp.sendAsyncTyped(cdp.CloseTargetParams, "Target.closeTarget", null, .{
                .targetId = owned_tid,
            }) catch {};
        }
        platform.handle.close(fd);
        self.allocator.free(owned_tid);
        return;
    };
    self.idle_timer.onWindowOpened();
    log_mod.logger.info("[daemon] Opened external app window targetId={s} url={s} ({d} total)", .{
        owned_tid, pw.url, self.idle_timer.active_windows,
    });
}

pub fn advancePendingWindow(self: *Daemon, pw: *PendingWindow, raw_json: []const u8) void {
    if (pw.stage != .get_targets) return;
    const cdp = @import("../protocol/cdp.zig");
    const Parsed = struct {
        result: ?cdp.GetTargetsResult = null,
        @"error": ?cdp.CdpErrorDetail = null,
    };
    const parsed = std.json.parseFromSlice(Parsed, self.allocator, raw_json, .{
        .ignore_unknown_fields = true,
    }) catch {
        self.failPendingWindow(pw, "window_open_failed", "InvalidCdpResponse");
        return;
    };
    defer parsed.deinit();

    if (parsed.value.@"error") |e| {
        self.failPendingWindow(pw, "window_open_failed", e.message orelse "GetTargetsFailed");
        return;
    }

    if (parsed.value.result) |res| {
        for (res.targetInfos) |ti| {
            if (ti.targetId.len == 0) continue;
            const key = self.allocator.dupe(u8, ti.targetId) catch {
                self.failPendingWindow(pw, "oom", "OutOfMemory");
                return;
            };
            const gop = pw.existing_targets.getOrPut(key) catch {
                self.allocator.free(key);
                self.failPendingWindow(pw, "oom", "OutOfMemory");
                return;
            };
            if (gop.found_existing) self.allocator.free(key);
        }
    }

    if (pw.client_disconnected or !platform.handle.isValid(pw.client_fd)) {
        pw.deinit();
        return;
    }

    const browser_path = self.cdp.browser_path orelse {
        self.failPendingWindow(pw, "browser_not_running", "Browser path unavailable");
        return;
    };

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const udir_arg = std.fmt.allocPrint(a, "--user-data-dir={s}", .{self.profile_dir}) catch {
        self.failPendingWindow(pw, "oom", "OutOfMemory");
        return;
    };
    const app_arg = std.fmt.allocPrint(a, "--app={s}", .{pw.url}) catch {
        self.failPendingWindow(pw, "oom", "OutOfMemory");
        return;
    };
    // Spawn the browser directly (NOT through the wrapper) so it hands the
    // URL off to the already-running daemon browser and exits.
    const argv = [_][]const u8{ browser_path, udir_arg, app_arg };
    log_mod.logger.info("[daemon] Opening external app window: {s} --user-data-dir={s} --app={s}", .{
        browser_path, self.profile_dir, pw.url,
    });
    const log_path = if (self.paths) |*p| p.log else "/dev/null";
    const pid = platform.process.spawnBackground(a, browser_path, &argv, log_path) catch |err| {
        self.failPendingWindow(pw, "window_open_failed", @errorName(err));
        return;
    };
    self.helper_pids.append(self.allocator, pid) catch {};

    pw.stage = .waiting_target;
    pw.pending_cdp_id = 0;
    self.pending_windows.append(self.allocator, pw) catch {
        self.failPendingWindow(pw, "oom", "OutOfMemory");
        return;
    };
}

pub fn handleWindow(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) bool {
    const url = req.url orelse {
        self.writeError(fd, "bad_request", "MissingUrl");
        return false;
    };
    window_url.validateWindowUrl(url, self.http_port) catch |err| {
        const msg: []const u8 = switch (err) {
            error.ForbiddenDaemonPort => "Window URL must not target the daemon's own port",
            error.UnsupportedScheme => "Window URL must use the http scheme",
            error.ForbiddenHost => "Window URL host must be localhost, 127.0.0.1, or *.localhost",
            else => @errorName(err),
        };
        self.writeError(fd, "invalid_url", msg);
        return false;
    };

    self.ensureBrowserAlive() catch |err| {
        self.writeError(fd, "browser_start_failed", @errorName(err));
        return false;
    };

    platform.handle.setNonBlocking(fd);

    const url_owned = self.allocator.dupe(u8, url) catch {
        self.writeError(fd, "oom", "OutOfMemory");
        return false;
    };
    const pw = self.allocator.create(PendingWindow) catch {
        self.allocator.free(url_owned);
        self.writeError(fd, "oom", "OutOfMemory");
        return false;
    };
    pw.* = .{
        .allocator = self.allocator,
        .client_fd = fd,
        .url = url_owned,
        .existing_targets = std.StringHashMap(void).init(self.allocator),
        .stage = .get_targets,
        .deadline_ms = time_mod.milliTimestamp() + 15_000,
    };

    const cdp_id = self.cdp.sendAsync("Target.getTargets", null, null) catch |err| {
        pw.client_fd = platform.invalid_handle;
        pw.deinit();
        self.writeError(fd, "window_open_failed", @errorName(err));
        return false;
    };
    pw.pending_cdp_id = cdp_id;
    self.pending_windows.append(self.allocator, pw) catch {
        pw.client_fd = platform.invalid_handle;
        pw.deinit();
        self.writeError(fd, "oom", "OutOfMemory");
        return false;
    };
    return true;
}
