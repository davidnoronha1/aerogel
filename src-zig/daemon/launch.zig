//! `launch` requests: opening a window for an app, one CDP reply at a time.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const config_mod = @import("../config.zig");
const launch_args = @import("launch_args.zig");
const js_api = @import("../browser/js_api.zig");
const files_mod = @import("../files/grants.zig");
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const protocol = @import("protocol.zig");
const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;
const apps_mod = @import("hosted_app.zig");
const DaemonApp = apps_mod.DaemonApp;

// ---------------------------------------------------------------------------
// Pending launch state
// ---------------------------------------------------------------------------

pub const LaunchStage = enum {
    pwa_launch_try,
    pwa_install,
    pwa_set_display_mode,
    pwa_launch_retry,
    create_target,
    attach_target,
    pwa_auto_attach,
    add_script,
    navigate,
};

pub const PendingLaunch = struct {
    allocator: std.mem.Allocator,
    client_fd: platform.Handle,
    app_slug: []u8,
    app_id: []u8,
    origin: []u8,
    app_url: []u8,
    shim_source: []u8,
    instance_key: ?[]u8 = null,
    target_id: ?[]u8 = null,
    session_id: ?[]u8 = null,
    /// Parent session attached to the `"tab"` target returned by `PWA.launch`.
    /// Kept open while the auto-attached `"page"` child session is alive so
    /// Chromium does not detach the child.
    tab_session_id: ?[]u8 = null,
    /// File-grant scope allocated for this window (0 = no file arguments).
    /// Ownership transfers to the TargetEntry in `finishPendingLaunch()`; any
    /// other exit revokes the scope.
    grant_scope: u64 = 0,
    used_pwa: bool = false,
    standalone_display_mode: bool = true,
    /// Tracks whether the `Target.setAutoAttach` command reply has arrived
    /// (the `"page"` `Target.attachedToTarget` event may arrive before or after).
    auto_attach_replied: bool = false,
    stage: LaunchStage,
    pending_cdp_id: u32 = 0,
    deadline_ms: i64,

    /// A launch of `app` waiting on the browser, with no client or window yet.
    /// Takes over `shim_source` only if it succeeds.
    pub fn create(allocator: std.mem.Allocator, app: *const DaemonApp, app_url: []const u8, shim_source: []u8) !*PendingLaunch {
        const app_slug = try allocator.dupe(u8, app.slug);
        errdefer allocator.free(app_slug);
        const app_id = try allocator.dupe(u8, app.app_id);
        errdefer allocator.free(app_id);
        const origin = try allocator.dupe(u8, app.origin);
        errdefer allocator.free(origin);
        const url = try allocator.dupe(u8, app_url);
        errdefer allocator.free(url);

        const self = try allocator.create(PendingLaunch);
        self.* = .{
            .allocator = allocator,
            .client_fd = platform.invalid_handle,
            .app_slug = app_slug,
            .app_id = app_id,
            .origin = origin,
            .app_url = url,
            .shim_source = shim_source,
            .stage = .create_target,
            .deadline_ms = time_mod.milliTimestamp() + 15_000,
        };
        return self;
    }

    pub fn closeClient(self: *PendingLaunch) void {
        if (platform.handle.isValid(self.client_fd)) {
            platform.handle.close(self.client_fd);
            self.client_fd = platform.invalid_handle;
        }
    }

    pub fn deinit(self: *PendingLaunch) void {
        self.closeClient();
        self.allocator.free(self.app_slug);
        self.allocator.free(self.app_id);
        self.allocator.free(self.origin);
        self.allocator.free(self.app_url);
        self.allocator.free(self.shim_source);
        if (self.instance_key) |k| self.allocator.free(k);
        if (self.target_id) |t| self.allocator.free(t);
        if (self.session_id) |s| self.allocator.free(s);
        if (self.tab_session_id) |s| self.allocator.free(s);
        self.allocator.destroy(self);
    }
};

