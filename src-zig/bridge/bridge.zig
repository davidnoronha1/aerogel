//! One app's end of the bridge: authenticated pages call native functions and
//! exchange messages. Standalone mode reads each page's socket on its own thread
//! (`handleWebSocketConnection`); the daemon's event loop passes frames to
//! `handleFrame`. Everything from there on is the same.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const WebSocket = @import("../net/websocket.zig").WebSocket;
const ws_frame = @import("../net/ws_frame.zig");
const log_mod = @import("../util/log.zig");
const files_mod = @import("../files/grants.zig");
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const config_mod = @import("../config.zig");
const wire = @import("wire.zig");
const blobs_mod = @import("blobs.zig");
const outbox_mod = @import("outbox.zig");
const queue_mod = @import("call_queue.zig");
const host_api = @import("host_api.zig");
const manifest_mod = @import("manifest.zig");
const FunctionInfo = native_mod.FunctionInfo;

pub const FileGrants = files_mod.FileGrants;
pub const PermissionsConfig = config_mod.PermissionsConfig;
const ExitWatch = queue_mod.ExitWatch;
pub const Peer = queue_mod.Peer;
pub const NativeCallRequest = queue_mod.NativeCallRequest;
pub const OutboundFrame = outbox_mod.OutboundFrame;
pub const QueuedMessage = outbox_mod.QueuedMessage;

pub const WsPath = "/_aerogel/ws";
pub const BlobPathPrefix = "/_aerogel/blob/";

const InstallerHook = struct {
    ctx: *anyopaque,
    callback: *const fn (ctx: *anyopaque) void,
};

