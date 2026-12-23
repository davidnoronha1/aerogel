//! One app's end of the bridge: authenticates pages, routes frames to either
//! page messages or queued function calls (`caller.zig`), tracks pending async
//! replies, and queues outbound frames for the event loop's `WsConn` list.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const FunctionInfo = native_mod.FunctionInfo;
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
const caller = @import("caller.zig");

pub const FileGrants = files_mod.FileGrants;
pub const PermissionsConfig = config_mod.PermissionsConfig;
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
    secret: [32]u8,
    permissions: PermissionsConfig = .{},

    queue: queue_mod.CallQueue,
    outbox: outbox_mod.Outbox,
    blobs: blobs_mod.BlobStore,

    pending_async_lock: std.Io.Mutex = .init,
    pending_async: std.AutoHashMap(u32, Peer),

    native_lock: std.Io.Mutex = .init,

    install_handler: ?InstallerHook = null,
    uninstall_handler: ?InstallerHook = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, native: ?*NativeCapability, permissions: ?PermissionsConfig) !*BridgeServer {
        const self = try allocator.create(BridgeServer);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .native = native,
            .secret = platform.random.hex16(),
            .permissions = permissions orelse .{},
            .queue = .{ .allocator = allocator, .io = io },
            .outbox = .{ .allocator = allocator, .io = io },
            .blobs = blobs_mod.BlobStore.init(allocator, io, native),
            .pending_async = std.AutoHashMap(u32, Peer).init(allocator),
        };

        return self;
    }

    pub fn deinit(self: *BridgeServer) void {
        // First the worker and the library, so that nothing calls in while we free.
        self.queue.stop();
        host_api.uninstall(self);
        self.queue.deinit();

        self.pending_async_lock.lockUncancelable(self.io);
        self.pending_async.deinit();
        self.pending_async_lock.unlock(self.io);

        self.outbox.deinit();
        self.blobs.deinit();

        self.allocator.destroy(self);
    }

    pub fn setInstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.install_handler = .{ .ctx = ctx, .callback = callback };
    }

    pub fn setUninstallHandler(self: *BridgeServer, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.uninstall_handler = .{ .ctx = ctx, .callback = callback };
    }

    pub fn installHostApi(self: *BridgeServer) void {
        host_api.install(self);
    }

    // -----------------------------------------------------------------------
    // Scheduling & running calls
    // -----------------------------------------------------------------------

    pub fn stopWorker(self: *BridgeServer) void {
        self.queue.stop();
    }

    /// The next call to run, or null when the worker should stop.
    pub fn waitForNativeCall(self: *BridgeServer) ?NativeCallRequest {
        return self.queue.wait();
    }

    pub fn executeNativeCall(self: *BridgeServer, req: NativeCallRequest) void {
        defer self.allocator.free(req.msg_data);
        switch (caller.call(self.allocator, self.native, self.builtin, req.fn_id, req.is_async, req.token, req.payload)) {
            .pending => {},
            .output => |out| {
                defer caller.freeOutput(self.allocator, self.native, out);
                self.sendResult(req.peer, req.token, out.bytes);
            },
            .err => |msg| self.sendError(req.peer, req.token, msg),
        }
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

        const target = caller.resolve(self.native, self.builtin, fn_id) catch |err| {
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
            if (kv.value_ptr.* == peer) gone.append(self.allocator, kv.key_ptr.*) catch {};
        }
        for (gone.items) |token| _ = self.pending_async.remove(token);
    }

    // -----------------------------------------------------------------------
    // Replies and messages
    // -----------------------------------------------------------------------

    /// Queue an encoded reply for the event loop to write, taking ownership of it.
    fn post(self: *BridgeServer, peer: Peer, frame: []u8) void {
        self.outbox.addFrame(peer, frame);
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
    // Handshake
    // -----------------------------------------------------------------------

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

    // -----------------------------------------------------------------------
    // Functions and manifest
    // -----------------------------------------------------------------------

    /// Attach the built-in filesystem functions. Fails, and attaches nothing, if
    /// the native library already exports a function with one of their names.
    pub fn attachBuiltinFs(self: *BridgeServer, b: *builtin_fs_mod.BuiltinFs) !void {
        try caller.checkBuiltinCollisions(self.native);
        self.builtin = b;
    }

    pub fn functionList(self: *const BridgeServer, allocator: std.mem.Allocator) ![]FunctionInfo {
        return caller.listFunctions(allocator, self.native, self.builtin);
    }

    pub fn functionAllowed(self: *const BridgeServer, name: []const u8) bool {
        return caller.isAllowed(self.builtin, &self.permissions, name);
    }

    pub fn buildManifest(self: *BridgeServer) ![]u8 {
        return manifest_mod.build(self);
    }
};

test {
    _ = wire;
    _ = queue_mod;
    _ = caller;
    _ = @import("bridge_test.zig");
}