/// Append positional `argv` files when the app config opts in via
/// `"launch": { "grantArgFiles": "read" | "read_write" }`. Default is `none`.
/// Paths resolve against the launcher-provided `cwd`; the daemon probes and
/// re-opens them itself. Access is capped at the configured level, and
/// `read_write` falls back to read-only when the daemon cannot write the file.
pub fn appendConfiguredLaunchFiles(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(protocol.LaunchFile),
    argv: []const []const u8,
    cwd: ?[]const u8,
    max_access: config_mod.LaunchGrantArgFiles,
) !void {
    if (max_access == .none) return;
    for (argv) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        const candidate = if (std.fs.path.isAbsolute(arg))
            try allocator.dupe(u8, arg)
        else if (cwd) |c|
            try std.fs.path.resolve(allocator, &.{ c, arg })
        else
            continue;
        defer allocator.free(candidate);

        const probe = files_mod.probeLaunchPath(allocator, candidate) catch continue;
        var duplicate = false;
        for (entries.items) |existing| {
            if (std.mem.eql(u8, existing.path, probe.path)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            allocator.free(probe.path);
            continue;
        }
        const write = if (max_access == .read_write) probe.can_write else false;
        entries.append(allocator, .{
            .path = probe.path,
            .read = true,
            .write = write,
        }) catch {
            allocator.free(probe.path);
            return error.OutOfMemory;
        };
    }
}

// ---------------------------------------------------------------------------
// Failure and timeout
// ---------------------------------------------------------------------------

pub fn revokePendingScope(self: *Daemon, pl: *const PendingLaunch) void {
    if (pl.grant_scope == 0) return;
    if (self.apps_by_slug.get(pl.app_slug)) |app| {
        if (!app.unloading) _ = app.files.revokeScope(pl.grant_scope);
    }
}

pub fn failPendingLaunch(self: *Daemon, pl: *PendingLaunch, code: []const u8, msg: []const u8) void {
    self.revokePendingScope(pl);
    if (platform.handle.isValid(pl.client_fd)) {
        self.writeError(pl.client_fd, code, msg);
    }
    if (self.options.exit_on_last_window) self.had_window = true;
    pl.deinit();
}

pub fn failAllPendingLaunches(self: *Daemon, code: []const u8, msg: []const u8) void {
    if (self.pending_launches.items.len == 0) return;
    const batch = self.pending_launches.toOwnedSlice(self.allocator) catch return;
    defer self.allocator.free(batch);
    for (batch) |pl| self.failPendingLaunch(pl, code, msg);
}

pub fn sweepPendingLaunches(self: *Daemon) void {
    const now = time_mod.milliTimestamp();
    var i: usize = 0;
    while (i < self.pending_launches.items.len) {
        const pl = self.pending_launches.items[i];
        if (now >= pl.deadline_ms) {
            _ = self.pending_launches.swapRemove(i);
            self.failPendingLaunch(pl, "window_open_failed", "Timeout");
        } else {
            i += 1;
        }
    }
}

// ---------------------------------------------------------------------------
// CDP steps
// ---------------------------------------------------------------------------

pub fn onTargetAttached(
    ctx: *anyopaque,
    parent_session_id: ?[]const u8,
    child_session_id: []const u8,
    target_id: []const u8,
    target_type: []const u8,
) void {
    const self: *Daemon = @ptrCast(@alignCast(ctx));
    if (!std.mem.eql(u8, target_type, "page")) return;
    const parent_sid = parent_session_id orelse return;

    var idx_opt: ?usize = null;
    for (self.pending_launches.items, 0..) |pl, i| {
        if (pl.stage != .pwa_auto_attach) continue;
        const tab_sid = pl.tab_session_id orelse continue;
        if (!std.mem.eql(u8, tab_sid, parent_sid)) continue;
        if (pl.session_id != null) return;
        idx_opt = i;
        break;
    }
    const idx = idx_opt orelse return;
    const pl = self.pending_launches.items[idx];

    const owned_tid = self.allocator.dupe(u8, target_id) catch {
        _ = self.pending_launches.swapRemove(idx);
        self.failPendingLaunch(pl, "oom", "OutOfMemory");
        return;
    };
    const owned_sid = self.allocator.dupe(u8, child_session_id) catch {
        self.allocator.free(owned_tid);
        _ = self.pending_launches.swapRemove(idx);
        self.failPendingLaunch(pl, "oom", "OutOfMemory");
        return;
    };
    if (pl.target_id) |old| self.allocator.free(old);
    pl.target_id = owned_tid;
    pl.session_id = owned_sid;

    if (pl.auto_attach_replied) {
        _ = self.pending_launches.swapRemove(idx);
        self.sendPageSetupAndAddScript(pl);
    }
}

