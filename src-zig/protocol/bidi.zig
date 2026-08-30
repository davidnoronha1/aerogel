const std = @import("std");
const ws_mod = @import("../net/websocket.zig");
const WebSocket = ws_mod.WebSocket;
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");

pub const BidiError = error{
    BidiFailed,
    ConnectionClosed,
    HandshakeFailed,
    Timeout,
    ContextNotFound,
    InvalidResponse,
};

pub fn BidiRequest(comptime P: type) type {
    return struct {
        id: u32,
        method: []const u8,
        params: P,
    };
}

pub fn BidiResponse(comptime R: type) type {
    return struct {
        id: ?u32 = null,
        result: ?R = null,
        @"error": ?std.json.Value = null,
    };
}

pub const AlwaysMatchCapabilities = struct {
    browserName: []const u8 = "firefox",
};

pub const Capabilities = struct {
    alwaysMatch: AlwaysMatchCapabilities = .{},
};

pub const NewSessionParams = struct {
    capabilities: Capabilities = .{},
};

pub const BrowsingContext = struct {
    context: []const u8 = "",
    url: ?[]const u8 = null,
};

pub const GetTreeResult = struct {
    contexts: ?[]const BrowsingContext = null,
};

pub const AddPreloadScriptParams = struct {
    functionDeclaration: []const u8,
    contexts: []const []const u8,
};

pub const ReloadParams = struct {
    context: []const u8,
    wait: []const u8 = "none",
};

pub const EmptyParams = struct {};
pub const EmptyResult = struct {};

pub const BidiSession = struct {
    allocator: std.mem.Allocator,
    ws: WebSocket,
    next_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !BidiSession {
        const ws = try WebSocket.connect(allocator, io, url, 5000);
        return BidiSession{
            .allocator = allocator,
            .ws = ws,
        };
    }

    pub fn send(
        self: *BidiSession,
        comptime P: type,
        comptime R: type,
        method: []const u8,
        params: P,
    ) !std.json.Parsed(BidiResponse(R)) {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const req = BidiRequest(P){
            .id = id,
            .method = method,
            .params = params,
        };

        const req_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(req, .{ .emit_null_optional_fields = false })});
        defer self.allocator.free(req_json);

        try self.ws.send(.text, req_json);

        while (true) {
            const msg = (try self.ws.receiveMessage(self.allocator)) orelse return error.ConnectionClosed;
            defer self.allocator.free(msg.data);

            if (msg.opcode != .text) continue;

            const parsed = std.json.parseFromSlice(BidiResponse(R), self.allocator, msg.data, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            }) catch continue;

            if (parsed.value.id) |resp_id| {
                if (resp_id == id) {
                    if (parsed.value.@"error" != null) {
                        log_mod.logger.err("BiDi error for {s}", .{method});
                        parsed.deinit();
                        return error.BidiFailed;
                    }
                    return parsed;
                }
            }

            parsed.deinit();
        }
    }

    pub fn close(self: *BidiSession) void {
        self.ws.close();
    }
};

pub fn setupFirefoxRemoteDebugging(
    allocator: std.mem.Allocator,
    io: std.Io,
    debug_port: u16,
    js_shim_source: []const u8,
) !BidiSession {
    log_mod.logger.info("Setting up Firefox WebDriver BiDi debugging on port {d}", .{debug_port});

    var bidi_url_buf: [128]u8 = undefined;
    const bidi_url = try std.fmt.bufPrint(&bidi_url_buf, "ws://127.0.0.1:{d}/session", .{debug_port});

    const deadline = time_mod.milliTimestamp() + 15000;
    var session_opt: ?BidiSession = null;

    while (time_mod.milliTimestamp() < deadline) {
        if (BidiSession.connect(allocator, io, bidi_url)) |s| {
            session_opt = s;
            break;
        } else |_| {
            time_mod.sleepMs(200);
        }
    }

    var session = session_opt orelse return error.Timeout;
    errdefer session.close();
    log_mod.logger.info("Connected to Firefox BiDi session", .{});

    // 1. session.new
    const new_resp = try session.send(NewSessionParams, EmptyResult, "session.new", .{});
    new_resp.deinit();

    // 2. browsingContext.getTree
    const tree_resp = try session.send(EmptyParams, GetTreeResult, "browsingContext.getTree", .{});
    defer tree_resp.deinit();

    var context_id_opt: ?[]const u8 = null;
    if (tree_resp.value.result) |res| {
        if (res.contexts) |ctxs| {
            if (ctxs.len > 0) {
                context_id_opt = try allocator.dupe(u8, ctxs[0].context);
            }
        }
    }

    const cid = context_id_opt orelse return error.ContextNotFound;
    defer allocator.free(cid);
    log_mod.logger.info("Target Firefox browsing context ID: {s}", .{cid});

    // 3. script.addPreloadScript
    const full_fn = try std.fmt.allocPrint(allocator, "() => {{\n{s}\n}}", .{js_shim_source});
    defer allocator.free(full_fn);

    const contexts_slice = [_][]const u8{cid};
    const add_script_resp = try session.send(AddPreloadScriptParams, EmptyResult, "script.addPreloadScript", .{
        .functionDeclaration = full_fn,
        .contexts = &contexts_slice,
    });
    add_script_resp.deinit();

    // 4. browsingContext.reload
    const reload_resp = try session.send(ReloadParams, EmptyResult, "browsingContext.reload", .{
        .context = cid,
        .wait = "none",
    });
    reload_resp.deinit();

    log_mod.logger.info("WebDriver BiDi remote debugging setup complete for Firefox", .{});
    return session;
}
