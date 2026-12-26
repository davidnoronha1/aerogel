//! One app's end of the bridge: authenticates pages, routes frames to either
//! page messages or queued function calls (`caller.zig`), tracks pending async
//! replies, and queues outbound frames for the event loop's `WsConn` list.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const log_mod = @import("../util/log.zig");
const files_mod = @import("../files/grants.zig");
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const config_mod = @import("../config.zig");
const wire = @import("wire.zig");
const message = @import("../protocol/message.zig");
const DesktopWindow = @import("../desktop.zig");
const blobs_mod = @import("blobs.zig");
const outbox_mod = @import("outbox.zig");
const queue_mod = @import("call_queue.zig");
const host_api = @import("host_api.zig");
const manifest_mod = @import("manifest.zig");
const caller = @import("caller.zig");
const Capabilities = @import("../capability.zig").Capabilities;

pub const Peer = queue_mod.Peer;
pub const NativeCallRequest = queue_mod.NativeCallRequest;
pub const OutboundFrame = outbox_mod.OutboundFrame;

pub const WsPath = "/_aerogel/ws";
pub const BlobPathPrefix = "/_aerogel/blob/";

const InstallerHook = struct {
    ctx: *anyopaque,
    callback: *const fn (ctx: *anyopaque) void,
};

/// What pages ask of aerogel itself, besides functions.
const HostMethod = enum { @"aerogel.popout", @"aerogel.install", @"aerogel.uninstall" };