pub fn sendPageSetupAndAddScript(self: *Daemon, pl: *PendingLaunch) void {
    const cdp = @import("../protocol/cdp.zig");
    _ = self.cdp.sendAsync("Page.enable", pl.session_id, null) catch {};
    _ = self.cdp.sendAsync("Runtime.enable", pl.session_id, null) catch {};
    pl.stage = .add_script;
    pl.pending_cdp_id = self.cdp.sendAsyncTyped(cdp.AddScriptParams, "Page.addScriptToEvaluateOnNewDocument", pl.session_id, .{
        .source = pl.shim_source,
    }) catch |err| {
        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
        return;
    };
    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
}

pub fn sendCreateTarget(self: *Daemon, pl: *PendingLaunch) !void {
    const CreateParams = struct { url: []const u8, newWindow: bool = true };
    pl.stage = .create_target;
    pl.used_pwa = false;
    pl.standalone_display_mode = false;
    pl.pending_cdp_id = try self.cdp.sendAsyncTyped(CreateParams, "Target.createTarget", null, .{
        .url = "about:blank",
        .newWindow = true,
    });
}

pub fn sendAttachTarget(self: *Daemon, pl: *PendingLaunch, tid_raw: []const u8) !void {
    if (pl.target_id) |old| self.allocator.free(old);
    pl.target_id = try self.allocator.dupe(u8, tid_raw);
    pl.stage = .attach_target;
    pl.pending_cdp_id = try self.cdp.sendAsyncTyped(
        @import("../protocol/cdp.zig").AttachToTargetParams,
        "Target.attachToTarget",
        null,
        .{ .targetId = pl.target_id.?, .flatten = true },
    );
}

pub fn extractStringField(result_val: ?std.json.Value, key: []const u8) ?[]const u8 {
    const res = result_val orelse return null;
    if (res != .object) return null;
    const v = res.object.get(key) orelse return null;
    if (v != .string) return null;
    return v.string;
}

