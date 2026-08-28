const std = @import("std");
const ws_mod = @import("../net/websocket.zig");
const raw_http = @import("../net/raw_http.zig");
const WebSocket = ws_mod.WebSocket;
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");

pub const CdpError = error{
    CdpFailed,
    ConnectionClosed,
    HandshakeFailed,
    Timeout,
    TargetNotFound,
    InvalidResponse,
};

pub const VersionResponse = struct {
    webSocketDebuggerUrl: ?[]const u8 = null,
};

pub fn CdpRequest(comptime P: type) type {
    return struct {
        id: u32,
        method: []const u8,
        sessionId: ?[]const u8 = null,
        params: ?P = null,
    };
}

pub const CdpErrorDetail = struct {
    code: ?i64 = null,
    message: ?[]const u8 = null,
};

pub fn CdpResponse(comptime R: type) type {
    return struct {
        id: ?u32 = null,
        result: ?R = null,
        @"error": ?CdpErrorDetail = null,
    };
}

pub const TargetInfo = struct {
    targetId: []const u8 = "",
    @"type": []const u8 = "",
    url: []const u8 = "",
    title: []const u8 = "",
};

pub const GetTargetsResult = struct {
    targetInfos: []TargetInfo = &[_]TargetInfo{},
};

pub const AttachToTargetParams = struct {
    targetId: []const u8,
    flatten: bool = true,
};

pub const AttachToTargetResult = struct {
    sessionId: []const u8 = "",
};

pub const AddScriptParams = struct {
    source: []const u8,
    worldName: ?[]const u8 = null,
    runImmediately: bool = true,
};

pub const AddScriptResult = struct {
    identifier: []const u8 = "",
};

pub const EmptyParams = struct {};
pub const EmptyResult = struct {};

pub const CdpSession = struct {
    allocator: std.mem.Allocator,
    ws: WebSocket,
    next_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !CdpSession {
        const ws = try WebSocket.connect(allocator, io, url, 10000);
        return CdpSession{
            .allocator = allocator,
            .ws = ws,
        };
    }

    pub fn send(
        self: *CdpSession,
        comptime P: type,
        comptime R: type,
        method: []const u8,
        session_id: ?[]const u8,
        params: ?P,
    ) !std.json.Parsed(CdpResponse(R)) {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const req = CdpRequest(P){
            .id = id,
            .method = method,
            .sessionId = session_id,
            .params = params,
        };

        const req_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
        defer self.allocator.free(req_json);

        try self.ws.send(.text, req_json);

        while (true) {
            const msg = (try self.ws.receiveMessage(self.allocator)) orelse return error.ConnectionClosed;
            defer self.allocator.free(msg.data);

            if (msg.opcode != .text) continue;

            const parsed = std.json.parseFromSlice(CdpResponse(R), self.allocator, msg.data, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            }) catch continue;

            if (parsed.value.id) |resp_id| {
                if (resp_id == id) {
                    if (parsed.value.@"error") |err_obj| {
                        log_mod.logger.err("CDP error for {s}: code={?d} message={s}", .{ method, err_obj.code, err_obj.message orelse "unknown" });
                        parsed.deinit();
                        return error.CdpFailed;
                    }
                    return parsed;
                }
            }

            parsed.deinit();
        }
    }

    pub fn close(self: *CdpSession) void {
        self.ws.close();
    }
};

pub fn setupChromeRemoteDebugging(
    allocator: std.mem.Allocator,
    io: std.Io,
    debug_port: u16,
    js_shim_source: []const u8,
) !void {
    log_mod.logger.info("Setting up Chrome remote debugging on port {d}", .{debug_port});

    var version_url_buf: [128]u8 = undefined;
    const version_url = try std.fmt.bufPrint(&version_url_buf, "http://127.0.0.1:{d}/json/version", .{debug_port});

    const deadline = time_mod.milliTimestamp() + 15000;
    var ws_url: ?[]u8 = null;
    defer if (ws_url) |u| allocator.free(u);

    while (time_mod.milliTimestamp() < deadline) {
        const body_opt = raw_http.httpGet(allocator, io, version_url, 1000) catch null;
        if (body_opt) |body| {
            defer allocator.free(body);
            const parsed = std.json.parseFromSlice(VersionResponse, allocator, body, .{
                .ignore_unknown_fields = true,
            }) catch continue;
            defer parsed.deinit();

            if (parsed.value.webSocketDebuggerUrl) |url_str| {
                var url_clean = try allocator.dupe(u8, url_str);
                if (std.mem.indexOf(u8, url_clean, "localhost")) |lh_idx| {
                    const new_url = try std.fmt.allocPrint(allocator, "{s}127.0.0.1{s}", .{
                        url_clean[0..lh_idx],
                        url_clean[lh_idx + "localhost".len ..],
                    });
                    allocator.free(url_clean);
                    url_clean = new_url;
                }
                ws_url = url_clean;
                break;
            }
        }
        time_mod.sleepMs(100);
    }

    const browser_ws_url = ws_url orelse return error.Timeout;
    log_mod.logger.info("Connecting to Chrome CDP at {s}", .{browser_ws_url});

    var session = try CdpSession.connect(allocator, io, browser_ws_url);
    defer session.close();

    // 1. Target.getTargets (poll until browser creates page target)
    var target_id_opt: ?[]const u8 = null;
    var attempts: usize = 0;
    while (attempts < 50) : (attempts += 1) {
        const targets_resp = session.send(EmptyParams, GetTargetsResult, "Target.getTargets", null, null) catch {
            time_mod.sleepMs(100);
            continue;
        };
        defer targets_resp.deinit();

        if (targets_resp.value.result) |res| {
            for (res.targetInfos) |item| {
                if (std.mem.eql(u8, item.@"type", "page")) {
                    target_id_opt = try allocator.dupe(u8, item.targetId);
                    break;
                }
            }
        }
        if (target_id_opt != null) break;
        time_mod.sleepMs(100);
    }

    const tid = target_id_opt orelse return error.TargetNotFound;
    defer allocator.free(tid);

    // 2. Target.attachToTarget with flatten: true
    const attach_resp = try session.send(AttachToTargetParams, AttachToTargetResult, "Target.attachToTarget", null, .{
        .targetId = tid,
        .flatten = true,
    });
    defer attach_resp.deinit();

    const session_id_opt = if (attach_resp.value.result) |res| res.sessionId else null;
    const session_id_raw = session_id_opt orelse return error.TargetNotFound;
    const session_id = try allocator.dupe(u8, session_id_raw);
    defer allocator.free(session_id);

    log_mod.logger.info("Attached to page target with sessionId {s}", .{session_id});

    // 3. Browser.getWindowForTarget
    _ = session.send(EmptyParams, EmptyResult, "Browser.getWindowForTarget", session_id, null) catch {};

    // 4. Page.enable
    const pe_resp = try session.send(EmptyParams, EmptyResult, "Page.enable", session_id, null);
    pe_resp.deinit();

    // 5. Page.addScriptToEvaluateOnNewDocument
    const add_script_resp = try session.send(AddScriptParams, AddScriptResult, "Page.addScriptToEvaluateOnNewDocument", session_id, .{
        .source = js_shim_source,
    });
    add_script_resp.deinit();

    // 6. Page.reload
    const reload_resp = try session.send(EmptyParams, EmptyResult, "Page.reload", session_id, null);
    reload_resp.deinit();

    log_mod.logger.info("Remote debugging API setup complete via CDP", .{});
}