pub const BridgeServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    native: ?*NativeCapability,
    files: ?*FileGrants = null,
    /// `launchArgs` JSON for the page, set before the first page loads.
    /// Null outside a launch that carries files. Borrowed: the caller keeps it
    /// alive until the server stops.
    launch_args_json: ?[]const u8 = null,
    /// Built-in `fs_*` functions (borrowed; the app owns it). Their function ids
    /// follow the native library's, see `functionList`.
    builtin: ?*builtin_fs_mod.BuiltinFs = null,
    origin: []const u8,
    secret: [32]u8,
    permissions: PermissionsConfig = .{},
    /// Per-instance callback slot (isolates native callbacks across daemon apps).
    callback_slot: ?usize = null,

    queue: queue_mod.CallQueue,
    outbox: outbox_mod.Outbox,
    blobs: blobs_mod.BlobStore,

    /// Standalone pages only; the daemon keeps its own connections.
    connections_lock: std.Io.Mutex = .init,
    connections: std.array_list.Managed(*WebSocket),

    pending_async_lock: std.Io.Mutex = .init,
    pending_async: std.AutoHashMap(u32, Peer),

    native_lock: std.Io.Mutex = .init,

    install_handler: ?InstallerHook = null,
    uninstall_handler: ?InstallerHook = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, native: ?*NativeCapability, origin: []const u8, permissions: ?PermissionsConfig) !*BridgeServer {
        const self = try allocator.create(BridgeServer);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .native = native,
            .origin = try allocator.dupe(u8, origin),
            .secret = platform.random.hex16(),
            .permissions = permissions orelse .{},
            .queue = .{ .allocator = allocator, .io = io },
            .outbox = .{ .allocator = allocator, .io = io },
            .blobs = blobs_mod.BlobStore.init(allocator, io, native),
            .connections = std.array_list.Managed(*WebSocket).init(allocator),
            .pending_async = std.AutoHashMap(u32, Peer).init(allocator),
        };

        host_api.global_bridge = self;
        return self;
    }

    pub fn deinit(self: *BridgeServer) void {
        // First the worker and the library, so that nothing calls in while we free.
        self.queue.shutdown();
        host_api.uninstall(self);
        self.closeAllConnections();
        self.queue.deinit();

        self.connections_lock.lockUncancelable(self.io);
        self.connections.deinit();
        self.connections_lock.unlock(self.io);

        self.pending_async_lock.lockUncancelable(self.io);
        self.pending_async.deinit();
        self.pending_async_lock.unlock(self.io);

        self.outbox.deinit();
        self.blobs.deinit();

        self.allocator.free(self.origin);
        self.allocator.destroy(self);
    }

    pub fn setInstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.install_handler = .{ .ctx = ctx, .callback = callback };
    }

    pub fn setUninstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.uninstall_handler = .{ .ctx = ctx, .callback = callback };
    }

    pub fn setOrigin(self: *BridgeServer, new_origin: []const u8) !void {
        const duped = try self.allocator.dupe(u8, new_origin);
        self.allocator.free(self.origin);
        self.origin = duped;
    }

    pub fn installHostApi(self: *BridgeServer) void {
        host_api.install(self);
    }

    // -----------------------------------------------------------------------
    // Running calls
    // -----------------------------------------------------------------------

    pub fn watchBrowser(self: *BridgeServer, pid: platform.process.Pid) !void {
        try self.queue.watchBrowser(pid);
    }

    pub fn stopWorker(self: *BridgeServer) void {
        self.queue.stop();
    }

    /// The next call to run, or null when the worker should stop.
    pub fn waitForNativeCall(self: *BridgeServer) ?NativeCallRequest {
        return self.queue.wait(self);
    }

    pub fn executeNativeCall(self: *BridgeServer, req: NativeCallRequest) void {
        defer self.allocator.free(req.msg_data);

        const native_count = self.nativeFunctionCount();

        if (req.is_async) {
            const nat = self.native orelse return self.sendError(req.peer, req.token, "Async function not found");
            const sync_count = nat.functions.items.len;
            if (req.fn_id < sync_count) return self.sendError(req.peer, req.token, "Invalid async function id");
            const async_idx = req.fn_id - sync_count;
            if (async_idx >= nat.async_functions.items.len) return self.sendError(req.peer, req.token, "Async function not found");
            const in_ptr: [*]const u8 = if (req.payload.len > 0) req.payload.ptr else @ptrFromInt(0x1);
            nat.async_functions.items[async_idx].func(in_ptr, @intCast(req.payload.len), req.token);
            return;
        }

        if (req.fn_id >= native_count) {
            // Built-in filesystem function; its id is after every native one.
            const b = self.builtin orelse return self.sendError(req.peer, req.token, "Unknown function id");
            const bi = req.fn_id - native_count;
            if (bi >= builtin_fs_mod.function_names.len) return self.sendError(req.peer, req.token, "Unknown function id");
            const out = b.call(builtin_fs_mod.function_names[bi], req.payload, self.allocator) catch |err| {
                return self.sendError(req.peer, req.token, @errorName(err));
            };
            defer self.allocator.free(out);
            return self.sendResult(req.peer, req.token, out);
        }

        const nat = self.native.?; // `native_count` is zero without a library.
        if (req.fn_id >= nat.functions.items.len) return self.sendError(req.peer, req.token, "Unknown function id");
        const res = nat.callRaw(nat.functions.items[req.fn_id].name, req.payload) catch |err| {
            return self.sendError(req.peer, req.token, @errorName(err));
        };
        const out = res.ptr orelse return self.sendError(req.peer, req.token, "Native function returned null pointer");
        self.sendResult(req.peer, req.token, @as([*]const u8, @ptrCast(out))[0..res.len]);
        nat.freeOutput(res.ptr);
    }

    pub fn deliverAsyncResult(self: *BridgeServer, token: u32, data_ptr: ?*const anyopaque, len: u32) void {
        self.pending_async_lock.lockUncancelable(self.io);
        const pending = self.pending_async.fetchRemove(token);
        self.pending_async_lock.unlock(self.io);
        const peer = (pending orelse return).value;

        const data = data_ptr orelse return self.sendError(peer, token, "async call returned no data");
        self.sendResult(peer, token, @as([*]const u8, @ptrCast(data))[0..len]);
        if (self.native) |nat| nat.freeOutput(@constCast(data));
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

        if (self.native == null and self.builtin == null) {
            self.sendError(peer, token, "No native capabilities loaded");
            return false;
        }

        const fns = self.functionList(self.allocator) catch {
            self.sendError(peer, token, "Failed to enumerate functions");
            return false;
        };
        defer self.allocator.free(fns);

        if (fn_id >= fns.len) {
            self.sendError(peer, token, "Unknown function id");
            return false;
        }
        const target = fns[fn_id];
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

    /// Who receives messages sent by pages. The manifest tells the page, which
    /// then does not send one that nobody would get.
    pub fn listeners(self: *BridgeServer) manifest_mod.Listeners {
        self.native_lock.lockUncancelable(self.io);
        defer self.native_lock.unlock(self.io);
        return .{
            .native = if (self.native) |nat| nat.listensForMessages() else false,
            .installer = self.install_handler != null or self.uninstall_handler != null,
        };
    }

    /// `payload` is `u16 topic length | topic | body`.
    fn handlePageMessage(self: *BridgeServer, payload: []const u8) void {
        const listening = self.listeners();
        if (!listening.native and !listening.installer) return;
        if (payload.len < 2) return;
        const topic_len: usize = std.mem.readInt(u16, payload[0..2], .little);
        if (2 + topic_len > payload.len) return;
        const topic = payload[2 .. 2 + topic_len];

        if (std.mem.eql(u8, topic, "_aerogel/installer/install")) {
            if (self.install_handler) |h| h.callback(h.ctx);
        } else if (std.mem.eql(u8, topic, "_aerogel/installer/uninstall")) {
            if (self.uninstall_handler) |h| h.callback(h.ctx);
        }
        self.native_lock.lockUncancelable(self.io);
        defer self.native_lock.unlock(self.io);
        if (self.native) |nat| _ = nat.trySendMessageToNative(topic, payload[2 + topic_len ..]);
    }

    /// Forget a closed page: its async calls have nowhere to reply.
    pub fn removePeer(self: *BridgeServer, peer: Peer) void {
        self.pending_async_lock.lockUncancelable(self.io);
        defer self.pending_async_lock.unlock(self.io);
        var gone: std.ArrayList(u32) = .empty;
        defer gone.deinit(self.allocator);
        var it = self.pending_async.iterator();
        while (it.next()) |kv| {
            if (std.meta.eql(kv.value_ptr.*, peer)) gone.append(self.allocator, kv.key_ptr.*) catch {};
        }
        for (gone.items) |token| _ = self.pending_async.remove(token);
    }

    // -----------------------------------------------------------------------
    // Replies and messages
    // -----------------------------------------------------------------------

    /// Send an encoded reply, taking ownership of it.
    fn post(self: *BridgeServer, peer: Peer, frame: []u8) void {
        switch (peer) {
            .socket => |ws| {
                defer self.allocator.free(frame);
                ws.send(.binary, frame) catch |err| log_mod.logger.warn("ws.send failed: {any}", .{err});
            },
            .loop => |conn_id| self.outbox.addFrame(conn_id, frame),
        }
    }

    fn sendAck(self: *BridgeServer, peer: Peer, token: u32) void {
        self.post(peer, wire.encodeReply(self.allocator, token, wire.StatusOk, "", false) catch return);
    }

    fn sendError(self: *BridgeServer, peer: Peer, token: u32, message: []const u8) void {
        self.post(peer, wire.encodeReply(self.allocator, token, wire.StatusError, message, false) catch return);
    }

    fn sendResult(self: *BridgeServer, peer: Peer, token: u32, payload: []const u8) void {
        self.post(peer, wire.encodeReply(self.allocator, token, wire.StatusOk, payload, true) catch return);
    }

    /// Queue a message for every page. Safe to call from any thread.
    pub fn enqueueMessage(self: *BridgeServer, topic: []const u8, data: []const u8) void {
        self.outbox.addMessage(topic, data);
    }

    // -----------------------------------------------------------------------
    // Standalone connections
    // -----------------------------------------------------------------------

    pub fn connectionCount(self: *BridgeServer) usize {
        self.connections_lock.lockUncancelable(self.io);
        defer self.connections_lock.unlock(self.io);
        return self.connections.items.len;
    }

    pub fn closeAllConnections(self: *BridgeServer) void {
        self.connections_lock.lockUncancelable(self.io);
        defer self.connections_lock.unlock(self.io);
        for (self.connections.items) |ws| {
            ws.close();
        }
    }

    /// Write queued messages to the standalone pages.
    fn flushQueuedMessages(self: *BridgeServer) void {
        var messages: std.ArrayList(QueuedMessage) = .empty;
        defer messages.deinit(self.allocator);
        self.outbox.drainMessages(&messages);
        if (messages.items.len == 0) return;

        self.connections_lock.lockUncancelable(self.io);
        defer self.connections_lock.unlock(self.io);
        for (messages.items) |m| {
            defer self.outbox.freeMessage(m);
            const frame = wire.encodeMessage(self.allocator, m.topic, m.data) catch continue;
            defer self.allocator.free(frame);
            for (self.connections.items) |ws| {
                ws.send(.binary, frame) catch |err| log_mod.logger.warn("ws.send failed: {any}", .{err});
            }
        }
    }

    /// Check a connection's first message. Returns the manifest to answer it
    /// with, which the caller frees.
    pub fn greet(self: *BridgeServer, msg: ws_frame.Message) ![]u8 {
        if (msg.opcode != .text or !std.mem.eql(u8, std.mem.trim(u8, msg.data, " \r\n\t"), &self.secret)) {
            log_mod.logger.warn("Bridge client presented invalid token", .{});
            return error.InvalidToken;
        }
        log_mod.logger.info("Bridge client authenticated successfully", .{});
        self.blobs.sweepExpired();
        return self.buildManifest();
    }

    pub fn handleWebSocketConnection(self: *BridgeServer, ws: *WebSocket) !void {
        const auth_msg = (try ws.receiveMessage()) orelse return;
        defer self.allocator.free(auth_msg.data);
        const manifest = self.greet(auth_msg) catch |err| {
            ws.sendClose();
            return if (err == error.InvalidToken) {} else err;
        };
        defer self.allocator.free(manifest);
        try ws.send(.text, manifest);

        self.connections_lock.lockUncancelable(self.io);
        try self.connections.append(ws);
        self.connections_lock.unlock(self.io);
        self.queue.wake();

        defer {
            self.connections_lock.lockUncancelable(self.io);
            for (self.connections.items, 0..) |item, i| {
                if (item == ws) {
                    _ = self.connections.swapRemove(i);
                    break;
                }
            }
            self.connections_lock.unlock(self.io);
            self.queue.wake();
            self.removePeer(.{ .socket = ws });
        }

        while (true) {
            self.flushQueuedMessages();
            const msg_opt = ws.receiveMessageTimeout(50) catch |err| {
                if (err == error.Timeout) continue;
                break;
            };
            const msg = msg_opt orelse continue;
            defer self.flushQueuedMessages();

            if (msg.opcode != .binary) {
                self.allocator.free(msg.data);
                continue;
            }
            self.handleFrame(.{ .socket = ws }, msg.data);
        }
    }

    // -----------------------------------------------------------------------
    // Functions and permissions
    // -----------------------------------------------------------------------

    /// Attach the built-in filesystem functions. Fails, and attaches nothing, if
    /// the native library already exports a function with one of their names.
    pub fn attachBuiltinFs(self: *BridgeServer, b: *builtin_fs_mod.BuiltinFs) !void {
        if (self.native) |nat| {
            for (builtin_fs_mod.function_names) |name| {
                for (nat.functions.items) |f| if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
                for (nat.async_functions.items) |f| if (std.mem.eql(u8, f.name, name)) return error.BuiltinNameCollision;
            }
        }
        self.builtin = b;
    }

    fn nativeFunctionCount(self: *const BridgeServer) usize {
        const nat = self.native orelse return 0;
        return nat.functions.items.len + nat.async_functions.items.len;
    }

    /// Every callable function, in id order: the native library's (sync, then
    /// async) and then the built-in ones. Caller frees the slice.
    pub fn functionList(self: *const BridgeServer, allocator: std.mem.Allocator) ![]FunctionInfo {
        var list = std.array_list.Managed(FunctionInfo).init(allocator);
        errdefer list.deinit();
        if (self.native) |nat| {
            const native_list = try nat.allFunctions(allocator);
            defer allocator.free(native_list);
            try list.appendSlice(native_list);
        }
        if (self.builtin != null) {
            for (builtin_fs_mod.function_names) |name| {
                try list.append(.{
                    .id = @intCast(list.items.len),
                    .name = name,
                    .inputType = "json",
                    .outputType = "json",
                    .is_async = false,
                });
            }
        }
        return list.toOwnedSlice();
    }

    /// Permission for one function. Built-in functions are never implied by a
    /// missing or wildcard-free list: each must be named (or `*` listed) in
    /// `permissions.functions`.
    pub fn functionAllowed(self: *const BridgeServer, name: []const u8) bool {
        if (!builtin_fs_mod.isBuiltinName(name) or self.builtin == null) {
            return self.permissions.isFunctionAllowed(name);
        }
        const list = self.permissions.functions orelse return false;
        for (list) |p| {
            if (std.mem.eql(u8, p, "*") or std.mem.eql(u8, p, name)) return true;
        }
        return false;
    }

    pub fn buildManifest(self: *BridgeServer) ![]u8 {
        return manifest_mod.build(self);
    }
};