pub fn advancePendingLaunch(self: *Daemon, pl: *PendingLaunch, raw_json: []const u8) void {
    const cdp = @import("../protocol/cdp.zig");
    const pwa = @import("../protocol/pwa.zig");

    const GenericResp = struct {
        result: ?std.json.Value = null,
        @"error": ?cdp.CdpErrorDetail = null,
    };
    const parsed = std.json.parseFromSlice(GenericResp, self.allocator, raw_json, .{
        .ignore_unknown_fields = true,
    }) catch {
        self.failPendingLaunch(pl, "window_open_failed", "InvalidCdpResponse");
        return;
    };
    defer parsed.deinit();

    const has_err = (parsed.value.@"error" != null);
    if (has_err) {
        const err_msg = parsed.value.@"error".?.message orelse "unknown";
        log_mod.logger.warn("[daemon:{s}] CDP error in stage {s}: {s}", .{ pl.app_slug, @tagName(pl.stage), err_msg });
    }

    switch (pl.stage) {
        .pwa_launch_try => {
            const tid = if (!has_err) extractStringField(parsed.value.result, "targetId") else null;
            if (tid) |t| {
                if (t.len > 0) {
                    pl.used_pwa = true;
                    self.sendAttachTarget(pl, t) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                }
            }
            const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            defer self.allocator.free(manifest_id);
            const install_url = std.fmt.allocPrint(self.allocator, "{s}/", .{std.mem.trimEnd(u8, pl.origin, "/")}) catch {
                self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            defer self.allocator.free(install_url);
            pl.stage = .pwa_install;
            pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.InstallParams, "PWA.install", null, .{
                .manifestId = manifest_id,
                .installUrlOrBundleUrl = install_url,
            }) catch {
                self.sendCreateTarget(pl) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .pwa_install => {
            if (!has_err) {
                const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                defer self.allocator.free(manifest_id);
                pl.stage = .pwa_set_display_mode;
                pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.ChangeAppUserSettingsParams, "PWA.changeAppUserSettings", null, .{
                    .manifestId = manifest_id,
                    .displayMode = .standalone,
                }) catch {
                    pl.standalone_display_mode = false;
                    self.sendCreateTarget(pl) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            }
            self.sendCreateTarget(pl) catch |err| {
                self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                return;
            };
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .pwa_set_display_mode => {
            pl.standalone_display_mode = !has_err;
            if (has_err) {
                log_mod.logger.warn("[daemon:{s}] PWA.changeAppUserSettings(standalone) failed; window identity will not be reported", .{pl.app_slug});
            }
            const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch {
                self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            defer self.allocator.free(manifest_id);
            pl.stage = .pwa_launch_retry;
            pl.pending_cdp_id = self.cdp.sendAsyncTyped(pwa.LaunchParams, "PWA.launch", null, .{
                .manifestId = manifest_id,
                .url = pl.app_url,
            }) catch {
                self.sendCreateTarget(pl) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .pwa_launch_retry => {
            const tid = if (!has_err) extractStringField(parsed.value.result, "targetId") else null;
            if (tid) |t| {
                if (t.len > 0) {
                    pl.used_pwa = true;
                    self.sendAttachTarget(pl, t) catch |err| {
                        self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                        return;
                    };
                    self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                }
            }
            self.sendCreateTarget(pl) catch |err| {
                self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                return;
            };
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .create_target => {
            if (has_err) {
                self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "CdpFailed");
                return;
            }
            const tid = extractStringField(parsed.value.result, "targetId") orelse {
                self.failPendingLaunch(pl, "window_open_failed", "TargetNotFound");
                return;
            };
            if (tid.len == 0) {
                self.failPendingLaunch(pl, "window_open_failed", "TargetNotFound");
                return;
            }
            self.sendAttachTarget(pl, tid) catch |err| {
                self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                return;
            };
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .attach_target => {
            if (has_err) {
                self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AttachFailed");
                return;
            }
            const sid_raw = extractStringField(parsed.value.result, "sessionId") orelse {
                self.failPendingLaunch(pl, "window_open_failed", "SessionNotFound");
                return;
            };
            if (sid_raw.len == 0) {
                self.failPendingLaunch(pl, "window_open_failed", "SessionNotFound");
                return;
            }
            if (pl.used_pwa) {
                // PWA.launch returns a "tab" target, whose session has no Page domain.
                // Discard the tab target id and auto-attach its "page" child instead.
                if (pl.target_id) |tab_tid| {
                    self.allocator.free(tab_tid);
                    pl.target_id = null;
                }
                pl.tab_session_id = self.allocator.dupe(u8, sid_raw) catch {
                    self.failPendingLaunch(pl, "oom", "OutOfMemory");
                    return;
                };
                pl.auto_attach_replied = false;
                pl.stage = .pwa_auto_attach;
                const SetAutoAttachParams = struct {
                    autoAttach: bool = true,
                    waitForDebuggerOnStart: bool = false,
                    flatten: bool = true,
                };
                pl.pending_cdp_id = self.cdp.sendAsyncTyped(
                    SetAutoAttachParams,
                    "Target.setAutoAttach",
                    pl.tab_session_id,
                    .{},
                ) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
                self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            }
            pl.session_id = self.allocator.dupe(u8, sid_raw) catch {
                self.failPendingLaunch(pl, "oom", "OutOfMemory");
                return;
            };
            self.sendPageSetupAndAddScript(pl);
        },
        .pwa_auto_attach => {
            if (has_err) {
                self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AutoAttachFailed");
                return;
            }
            pl.auto_attach_replied = true;
            pl.pending_cdp_id = 0;
            if (pl.session_id != null and pl.target_id != null) {
                self.sendPageSetupAndAddScript(pl);
                return;
            }
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .add_script => {
            if (has_err) {
                self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "AddScriptFailed");
                return;
            }
            pl.stage = .navigate;
            if (pl.used_pwa) {
                pl.pending_cdp_id = self.cdp.sendAsync("Page.reload", pl.session_id, null) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
            } else {
                const NavParams = struct { url: []const u8 };
                pl.pending_cdp_id = self.cdp.sendAsyncTyped(NavParams, "Page.navigate", pl.session_id, .{
                    .url = pl.app_url,
                }) catch |err| {
                    self.failPendingLaunch(pl, "window_open_failed", @errorName(err));
                    return;
                };
            }
            self.pending_launches.append(self.allocator, pl) catch self.failPendingLaunch(pl, "oom", "OutOfMemory");
        },
        .navigate => {
            if (has_err) {
                self.failPendingLaunch(pl, "window_open_failed", parsed.value.@"error".?.message orelse "NavigateFailed");
                return;
            }
            self.finishPendingLaunch(pl);
        },
    }
}

// ---------------------------------------------------------------------------
// Completion
// ---------------------------------------------------------------------------

pub fn computeWindowIdentity(self: *Daemon, pl: *const PendingLaunch) ?[]u8 {
    if (!pl.used_pwa or !pl.standalone_display_mode) return null;
    const pwa = @import("../protocol/pwa.zig");
    const manifest_id = pwa.resolveManifestId(self.allocator, pl.origin, "/") catch return null;
    defer self.allocator.free(manifest_id);
    const app_id = pwa.appIdFromManifestId(manifest_id);
    if (!pwa.isAppInstalled(self.io, self.profile_dir, &app_id)) return null;
    return pwa.formatWindowIdentity(self.allocator, &app_id) catch null;
}

pub fn finishPendingLaunch(self: *Daemon, pl: *PendingLaunch) void {
    var grants_transferred = false;
    defer {
        if (!grants_transferred) self.revokePendingScope(pl);
        pl.deinit();
    }
    const tid = pl.target_id orelse {
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "MissingTargetId");
        return;
    };
    const sid = pl.session_id orelse {
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "MissingSessionId");
        return;
    };
    const app = self.apps_by_slug.get(pl.app_slug) orelse {
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "window_open_failed", "AppUnloaded");
        return;
    };

    const owned_tid = self.allocator.dupe(u8, tid) catch {
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
        return;
    };
    const owned_sid = self.allocator.dupe(u8, sid) catch {
        self.allocator.free(owned_tid);
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
        return;
    };
    const owned_ik: ?[]u8 = if (pl.instance_key) |k|
        (self.allocator.dupe(u8, k) catch null)
    else
        null;
    const owned_win_id: ?[]u8 = self.computeWindowIdentity(pl);
    var win_id_transferred = false;
    defer if (!win_id_transferred) {
        if (owned_win_id) |w| self.allocator.free(w);
    };
    const map_tid = self.allocator.dupe(u8, tid) catch {
        self.allocator.free(owned_tid);
        self.allocator.free(owned_sid);
        if (owned_ik) |k| self.allocator.free(k);
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
        return;
    };
    const map_slug = self.allocator.dupe(u8, app.slug) catch {
        self.allocator.free(map_tid);
        self.allocator.free(owned_tid);
        self.allocator.free(owned_sid);
        if (owned_ik) |k| self.allocator.free(k);
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
        return;
    };

    app.targets.append(self.allocator, .{
        .target_id = owned_tid,
        .session_id = owned_sid,
        .instance_key = owned_ik,
        .window_identity = owned_win_id,
        .grant_scope = pl.grant_scope,
    }) catch {
        self.allocator.free(map_tid);
        self.allocator.free(map_slug);
        self.allocator.free(owned_tid);
        self.allocator.free(owned_sid);
        if (owned_ik) |k| self.allocator.free(k);
        if (platform.handle.isValid(pl.client_fd)) self.writeError(pl.client_fd, "oom", "OutOfMemory");
        return;
    };
    win_id_transferred = true;
    grants_transferred = true;
    self.target_to_slug.put(map_tid, map_slug) catch {};
    self.idle_timer.onWindowOpened();
    self.had_window = true;

    log_mod.logger.info("[daemon:{s}] Opened window targetId={s} pwa={} origin={s} windowIdentity={s}", .{
        app.slug, tid, pl.used_pwa, app.origin, owned_win_id orelse "(none)",
    });

    if (platform.handle.isValid(pl.client_fd)) {
        self.writeJson(pl.client_fd, protocol.LaunchResponse{
            .appId = pl.app_id,
            .origin = pl.origin,
            .url = pl.app_url,
            .targetId = tid,
            .reused = false,
            .windowIdentity = owned_win_id,
        });
    }
}

// ---------------------------------------------------------------------------
// Entry points
// ---------------------------------------------------------------------------

/// Returns `true` if ownership of `fd` was transferred to an async `PendingLaunch`.
pub fn handleLaunch(self: *Daemon, fd: platform.Handle, req: *const protocol.Request) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const abs_cfg = self.resolveConfigPathFromRequest(req, a) catch |err| {
        self.writeError(fd, "config_error", @errorName(err));
        return false;
    };

    const app = self.getOrLoadApp(abs_cfg, req.variant, req.appDir) catch |err| {
        self.writeError(fd, "app_load_failed", @errorName(err));
        return false;
    };

    self.ensureBrowserAlive() catch |err| {
        self.writeError(fd, "browser_start_failed", @errorName(err));
        return false;
    };

    const launch_id = self.next_launch_id;
    self.next_launch_id += 1;

    const argv_slice: []const []const u8 = req.argv orelse &.{};

    var reuse_tid: ?[]const u8 = null;
    var reuse_idx: ?usize = null;
    if (app.config.singleInstance or (req.instanceKey != null and req.instanceKey.?.len > 0)) {
        for (app.targets.items, 0..) |t, i| {
            if (req.instanceKey) |ik| {
                if (ik.len > 0) {
                    if (t.instance_key) |tk| {
                        if (std.mem.eql(u8, tk, ik)) {
                            reuse_tid = t.target_id;
                            reuse_idx = i;
                            break;
                        }
                    }
                    continue;
                }
            }
            if (app.config.singleInstance) {
                reuse_tid = t.target_id;
                reuse_idx = i;
                break;
            }
        }
    }

    // Build the explicit grant list for this launch. Bare `argv` entries are
    // only considered when the app config explicitly opts in.
    var launch_file_entries: std.ArrayList(protocol.LaunchFile) = .empty;
    if (req.files) |files| {
        launch_file_entries.appendSlice(a, files) catch {
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
    }
    appendConfiguredLaunchFiles(
        a,
        &launch_file_entries,
        argv_slice,
        req.cwd,
        app.config.launch.grantArgFiles,
    ) catch |err| {
        log_mod.logger.warn("[daemon:{s}] Failed to enumerate config launch files: {any}", .{ app.slug, err });
    };

    // Launcher-granted file arguments live in a scope owned by the target
    // window (revoked when it closes or is reused for another launch).
    const has_launch_files = launch_file_entries.items.len > 0;
    const grant_scope: u64 = if (has_launch_files) self.next_grant_scope else 0;
    if (has_launch_files) self.next_grant_scope += 1;
    if (reuse_idx) |idx| {
        const target = &app.targets.items[idx];
        if (target.grant_scope != 0) _ = app.files.revokeScope(target.grant_scope);
        target.grant_scope = grant_scope;
    }
    // For a new window, ownership of the scope transfers to the PendingLaunch
    // and then to the TargetEntry. Any earlier exit revokes it here.
    var scope_owned = false;
    defer if (!scope_owned and grant_scope != 0 and reuse_idx == null) {
        _ = app.files.revokeScope(grant_scope);
    };

    const granted_files = launch_args.grantFiles(a, app.slug, app.files, launch_file_entries.items, grant_scope);

    const launch_payload = launch_args.LaunchPayload{
        .launchId = launch_id,
        .argv = argv_slice,
        .cwd = req.cwd,
        .env = req.env,
        .reused = reuse_tid != null,
        .instanceKey = req.instanceKey,
        .files = if (granted_files.len > 0) granted_files else null,
    };
    const launch_json = std.fmt.allocPrint(a, "{f}", .{
        std.json.fmt(launch_payload, .{ .emit_null_optional_fields = false }),
    }) catch |err| {
        self.writeError(fd, "encode_error", @errorName(err));
        return false;
    };

    const app_url = std.fmt.allocPrint(a, "{s}/", .{app.origin}) catch |err| {
        self.writeError(fd, "alloc_error", @errorName(err));
        return false;
    };

    if (reuse_tid) |tid| {
        scope_owned = true;
        const tid_copy = a.dupe(u8, tid) catch {
            self.writeError(fd, "oom", "OutOfMemory");
            return false;
        };
        const FocusParams = struct { targetId: []const u8 };
        _ = self.cdp.sendAsyncTyped(FocusParams, "Target.activateTarget", null, .{ .targetId = tid_copy }) catch |err| {
            log_mod.logger.warn("[daemon:{s}] focusTarget failed: {any}", .{ app.slug, err });
        };
        app.bridge.enqueueMessage("launch", launch_json);
        self.flushBridgeQueues();
        self.writeJson(fd, protocol.LaunchResponse{
            .appId = app.app_id,
            .origin = app.origin,
            .url = app_url,
            .targetId = tid_copy,
            .reused = true,
            .windowIdentity = if (reuse_idx) |idx| app.targets.items[idx].window_identity else null,
        });
        return false;
    }

    const shim_source = js_api.buildJSApiSourceWithLaunch(
        self.allocator,
        app.ws_url,
        app.origin,
        &app.bridge.secret,
        launch_json,
    ) catch |err| {
        self.writeError(fd, "shim_error", @errorName(err));
        return false;
    };

    if (startPendingLaunch(self, a, app, app_url, shim_source, req.instanceKey, grant_scope, fd)) |err| {
        self.writeError(fd, err.code, err.msg);
        return false;
    }
    scope_owned = true;
    return true;
}

const StartLaunchErr = struct { code: []const u8, msg: []const u8 };

/// Open a window (PWA or standard) for an already-attached app without a
/// control-socket client (used by `App` in single-app mode).
pub fn launchAttachedApp(self: *Daemon, app: *DaemonApp) !void {
    try self.ensureBrowserAlive();

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app_url = try std.fmt.allocPrint(a, "{s}/", .{app.origin});
    const shim_source = try js_api.buildJSApiSourceWithLaunch(
        self.allocator,
        app.ws_url,
        app.origin,
        &app.bridge.secret,
        app.bridge.launch_args_json,
    );
    if (startPendingLaunch(self, a, app, app_url, shim_source, null, 0, platform.invalid_handle) != null) {
        return error.WindowOpenFailed;
    }
}

fn startPendingLaunch(
    self: *Daemon,
    a: std.mem.Allocator,
    app: *DaemonApp,
    app_url: []const u8,
    shim_source: []u8,
    instance_key: ?[]const u8,
    grant_scope: u64,
    fd: platform.Handle,
) ?StartLaunchErr {
    const pl = PendingLaunch.create(self.allocator, app, app_url, shim_source) catch {
        self.allocator.free(shim_source);
        return .{ .code = "oom", .msg = "OutOfMemory" };
    };
    // Until the launch is queued, `fd` stays the caller's: `pl` does not have it.
    var queued = false;
    defer if (!queued) pl.deinit();

    if (instance_key) |ik| {
        if (ik.len > 0) pl.instance_key = self.allocator.dupe(u8, ik) catch null;
    }
    pl.grant_scope = grant_scope;
    if (app.config.pwa) pl.stage = .pwa_launch_try;

    const CreateParams = struct { url: []const u8, newWindow: bool = true };
    const send_res = blk: {
        if (app.config.pwa) {
            const pwa = @import("../protocol/pwa.zig");
            if (pwa.resolveManifestId(a, app.origin, "/")) |manifest_id| {
                break :blk self.cdp.sendAsyncTyped(pwa.LaunchParams, "PWA.launch", null, .{
                    .manifestId = manifest_id,
                    .url = app_url,
                });
            } else |_| {
                pl.stage = .create_target;
            }
        }
        break :blk self.cdp.sendAsyncTyped(CreateParams, "Target.createTarget", null, .{
            .url = "about:blank",
            .newWindow = true,
        });
    };

    pl.pending_cdp_id = send_res catch |err| {
        return .{ .code = "window_open_failed", .msg = @errorName(err) };
    };
    self.pending_launches.append(self.allocator, pl) catch {
        return .{ .code = "oom", .msg = "OutOfMemory" };
    };
    pl.client_fd = fd;
    queued = true;
    return null;
}
