const std = @import("std");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const ws_mod = @import("../net/websocket.zig");
const WebSocket = ws_mod.WebSocket;
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const sync = @import("../util/sync.zig");
const random_mod = @import("../util/random.zig");
const compress_mod = @import("../util/compress.zig");
const files_mod = @import("../files/grants.zig");
pub const FileGrants = files_mod.FileGrants;

pub const WsPath = "/_aerogel/ws";
pub const BlobPathPrefix = "/_aerogel/blob/";

pub const StatusOk: u16 = 0;
pub const StatusError: u16 = 1;
pub const StatusMessage: u16 = 5;

pub const FlagMessage: u16 = 0x1;
pub const FlagCompressed: u16 = 0x1;

pub const CompressionThreshold = 8 * 1024;

pub const BridgeFrameHeader = packed struct {
    token: u32,
    status_or_id: u16,
    flags: u16,
};

pub const BridgeTopicHeader = packed struct {
    token: u32 = 0,
    status: u16 = StatusMessage,
    flags: u16 = 0,
    topic_len: u16,
};

pub const BlobHandle = struct {
    ptr: ?*anyopaque,
    len: u32,
    mime: []const u8,
    owned: bool,
    expires: i64,
};

pub const AsyncTarget = struct {
    ws: *WebSocket,
};

pub const FunctionManifest = struct {
    id: u16,
    name: []const u8,
    inputType: []const u8,
    outputType: []const u8,
    async: bool,
};

pub const FieldManifest = struct {
    name: []const u8,
    type: u16,
    elem: u16,
    offset: u32,
    msg: ?[]const u8 = null,
};

pub const MessageManifest = struct {
    name: []const u8,
    size: u32,
    align_: u32,
    fields: []const FieldManifest,
};

pub const Manifest = struct {
    functions: []const FunctionManifest,
    messages: []const MessageManifest,
};

pub var global_bridge: ?*BridgeServer = null;

export fn publishBlobCallback(data: ?*anyopaque, len: u32, mime_ptr: [*:0]const u8, owned: c_int) callconv(.c) u64 {
    const bridge = global_bridge orelse return 0;
    if (data == null or len == 0) return 0;
    const mime_str = std.mem.span(mime_ptr);
    return bridge.registerBlob(data, len, mime_str, owned != 0);
}

export fn sendMessageCallback(topic_ptr: [*:0]const u8, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    const topic_str = std.mem.span(topic_ptr);
    const data_slice: []const u8 = if (data_ptr != null and len > 0)
        @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
    else
        &[_]u8{};
    // Enqueue instead of direct broadcast — direct ws.send from the
    // native GStreamer pthread uses the main-thread's std.Io and is not
    // thread-safe (silently fails via catch {}). The main Io thread
    // (handleWebSocketConnection) will drain the queue.
    bridge.enqueueMessage(topic_str, data_slice);
}

export fn asyncResultCallback(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    bridge.deliverAsyncResult(token, data_ptr, len);
}

export fn grantFileCallback(path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    const fg = bridge.files orelse return -1;
    if (out_cap < files_mod.TokenLen) return -1;
    const path = std.mem.span(path_ptr);
    const token = fg.grant(path, files_mod.GrantFlags.fromC(flags)) catch return -1;
    @memcpy(out_token[0..files_mod.TokenLen], &token);
    if (out_cap > files_mod.TokenLen) out_token[files_mod.TokenLen] = 0;
    return 0;
}

export fn revokeFileCallback(token_ptr: [*:0]const u8) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    const fg = bridge.files orelse return -1;
    return if (fg.revoke(std.mem.span(token_ptr))) 0 else -1;
}

const config_mod = @import("../config.zig");
pub const PermissionsConfig = config_mod.PermissionsConfig;

pub const QueuedMessage = struct {
    topic: []u8,
    data: []u8,
};

pub const NativeCallRequest = struct {
    token: u32,
    fn_id: u16,
    is_async: bool,
    payload: []const u8,
    msg_data: []u8,
    ws: *WebSocket,
};