test {
    _ = wire;
    _ = queue_mod;
}

test "bridge: manifest filtering based on permissions" {
    const alloc = std.testing.allocator;
    const allowed = [_][]const u8{"allowed_fn"};
    const perms = PermissionsConfig{
        .functions = &allowed,
        .strictOrigin = true,
    };

    var bridge = try BridgeServer.init(alloc, std.testing.io, null, "http://localhost:8080", perms);
    defer bridge.deinit();

    try std.testing.expect(bridge.permissions.isFunctionAllowed("allowed_fn"));
    try std.testing.expect(!bridge.permissions.isFunctionAllowed("blocked_fn"));

    const manifest_json = try bridge.buildManifest();
    defer alloc.free(manifest_json);
    try std.testing.expect(manifest_json.len > 0);
}

test "bridge: the manifest says whether page messages have a listener" {
    const alloc = std.testing.allocator;
    const br = try BridgeServer.init(alloc, std.testing.io, null, "http://localhost:8080", null);
    defer br.deinit();

    const silent = try br.buildManifest();
    defer alloc.free(silent);
    try std.testing.expect(std.mem.indexOf(u8, silent, "\"listens\":{\"native\":false,\"installer\":false}") != null);

    const Hook = struct {
        fn run(ctx: *anyopaque) void {
            _ = ctx;
        }
    };
    br.setInstallHandler(br, Hook.run);
    const hooked = try br.buildManifest();
    defer alloc.free(hooked);
    try std.testing.expect(std.mem.indexOf(u8, hooked, "\"native\":false,\"installer\":true") != null);
}