pub const BridgeServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The app's loaded libraries, in load order (borrowed; the app owns them).
    /// Function ids span them in this order, see `caller.listFunctions`.
    natives: []NativeCapability,
    /// One callback context per library, kept alive as long as the libraries may
    /// call back into the host.
    host_ctxs: []host_api.HostCtx,
    files: ?*files_mod.FileGrants = null,
    /// `launchArgs` JSON for the page, set before the first page loads.
    /// Null outside a launch that carries files. Borrowed: the caller keeps it
    /// alive until the server stops.
    launch_args_json: ?[]const u8 = null,
    /// Built-in `fs_*` functions (borrowed; the app owns it). Their function ids
    /// follow every native library's, see `caller.listFunctions`.
    builtin: ?*builtin_fs_mod.BuiltinFs = null,
    /// Compiled-in capabilities (borrowed; the app owns them).
    capabilities: ?*Capabilities = null,
    /// Borrowed from the owning App until bridge shutdown. Only set for opted-in widgets.
    popout_window: ?*const DesktopWindow = null,
    secret: [32]u8,
    permissions: config_mod.PermissionsConfig = .{},

    queue: queue_mod.CallQueue,
    outbox: outbox_mod.Outbox,
    blobs: blobs_mod.BlobStore,

    pending_async_lock: std.Io.Mutex = .init,
    pending_async: std.AutoHashMap(u32, Peer),

    native_lock: std.Io.Mutex = .init,

    install_handler: ?InstallerHook = null,
    uninstall_handler: ?InstallerHook = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, natives: []NativeCapability, permissions: ?config_mod.PermissionsConfig) !*BridgeServer {
        const self = try allocator.create(BridgeServer);
        errdefer allocator.destroy(self);
        const host_ctxs = try allocator.alloc(host_api.HostCtx, natives.len);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .natives = natives,
            .host_ctxs = host_ctxs,
            .secret = platform.random.hex16(),
            .permissions = permissions orelse .{},
            .queue = .{ .allocator = allocator, .io = io },
            .outbox = .{ .allocator = allocator, .io = io },
            .blobs = blobs_mod.BlobStore.init(allocator, io, natives),
            .pending_async = std.AutoHashMap(u32, Peer).init(allocator),
        };

        return self;
    }

    pub fn deinit(self: *BridgeServer) void {
        // First the worker and the libraries, so that nothing calls in while we free.
        self.queue.stop();
        for (self.natives) |*nat| nat.installHostApi(.{});
        self.queue.deinit();

        self.pending_async_lock.lockUncancelable(self.io);
        self.pending_async.deinit();
        self.pending_async_lock.unlock(self.io);

        self.outbox.deinit();
        self.blobs.deinit();
        self.allocator.free(self.host_ctxs);

        self.allocator.destroy(self);
    }

    pub fn setInstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.install_handler = .{ .ctx = ctx, .callback = callback };
    }

    pub fn setUninstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.uninstall_handler = .{ .ctx = ctx, .callback = callback };
    }

    // -----------------------------------------------------------------------
    // Scheduling & running calls
    // -----------------------------------------------------------------------

    pub fn stopWorker(self: *BridgeServer) void {
        self.queue.stop();
    }

    pub fn executeNativeCall(self: *BridgeServer, req: NativeCallRequest) void {
        defer self.allocator.free(req.msg_data);
        switch (caller.call(self.allocator, self.natives, self.builtin, req.fn_id, req.is_async, req.token, req.payload)) {
            .pending => {},
            .output => |out| {
                defer caller.freeOutput(self.allocator, self.natives, out);
                if (req.json) {
                    self.sendJson(req.peer, message.result(self.allocator, req.token, message.Raw{ .text = out.bytes }));
                } else self.sendResult(req.peer, req.token, out.bytes);
            },
            .err => |msg| if (req.json) self.sendJsonError(req.peer, req.token, msg) else self.sendError(req.peer, req.token, msg),
        }
    }

    /// A library's reply to an async call. `lib_idx` is the library the callback
    /// came from, whose `__aerogel_free_ptr` owns `data_ptr`.
    pub fn deliverAsyncResult(self: *BridgeServer, token: u32, lib_idx: usize, data_ptr: ?*const anyopaque, len: u32) void {
        self.pending_async_lock.lockUncancelable(self.io);
        const pending = self.pending_async.fetchRemove(token);
        self.pending_async_lock.unlock(self.io);
        const peer = (pending orelse return).value;

        const data = data_ptr orelse return self.sendError(peer, token, "async call returned no data");
        self.sendResult(peer, token, @as([*]const u8, @ptrCast(data))[0..len]);
        if (lib_idx < self.natives.len) self.natives[lib_idx].freeOutput(@constCast(data));
    }

    // -----------------------------------------------------------------------
    // Frames from pages
    // -----------------------------------------------------------------------

    /// Handle one binary frame from an authenticated page. Takes ownership of
    /// `msg_data`.
    pub fn handleFrame(self: *BridgeServer, peer: Peer, msg_data: []u8) void {
        if (!self.dispatchFrame(peer, msg_data)) self.allocator.free(msg_data);
    }

    /// True if a queued call now owns `msg_data`.
    fn dispatchFrame(self: *BridgeServer, peer: Peer, msg_data: []u8) bool {
        const header_len = @sizeOf(wire.BridgeFrameHeader);
        if (msg_data.len < header_len) return false;
        const header = std.mem.bytesToValue(wire.BridgeFrameHeader, msg_data[0..header_len]);
        const token = header.token;
        const fn_id = header.status_or_id;
        const payload = msg_data[header_len..];

        if ((header.flags & wire.FlagMessage) != 0) {
            self.handlePageMessage(payload);
            self.sendAck(peer, token);
            return false;
        }

        const target = caller.resolve(self.natives, self.builtin, fn_id) catch |err| {
            self.sendError(peer, token, switch (err) {
                error.NoCapabilities => "No native capabilities loaded",
                error.UnknownFunction => "Unknown function id",
            });
            return false;
        };
        if (!self.functionAllowed(target.name)) {
            log_mod.logger.warn("Bridge: permission denied for function '{s}'", .{target.name});
            self.sendError(peer, token, "Permission denied for function");
            return false;
        }

        if (target.is_async) {
            self.pending_async_lock.lockUncancelable(self.io);
            defer self.pending_async_lock.unlock(self.io);
            self.pending_async.put(token, peer) catch {
                self.sendError(peer, token, "Failed to register async call");
                return false;
            };
        }

        self.queue.push(.{
            .token = token,
            .fn_id = fn_id,
            .is_async = target.is_async,
            .payload = payload,
            .msg_data = msg_data,
            .peer = peer,
        }) catch {
            if (target.is_async) {
                self.pending_async_lock.lockUncancelable(self.io);
                _ = self.pending_async.remove(token);
                self.pending_async_lock.unlock(self.io);
            }
            self.sendError(peer, token, "Failed to dispatch native call");
            return false;
        };
        return true;
    }

    /// Handle one JSON message from an authenticated page.
    pub fn handleJson(self: *BridgeServer, peer: Peer, json: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const request = std.json.parseFromSliceLeaky(message.Request(std.json.Value), a, json, .{}) catch |err|
            return self.sendJsonError(peer, null, @errorName(err));
        const reply = self.callJson(peer, a, request) catch |err|
            return self.sendJsonError(peer, request.id, @errorName(err));
        if (reply) |json_result| self.sendJson(peer, message.result(self.allocator, request.id, message.Raw{ .text = json_result }));
    }

    /// Returns the JSON result text, or null if the reply comes later from the queue.
    fn callJson(self: *BridgeServer, peer: Peer, arena: std.mem.Allocator, request: message.Request(std.json.Value)) !?[]const u8 {
        const name = request.method;
        if (std.meta.stringToEnum(HostMethod, name)) |method| {
            switch (method) {
                .@"aerogel.popout" => {
                    const window = self.popout_window orelse return error.PopoutsDisabled;
                    try window.setPopout(try std.json.parseFromValueLeaky(DesktopWindow.Surface, arena, request.params, .{}));
                },
                .@"aerogel.install" => if (self.install_handler) |h| h.callback(h.ctx),
                .@"aerogel.uninstall" => if (self.uninstall_handler) |h| h.callback(h.ctx),
            }
            return "null";
        }

        const function = if (self.capabilities) |c| c.find(name) else null;
        const builtin_id = caller.findJson(self.natives, self.builtin, name);
        if (function == null and builtin_id == null) return error.UnknownFunction;
        if (!self.functionAllowed(name)) {
            log_mod.logger.warn("Bridge: permission denied for function '{s}'", .{name});
            return error.PermissionDenied;
        }
        if (function) |f| {
            return try f.call(arena, request.params);
        }
        const id = request.id orelse return error.MissingId;
        const params = try std.json.Stringify.valueAlloc(self.allocator, request.params, .{});
        errdefer self.allocator.free(params);
        try self.queue.push(.{ .token = id, .fn_id = builtin_id.?, .is_async = false, .json = true, .payload = params, .msg_data = params, .peer = peer });
        return null;
    }

    /// Whether any loaded library takes messages sent by pages. The manifest
    /// tells the page, which otherwise sends none.
    pub fn nativeListens(self: *BridgeServer) bool {
        self.native_lock.lockUncancelable(self.io);
        defer self.native_lock.unlock(self.io);
        for (self.natives) |*nat| {
            if (nat.listensForMessages()) return true;
        }
        return false;
    }

    /// `payload` is `u16 topic length | topic | bytes`. Every library that
    /// listens gets it.
    fn handlePageMessage(self: *BridgeServer, payload: []const u8) void {
        if (payload.len < 2) return;
        const topic_len: usize = std.mem.readInt(u16, payload[0..2], .little);
        if (2 + topic_len > payload.len) return;
        self.native_lock.lockUncancelable(self.io);
        defer self.native_lock.unlock(self.io);
        for (self.natives) |*nat| {
            _ = nat.trySendMessageToNative(payload[2 .. 2 + topic_len], payload[2 + topic_len ..]);
        }
    }

    /// Forget a closed page: its async calls have nowhere to reply.
    pub fn removePeer(self: *BridgeServer, peer: Peer) void {
        self.pending_async_lock.lockUncancelable(self.io);
        defer self.pending_async_lock.unlock(self.io);
        var gone: std.ArrayList(u32) = .empty;
        defer gone.deinit(self.allocator);
        var it = self.pending_async.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* == peer) gone.append(self.allocator, kv.key_ptr.*) catch {};
        }
        for (gone.items) |token| _ = self.pending_async.remove(token);
    }

    // -----------------------------------------------------------------------
    // Replies and messages
    // -----------------------------------------------------------------------

    fn sendAck(self: *BridgeServer, peer: Peer, token: u32) void {
        self.sendFrame(peer, wire.encodeReply(self.allocator, token, wire.StatusOk, "", false));
    }

    fn sendError(self: *BridgeServer, peer: Peer, token: u32, text: []const u8) void {
        self.sendFrame(peer, wire.encodeReply(self.allocator, token, wire.StatusError, text, false));
    }

    fn sendResult(self: *BridgeServer, peer: Peer, token: u32, payload: []const u8) void {
        self.sendFrame(peer, wire.encodeReply(self.allocator, token, wire.StatusOk, payload, true));
    }

    fn sendFrame(self: *BridgeServer, peer: Peer, encoded: anyerror![]u8) void {
        self.outbox.add(.{ .conn_id = peer, .kind = .binary, .data = encoded catch return });
    }

    fn sendJson(self: *BridgeServer, peer: Peer, encoded: anyerror![]u8) void {
        self.outbox.add(.{ .conn_id = peer, .kind = .json, .data = encoded catch return });
    }

    fn sendJsonError(self: *BridgeServer, peer: Peer, id: ?u32, code: []const u8) void {
        self.sendJson(peer, message.failure(self.allocator, id, code, code));
    }

    // -----------------------------------------------------------------------
    // Handshake
    // -----------------------------------------------------------------------

    /// Check a connection's first message, `aerogel.hello` with the bridge's token.
    /// Returns the reply with the manifest, which the caller frees.
    pub fn greet(self: *BridgeServer, json: []const u8) ![]u8 {
        const Hello = message.Request(struct { token: []const u8 });
        const hello = std.json.parseFromSlice(Hello, self.allocator, json, .{}) catch return self.rejectClient();
        defer hello.deinit();
        const token = hello.value.params.token;
        if (!std.mem.eql(u8, hello.value.method, "aerogel.hello") or token.len != self.secret.len or
            !std.crypto.timing_safe.eql([32]u8, self.secret, token[0..32].*)) return self.rejectClient();
        log_mod.logger.info("Bridge client authenticated successfully", .{});
        self.blobs.sweepExpired();
        return manifest_mod.build(self, hello.value.id);
    }

    fn rejectClient(_: *BridgeServer) error{InvalidToken} {
        log_mod.logger.warn("Bridge client presented invalid token", .{});
        return error.InvalidToken;
    }

    // -----------------------------------------------------------------------
    // Functions and manifest
    // -----------------------------------------------------------------------

    /// Attach the built-in filesystem functions. Fails, and attaches nothing, if
    /// a loaded library already exports a function with one of their names.
    pub fn attachBuiltinFs(self: *BridgeServer, b: *builtin_fs_mod.BuiltinFs) !void {
        try caller.checkBuiltinCollisions(self.natives);
        self.builtin = b;
    }

    pub fn functionAllowed(self: *const BridgeServer, name: []const u8) bool {
        return caller.isAllowed(self.builtin, &self.permissions, name);
    }
};