pub const BridgeServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    native: ?*NativeCapability,
    files: ?*FileGrants = null,
    origin: []const u8,
    secret: [32]u8,
    permissions: PermissionsConfig = .{},
    browser_pid: ?std.c.pid_t = null,

    connections_lock: sync.Mutex = .{},
    connections: std.array_list.Managed(*WebSocket),

    pending_async_lock: sync.Mutex = .{},
    pending_async: std.AutoHashMap(u32, AsyncTarget),

    blobs_lock: sync.Mutex = .{},
    blobs: std.AutoHashMap(u64, BlobHandle),

    native_lock: sync.Mutex = .{},

    // Dispatch queue for native calls — the main thread (sandboxed via
    // Landlock) consumes from here; the I/O reactor thread enqueues.
    native_work_lock: std.Io.Mutex = std.Io.Mutex.init,
    native_work_cond: std.Io.Condition = std.Io.Condition.init,
    native_work_queue: std.array_list.Managed(NativeCallRequest),

    // Messages enqueued from native (GStreamer pthread) — drained on the
    // main Io thread to avoid cross-thread std.Io usage.
    queued_lock: sync.Mutex = .{},
    queued_messages: std.array_list.Managed(QueuedMessage),
    install_handler: ?struct {
        ctx: *anyopaque,
        callback: *const fn (ctx: *anyopaque) void,
    } = null,
    uninstall_handler: ?struct {
        ctx: *anyopaque,
        callback: *const fn (ctx: *anyopaque) void,
    } = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, native: ?*NativeCapability, origin: []const u8, permissions: ?PermissionsConfig) !*BridgeServer {
        const hex_secret = random_mod.randomHex(16);

        const self = try allocator.create(BridgeServer);
        errdefer allocator.destroy(self);
        self.* = BridgeServer{
            .allocator = allocator,
            .io = io,
            .native = native,
            .origin = try allocator.dupe(u8, origin),
            .secret = hex_secret,
            .permissions = permissions orelse .{},
            .connections = std.array_list.Managed(*WebSocket).init(allocator),
            .pending_async = std.AutoHashMap(u32, AsyncTarget).init(allocator),
            .blobs = std.AutoHashMap(u64, BlobHandle).init(allocator),
            .native_work_queue = std.array_list.Managed(NativeCallRequest).init(allocator),
            .queued_messages = std.array_list.Managed(QueuedMessage).init(allocator),
        };

        global_bridge = self;
        return self;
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

    pub fn submitNativeCall(self: *BridgeServer, token: u32, fn_id: u16, is_async: bool, payload: []const u8, msg_data: []u8, ws: *WebSocket) !void {
        const req = NativeCallRequest{
            .token = token,
            .fn_id = fn_id,
            .is_async = is_async,
            .payload = payload,
            .msg_data = msg_data,
            .ws = ws,
        };
        self.native_work_lock.lock(self.io) catch {};
        try self.native_work_queue.append(req);
        self.native_work_lock.unlock(self.io);
        self.native_work_cond.signal(self.io);
    }

    pub fn waitForNativeCall(self: *BridgeServer) ?NativeCallRequest {
        self.native_work_lock.lock(self.io) catch return null;
        while (self.native_work_queue.items.len == 0) {
            // Use a 1-second timed wait so we can periodically check if the
            // browser process is still alive.
            self.native_work_cond.waitTimeout(self.io, &self.native_work_lock, .{
                .duration = .{
                    .raw = .{ .nanoseconds = 1_000_000_000 },
                    .clock = .awake,
                },
            }) catch {
                // Timeout — check if browser has exited
                if (self.browser_pid) |pid| {
                    var status: c_int = 0;
                    const WNOHANG: c_int = 1;
                    const result = std.c.waitpid(pid, &status, WNOHANG);
                    log_mod.logger.info("waitpid({d}): result={d} status={d}", .{ pid, result, status });
                    if (result != 0) {
                        // Browser exited (result == pid) or error (result == -1)
                        log_mod.logger.info("Browser process exited, shutting down", .{});
                        self.native_work_lock.unlock(self.io);
                        return null;
                    }
                } else {
                    log_mod.logger.info("No browser_pid set, cannot detect browser exit", .{});
                }
                continue;
            };
        }
        const req = self.native_work_queue.orderedRemove(0);
        self.native_work_lock.unlock(self.io);
        return req;
    }

    pub fn executeNativeCall(self: *BridgeServer, req: NativeCallRequest) void {
        defer self.allocator.free(req.msg_data);

        if (self.native == null) {
            self.sendError(req.ws, req.token, "No native capabilities loaded") catch {};
            return;
        }
        const nat = self.native.?;

        if (req.is_async) {
            const async_offset = nat.functions.items.len;
            if (req.fn_id < async_offset) {
                self.sendError(req.ws, req.token, "Invalid async function id") catch {};
                return;
            }
            const async_idx = req.fn_id - async_offset;
            if (async_idx >= nat.async_functions.items.len) {
                self.sendError(req.ws, req.token, "Async function not found") catch {};
                return;
            }
            const af = nat.async_functions.items[async_idx];
            const in_ptr: [*]const u8 = if (req.payload.len > 0) req.payload.ptr else @ptrFromInt(0x1);
            af.func(in_ptr, @intCast(req.payload.len), req.token);
        } else {
            const fns_list = nat.allFunctions(self.allocator) catch {
                self.sendError(req.ws, req.token, "Failed to enumerate functions") catch {};
                return;
            };
            defer self.allocator.free(fns_list);

            if (req.fn_id >= fns_list.len) {
                self.sendError(req.ws, req.token, "Unknown function id") catch {};
                return;
            }
            const target_fn = fns_list[req.fn_id];

            const raw_res = nat.callRaw(target_fn.name, req.payload) catch |err| {
                self.sendError(req.ws, req.token, @errorName(err)) catch {};
                return;
            };
            if (raw_res.ptr == null) {
                self.sendError(req.ws, req.token, "Native function returned null pointer") catch {};
                return;
            }
            const out_bytes = @as([*]const u8, @ptrCast(raw_res.ptr.?))[0..raw_res.len];
            self.sendResult(req.ws, req.token, StatusOk, out_bytes) catch {};
            nat.freeOutput(raw_res.ptr);
        }
    }

    pub fn installHostApi(self: *BridgeServer) void {
        if (self.native) |nat| {
            nat.installHostApi(.{
                .publish_blob = @ptrCast(&publishBlobCallback),
                .send_message = @ptrCast(&sendMessageCallback),
                .async_result = @ptrCast(&asyncResultCallback),
                .grant_file = @ptrCast(&grantFileCallback),
                .revoke_file = @ptrCast(&revokeFileCallback),
            });

            const total = nat.functions.items.len + nat.async_functions.items.len;
            if (total > 0) {
                log_mod.logger.info("Bridge loaded {d} native function(s):", .{total});
                for (nat.functions.items, 0..) |f, idx| {
                    log_mod.logger.info("  [{d}] {s}({s}) -> {s} (sync)", .{ idx, f.name, f.inputType, f.outputType });
                }
                for (nat.async_functions.items, 0..) |f, idx| {
                    log_mod.logger.info("  [{d}] {s}({s}) -> {s} (async)", .{ nat.functions.items.len + idx, f.name, f.inputType, f.outputType });
                }
            } else {
                log_mod.logger.warn("Bridge: 0 native functions found in library", .{});
            }
        }
    }

    pub fn closeAllConnections(self: *BridgeServer) void {
        self.connections_lock.lock();
        defer self.connections_lock.unlock();
        for (self.connections.items) |ws| {
            ws.close();
        }
    }

    pub fn deinit(self: *BridgeServer) void {
        if (global_bridge == self) {
            global_bridge = null;
        }

        self.closeAllConnections();

        if (self.native) |nat| {
            nat.installHostApi(.{
                .publish_blob = null,
                .send_message = null,
                .async_result = null,
                .grant_file = null,
                .revoke_file = null,
            });
        }

        self.connections_lock.lock();
        self.connections.deinit();
        self.connections_lock.unlock();

        self.pending_async_lock.lock();
        self.pending_async.deinit();
        self.pending_async_lock.unlock();

        self.queued_lock.lock();
        for (self.queued_messages.items) |m| {
            self.allocator.free(m.topic);
            self.allocator.free(m.data);
        }
        self.queued_messages.deinit();
        self.queued_lock.unlock();

        self.blobs_lock.lock();
        var it = self.blobs.valueIterator();
        while (it.next()) |blob| {
            if (blob.owned and self.native != null) {
                self.native.?.freeOutput(blob.ptr);
            }
            self.allocator.free(blob.mime);
        }
        self.blobs.deinit();
        self.blobs_lock.unlock();

        self.allocator.free(self.origin);
        self.allocator.destroy(self);
    }

    pub fn buildManifest(self: *BridgeServer) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var fn_manifests = std.array_list.Managed(FunctionManifest).init(arena_alloc);
        var msg_manifests = std.array_list.Managed(MessageManifest).init(arena_alloc);

        if (self.native) |nat| {
            const fns_list = try nat.allFunctions(arena_alloc);
            for (fns_list) |f| {
                if (!self.permissions.isFunctionAllowed(f.name)) continue;
                try fn_manifests.append(.{
                    .id = @intCast(f.id),
                    .name = f.name,
                    .inputType = f.inputType,
                    .outputType = f.outputType,
                    .async = f.is_async,
                });
            }

            for (nat.messages.items) |m| {
                var field_manifests = std.array_list.Managed(FieldManifest).init(arena_alloc);
                for (m.fields) |f| {
                    try field_manifests.append(.{
                        .name = f.name,
                        .type = f.type,
                        .elem = f.elem_type,
                        .offset = f.offset,
                        .msg = f.msg,
                    });
                }
                try msg_manifests.append(.{
                    .name = m.name,
                    .size = m.size,
                    .align_ = m.align_,
                    .fields = field_manifests.items,
                });
            }
        }

        const manifest = Manifest{
            .functions = fn_manifests.items,
            .messages = msg_manifests.items,
        };

        const json_str = try std.fmt.allocPrint(arena_alloc, "{f}", .{std.json.fmt(manifest, .{})});
        return try self.allocator.dupe(u8, json_str);
    }

    pub fn registerBlob(self: *BridgeServer, ptr: ?*anyopaque, len: u32, mime: []const u8, owned: bool) u64 {
        var id: u64 = random_mod.randomU64();
        if (id == 0) id = 1;

        const mime_dupe = self.allocator.dupe(u8, mime) catch return 0;

        self.blobs_lock.lock();
        defer self.blobs_lock.unlock();

        self.blobs.put(id, .{
            .ptr = ptr,
            .len = len,
            .mime = mime_dupe,
            .owned = owned,
            .expires = time_mod.milliTimestamp() + 300_000,
        }) catch {
            self.allocator.free(mime_dupe);
            return 0;
        };

        return id;
    }

    pub fn sweepExpiredBlobs(self: *BridgeServer) void {
        const now = time_mod.milliTimestamp();
        self.blobs_lock.lock();
        defer self.blobs_lock.unlock();
        var it = self.blobs.iterator();
        var to_remove = std.array_list.Managed(u64).init(self.allocator);
        defer to_remove.deinit();
        while (it.next()) |kv| {
            if (now > kv.value_ptr.expires) {
                to_remove.append(kv.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |id| {
            if (self.blobs.fetchRemove(id)) |kv| {
                if (kv.value.owned and self.native != null) {
                    self.native.?.freeOutput(kv.value.ptr);
                }
                self.allocator.free(kv.value.mime);
            }
        }
    }

    pub fn broadcastMessage(self: *BridgeServer, topic: []const u8, data: []const u8) void {
        const frame_len = 10 + topic.len + data.len;
        const frame = self.allocator.alloc(u8, frame_len) catch return;
        defer self.allocator.free(frame);

        std.mem.writeInt(u32, frame[0..4], 0, .little);
        std.mem.writeInt(u16, frame[4..6], StatusMessage, .little);
        std.mem.writeInt(u16, frame[6..8], 0, .little);
        std.mem.writeInt(u16, frame[8..10], @intCast(topic.len), .little);
        @memcpy(frame[10 .. 10 + topic.len], topic);
        if (data.len > 0) {
            @memcpy(frame[10 + topic.len ..], data);
        }

        self.connections_lock.lock();
        defer self.connections_lock.unlock();

        for (self.connections.items) |ws| {
            ws.send(.binary, frame) catch |err| log_mod.logger.warn("broadcast ws.send failed: {any}", .{err});
        }
    }

    pub fn enqueueMessage(self: *BridgeServer, topic: []const u8, data: []const u8) void {
        const t = self.allocator.dupe(u8, topic) catch return;
        errdefer self.allocator.free(t);
        const d = self.allocator.dupe(u8, data) catch {
            self.allocator.free(t);
            return;
        };
        self.queued_lock.lock();
        defer self.queued_lock.unlock();
        self.queued_messages.append(.{ .topic = t, .data = d }) catch {
            self.allocator.free(t);
            self.allocator.free(d);
            return;
        };
        log_mod.logger.debug("enqueue topic='{s}' topic_len={d} data_len={d} queue={d}", .{ t, t.len, d.len, self.queued_messages.items.len });
        var hdr: [10]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], 0, .little);
        std.mem.writeInt(u16, hdr[4..6], StatusMessage, .little);
        std.mem.writeInt(u16, hdr[6..8], 0, .little);
        std.mem.writeInt(u16, hdr[8..10], @intCast(t.len), .little);
        log_mod.logger.debug("enqueue hdr bytes {any} topic bytes {any}", .{ hdr[0..10], t[0..@min(t.len, 12)] });
    }

    pub fn flushQueuedMessages(self: *BridgeServer) void {
        const pending = blk: {
            self.queued_lock.lock();
            const n = self.queued_messages.items.len;
            self.queued_lock.unlock();
            if (n > 0) log_mod.logger.debug("flushQueuedMessages: {d} queued", .{n});
            break :blk n;
        };
        if (pending == 0) return;
        self.queued_lock.lock();
        if (self.queued_messages.items.len == 0) {
            self.queued_lock.unlock();
            return;
        }
        const to_send = self.queued_messages.toOwnedSlice() catch {
            self.queued_lock.unlock();
            return;
        };
        self.queued_lock.unlock();
        defer {
            for (to_send) |m| {
                self.allocator.free(m.topic);
                self.allocator.free(m.data);
            }
            self.allocator.free(to_send);
        }
        self.connections_lock.lock();
        defer self.connections_lock.unlock();
        var frame_buf: std.ArrayList(u8) = .empty;
        defer frame_buf.deinit(self.allocator);
        for (to_send) |m| {
            const frame_len = 10 + m.topic.len + m.data.len;
            frame_buf.resize(self.allocator, frame_len) catch continue;
            const frame = frame_buf.items;
            std.mem.writeInt(u32, frame[0..4], 0, .little);
            std.mem.writeInt(u16, frame[4..6], StatusMessage, .little);
            std.mem.writeInt(u16, frame[6..8], 0, .little);
            std.mem.writeInt(u16, frame[8..10], @intCast(m.topic.len), .little);
            @memcpy(frame[10 .. 10 + m.topic.len], m.topic);
            if (m.data.len > 0) {
                @memcpy(frame[10 + m.topic.len ..], m.data);
            }
            log_mod.logger.debug("flush topic='{s}' topic_len={d} frame_hex {any}", .{ m.topic, m.topic.len, frame[0..@min(frame.len, 20)] });
            for (self.connections.items) |ws| {
                ws.send(.binary, frame) catch |err| log_mod.logger.warn("ws.send failed: {any}", .{err});
            }
        }
    }

    pub fn deliverAsyncResult(self: *BridgeServer, token: u32, data_ptr: ?*const anyopaque, len: u32) void {
        self.pending_async_lock.lock();
        const target_opt = self.pending_async.fetchRemove(token);
        self.pending_async_lock.unlock();

        if (target_opt) |kv| {
            const ws = kv.value.ws;
            const slice: []const u8 = if (data_ptr != null and len > 0)
                @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
            else
                &[_]u8{};

            if (data_ptr == null) {
                self.sendError(ws, token, "async call returned no data") catch {};
            } else {
                self.sendResult(ws, token, StatusOk, slice) catch {};
            }

            if (data_ptr != null and self.native != null) {
                self.native.?.freeOutput(@constCast(data_ptr));
            }
        }
    }

    pub fn handleWebSocketConnection(self: *BridgeServer, ws: *WebSocket) !void {
        const auth_msg = (try ws.receiveMessage(self.allocator)) orelse return;
        defer self.allocator.free(auth_msg.data);

        if (auth_msg.opcode != .text or !std.mem.eql(u8, std.mem.trim(u8, auth_msg.data, " \r\n\t"), &self.secret)) {
            log_mod.logger.warn("Bridge client presented invalid token", .{});
            ws.sendClose() catch {};
            return;
        }

        log_mod.logger.info("Bridge client authenticated successfully", .{});

        const manifest = try self.buildManifest();
        defer self.allocator.free(manifest);
        try ws.send(.text, manifest);

        self.connections_lock.lock();
        try self.connections.append(ws);
        self.connections_lock.unlock();

        defer {
            self.connections_lock.lock();
            for (self.connections.items, 0..) |item, i| {
                if (item == ws) {
                    _ = self.connections.swapRemove(i);
                    break;
                }
            }
            self.connections_lock.unlock();

            self.pending_async_lock.lock();
            var it = self.pending_async.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.ws == ws) {
                    _ = self.pending_async.remove(entry.key_ptr.*);
                }
            }
            self.pending_async_lock.unlock();
        }

        // Sweep expired blobs on each new connection
        self.sweepExpiredBlobs();

        while (true) {
            self.flushQueuedMessages();
            const msg_opt = ws.receiveMessageTimeout(self.allocator, 50) catch |err| {
                if (err == error.Timeout) continue;
                break;
            };
            const msg = msg_opt orelse continue;
            defer self.flushQueuedMessages();

            if (msg.opcode != .binary or msg.data.len < @sizeOf(BridgeFrameHeader)) {
                self.allocator.free(msg.data);
                continue;
            }

            const frame = msg.data;
            const header_ptr: *const BridgeFrameHeader = @ptrCast(@alignCast(frame[0..@sizeOf(BridgeFrameHeader)].ptr));
            const token = header_ptr.token;
            const fn_id = header_ptr.status_or_id;
            const flags = header_ptr.flags;
            const payload = frame[@sizeOf(BridgeFrameHeader)..];

            if ((flags & FlagMessage) != 0) {
                if (payload.len >= 2) {
                    var topic_len: u16 = undefined;
                    @memcpy(std.mem.asBytes(&topic_len), payload[0..2]);
                    if (2 + topic_len <= payload.len) {
                        const topic = payload[2 .. 2 + topic_len];
                        const msg_data = payload[2 + topic_len ..];
                        if (std.mem.eql(u8, topic, "_aerogel/installer/install")) {
                            if (self.install_handler) |h| {
                                h.callback(h.ctx);
                            }
                        } else if (std.mem.eql(u8, topic, "_aerogel/installer/uninstall")) {
                            if (self.uninstall_handler) |h| {
                                h.callback(h.ctx);
                            }
                        }
                        self.native_lock.lock();
                        if (self.native) |nat| {
                            _ = nat.trySendMessageToNative(topic, msg_data);
                        }
                        self.native_lock.unlock();
                    }
                }
                self.sendAck(ws, token) catch {};
                self.allocator.free(msg.data);
                continue;
            }

            if (self.native == null) {
                self.sendError(ws, token, "No native capabilities loaded") catch {};
                self.allocator.free(msg.data);
                continue;
            }

            const nat = self.native.?;
            const fns_list = nat.allFunctions(self.allocator) catch {
                self.sendError(ws, token, "Failed to enumerate functions") catch {};
                self.allocator.free(msg.data);
                continue;
            };
            defer self.allocator.free(fns_list);

            if (fn_id >= fns_list.len) {
                self.sendError(ws, token, "Unknown function id") catch {};
                self.allocator.free(msg.data);
                continue;
            }

            const target_fn = fns_list[fn_id];

            if (!self.permissions.isFunctionAllowed(target_fn.name)) {
                log_mod.logger.warn("Bridge: permission denied for function '{s}'", .{target_fn.name});
                self.sendError(ws, token, "Permission denied for function") catch {};
                self.allocator.free(msg.data);
                continue;
            }

            if (target_fn.is_async) {
                self.pending_async_lock.lock();
                self.pending_async.put(token, .{ .ws = ws }) catch {
                    self.pending_async_lock.unlock();
                    self.sendError(ws, token, "Failed to register async call") catch {};
                    self.allocator.free(msg.data);
                    continue;
                };
                self.pending_async_lock.unlock();
            }

            // Transfer ownership of msg.data to the request — the main
            // thread will free it after executing the native call.
            self.submitNativeCall(token, fn_id, target_fn.is_async, payload, msg.data, ws) catch {
                if (target_fn.is_async) {
                    self.pending_async_lock.lock();
                    _ = self.pending_async.remove(token);
                    self.pending_async_lock.unlock();
                }
                self.sendError(ws, token, "Failed to dispatch native call") catch {};
                self.allocator.free(msg.data);
                continue;
            };
        }
    }

    pub fn sendAck(self: *BridgeServer, ws: *WebSocket, token: u32) !void {
        _ = self;
        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = StatusOk,
            .flags = 0,
        };
        try ws.send(.binary, std.mem.asBytes(&header));
    }

    pub fn sendError(self: *BridgeServer, ws: *WebSocket, token: u32, message: []const u8) !void {
        const frame = try self.allocator.alloc(u8, @sizeOf(BridgeFrameHeader) + message.len);
        defer self.allocator.free(frame);

        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = StatusError,
            .flags = 0,
        };
        @memcpy(frame[0..@sizeOf(BridgeFrameHeader)], std.mem.asBytes(&header));
        @memcpy(frame[@sizeOf(BridgeFrameHeader)..], message);

        try ws.send(.binary, frame);
    }

    pub fn sendResult(self: *BridgeServer, ws: *WebSocket, token: u32, status: u16, payload: []const u8) !void {
        var flags: u16 = 0;
        var final_payload = payload;
        var compressed_buf: ?[]u8 = null;
        defer if (compressed_buf) |b| self.allocator.free(b);

        if (payload.len > CompressionThreshold) {
            // gzip only: unlike the blob GET path (serveBlob), this WS frame has no
            // Accept-Encoding-style negotiation, so the client has no way to advertise
            // Zstd support before decoding — and DecompressionStream("zstd") is not
            // available in every browser (confirmed missing in current Chromium-based
            // builds). Sending Zstd here previously left the client's gunzip() throwing
            // on decode with nothing to catch the rejection (see js_api.zig's
            // _onFrame), which permanently hung the pending call's promise. gzip's
            // DecompressionStream support is universal, so it's the only safe choice
            // for this unnegotiated path.
            if (compress_mod.tryCompressGzip(self.allocator, payload)) |gz| {
                if (gz.len < payload.len) {
                    flags |= FlagCompressed;
                    compressed_buf = gz;
                    final_payload = gz;
                } else {
                    self.allocator.free(gz);
                }
            }
        }

        const frame = try self.allocator.alloc(u8, @sizeOf(BridgeFrameHeader) + final_payload.len);
        defer self.allocator.free(frame);

        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = status,
            .flags = flags,
        };
        @memcpy(frame[0..@sizeOf(BridgeFrameHeader)], std.mem.asBytes(&header));
        @memcpy(frame[@sizeOf(BridgeFrameHeader)..], final_payload);

        try ws.send(.binary, frame);
    }

    pub fn serveBlob(self: *BridgeServer, res: anytype, id_str: []const u8, accept_gzip: bool) !void {
        const id = std.fmt.parseInt(u64, id_str, 10) catch {
            try res.sendEmpty(404);
            return;
        };

        self.blobs_lock.lock();
        const handle_opt = self.blobs.fetchRemove(id);
        self.blobs_lock.unlock();

        const handle_kv = handle_opt orelse {
            try res.sendEmpty(404);
            return;
        };

        const handle = handle_kv.value;
        defer {
            if (handle.owned and self.native != null) {
                self.native.?.freeOutput(handle.ptr);
            }
            self.allocator.free(handle.mime);
        }

        const data: []const u8 = if (handle.ptr != null and handle.len > 0)
            @as([*]const u8, @ptrCast(handle.ptr.?))[0..handle.len]
        else
            &[_]u8{};

        const is_compressible = compress_mod.isCompressibleMime(handle.mime) and handle.len > CompressionThreshold;

        if (is_compressible and accept_gzip) {
            if (compress_mod.tryCompressGzip(self.allocator, data)) |gz| {
                defer self.allocator.free(gz);
                try res.sendWithHeaderSlice(200, gz, &.{
                    .{ .name = "Content-Type", .value = handle.mime },
                    .{ .name = "Content-Encoding", .value = "gzip" },
                });
                return;
            }
        }

        try res.send(200, handle.mime, data);
    }
};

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