test "bridge: callback slots isolate messages across multiple bridges" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br_a = try BridgeServer.init(alloc, io, null, "http://app-a.localhost:5000", null);
    defer br_a.deinit();
    const br_b = try BridgeServer.init(alloc, io, null, "http://app-b.localhost:5000", null);
    defer br_b.deinit();

    const slot_a = host_api.allocateBridgeSlot(br_a).?;
    br_a.callback_slot = slot_a;
    const slot_b = host_api.allocateBridgeSlot(br_b).?;
    br_b.callback_slot = slot_b;
    try std.testing.expect(slot_a != slot_b);

    host_api.slot_send_message_cbs[slot_a]("topic_a", "hello_a", 7);
    host_api.slot_send_message_cbs[slot_b]("topic_b", "hello_b", 7);

    br_a.outbox.messages_lock.lockUncancelable(br_a.io);
    const a_len = br_a.outbox.messages.items.len;
    const a_topic = if (a_len > 0) br_a.outbox.messages.items[0].topic else "";
    br_a.outbox.messages_lock.unlock(br_a.io);

    br_b.outbox.messages_lock.lockUncancelable(br_b.io);
    const b_len = br_b.outbox.messages.items.len;
    const b_topic = if (b_len > 0) br_b.outbox.messages.items[0].topic else "";
    br_b.outbox.messages_lock.unlock(br_b.io);

    try std.testing.expectEqual(@as(usize, 1), a_len);
    try std.testing.expectEqualStrings("topic_a", a_topic);
    try std.testing.expectEqual(@as(usize, 1), b_len);
    try std.testing.expectEqualStrings("topic_b", b_topic);
}

const StopLater = struct {
    fn run(br: *BridgeServer) void {
        std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake) catch {};
        br.stopWorker();
    }
};

test "bridge: stopWorker wakes a waiter that is blocked on a running browser" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const br = try BridgeServer.init(alloc, io, null, "http://stop.localhost:5000", null);
    defer br.deinit();

    const spawned = try platform.process.spawnBrowserWithPipes(alloc, &.{ "/bin/sleep", "30" });
    platform.handle.close(spawned.read_fd);
    platform.handle.close(spawned.write_fd);
    try br.watchBrowser(spawned.pid);

    // No page and a browser that runs for 30 s: only the stop can end the wait.
    const stopper = try std.Thread.spawn(.{}, StopLater.run, .{br});
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expect(br.waitForNativeCall() == null);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - start;
    stopper.join();
    try std.testing.expect(took < 5_000);
    // deinit terminates the still-running browser and reaps it through the waiter.
}

test "bridge: a browser exit ends the wait after the first-connect grace, with no page" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const br = try BridgeServer.init(alloc, io, null, "http://exit.localhost:5000", null);
    defer br.deinit();

    const spawned = try platform.process.spawnBrowserWithPipes(alloc, &.{ "/bin/sh", "-c", "exit 0" });
    platform.handle.close(spawned.read_fd);
    platform.handle.close(spawned.write_fd);
    try br.watchBrowser(spawned.pid);

    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expect(br.waitForNativeCall() == null);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - start;
    // Exited at once; the waiter returns only after the 10 s first-connect grace.
    try std.testing.expect(took >= ExitWatch.first_connect_grace_ms - 100);
    try std.testing.expect(took < ExitWatch.first_connect_grace_ms + 5_000);
    try std.testing.expect(br.queue.browser_exited.load(.acquire));
}

test "bridge: built-in fs functions need an attached capability and an explicit permission" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const files = try FileGrants.init(alloc, io);
    defer files.deinit();
    const roots = [_]builtin_fs_mod.Root{.{ .path = "." }};
    const b = (try builtin_fs_mod.BuiltinFs.init(alloc, root, .{ .roots = &roots }, files, null)).?;
    // Owned by the test: the bridge only borrows it.
    defer b.deinit();

    // Permissions that allow everything else (`functions` null) do not imply fs_*.
    var bridge = try BridgeServer.init(alloc, io, null, "http://localhost:8080", .{});
    defer bridge.deinit();
    try bridge.attachBuiltinFs(b);
    try std.testing.expect(!bridge.functionAllowed("fs_open"));

    const only_stat = [_][]const u8{"fs_stat"};
    bridge.permissions.functions = &only_stat;
    try std.testing.expect(bridge.functionAllowed("fs_stat"));
    try std.testing.expect(!bridge.functionAllowed("fs_open"));
    try std.testing.expect(!bridge.functionAllowed("fs_save_as"));

    const wildcard = [_][]const u8{"*"};
    bridge.permissions.functions = &wildcard;
    try std.testing.expect(bridge.functionAllowed("fs_save_as"));

    // The manifest lists exactly the permitted built-ins, with ids after natives.
    bridge.permissions.functions = &only_stat;
    const list = try bridge.functionList(alloc);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, builtin_fs_mod.function_names.len), list.len);
    try std.testing.expectEqualStrings("fs_roots", list[0].name);
    const manifest = try bridge.buildManifest();
    defer alloc.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_stat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"name\":\"fs_open\"") == null);
}
