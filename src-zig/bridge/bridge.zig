const std = @import("std");
const native_mod = @import("../native.zig");
const NativeCapability = native_mod.NativeCapability;
const ws_mod = @import("../net/websocket.zig");
const WebSocket = ws_mod.WebSocket;
const socket_mod = @import("../net/socket.zig");
const Socket = socket_mod.Socket;
const log_mod = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const sync = @import("../util/sync.zig");
const random_mod = @import("../util/random.zig");

pub const WsPath = "/_aerogel/ws";
pub const BlobPathPrefix = "/_aerogel/blob/";

pub const StatusOk: u16 = 0;
pub const StatusError: u16 = 1;
pub const StatusMessage: u16 = 5;

pub const FlagMessage: u16 = 0x1;
pub const FlagCompressed: u16 = 0x1;

pub const CompressionThreshold = 8 * 1024;

pub const BridgeFrameHeader = extern struct {
    token: u32,
    status_or_id: u16,
    flags: u16,
};

pub const BridgeTopicHeader = extern struct {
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
    @"async": bool,
};

pub const FieldManifest = struct {
    name: []const u8,
    @"type": u16,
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
    bridge.broadcastMessage(topic_str, data_slice);
}

export fn asyncResultCallback(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    bridge.deliverAsyncResult(token, data_ptr, len);
}

pub const BridgeServer = struct {
    allocator: std.mem.Allocator,
    native: ?*NativeCapability,
    origin: []const u8,
    secret: [32]u8,

    connections_lock: sync.Mutex = .{},
    connections: std.array_list.Managed(*WebSocket),

    pending_async_lock: sync.Mutex = .{},
    pending_async: std.AutoHashMap(u32, AsyncTarget),

    blobs_lock: sync.Mutex = .{},
    blobs: std.AutoHashMap(u64, BlobHandle),

    native_lock: sync.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator, native: ?*NativeCapability, origin: []const u8) !*BridgeServer {
        const hex_secret = random_mod.randomHex(16);

        const self = try allocator.create(BridgeServer);
        self.* = BridgeServer{
            .allocator = allocator,
            .native = native,
            .origin = try allocator.dupe(u8, origin),
            .secret = hex_secret,
            .connections = std.array_list.Managed(*WebSocket).init(allocator),
            .pending_async = std.AutoHashMap(u32, AsyncTarget).init(allocator),
            .blobs = std.AutoHashMap(u64, BlobHandle).init(allocator),
        };

        global_bridge = self;
        return self;
    }

    pub fn installHostApi(self: *BridgeServer) void {
        if (self.native) |nat| {
            nat.installHostApi(.{
                .publish_blob = @ptrCast(&publishBlobCallback),
                .send_message = @ptrCast(&sendMessageCallback),
                .async_result = @ptrCast(&asyncResultCallback),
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

    pub fn deinit(self: *BridgeServer) void {
        if (global_bridge == self) {
            global_bridge = null;
        }

        if (self.native) |nat| {
            nat.installHostApi(.{
                .publish_blob = null,
                .send_message = null,
                .async_result = null,
            });
        }

        self.connections_lock.lock();
        self.connections.deinit();
        self.connections_lock.unlock();

        self.pending_async_lock.lock();
        self.pending_async.deinit();
        self.pending_async_lock.unlock();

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
                try fn_manifests.append(.{
                    .id = @intCast(f.id),
                    .name = f.name,
                    .inputType = f.inputType,
                    .outputType = f.outputType,
                    .@"async" = f.is_async,
                });
            }

            for (nat.messages.items) |m| {
                var field_manifests = std.array_list.Managed(FieldManifest).init(arena_alloc);
                for (m.fields) |f| {
                    try field_manifests.append(.{
                        .name = f.name,
                        .@"type" = f.type,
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
        log_mod.logger.info("Built manifest: {s}", .{json_str});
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
        }) catch return 0;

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
        const frame_len = @sizeOf(BridgeTopicHeader) + topic.len + data.len;
        const frame = self.allocator.alloc(u8, frame_len) catch return;
        defer self.allocator.free(frame);

        const header = BridgeTopicHeader{
            .topic_len = @intCast(topic.len),
        };
        @memcpy(frame[0..@sizeOf(BridgeTopicHeader)], std.mem.asBytes(&header));
        @memcpy(frame[@sizeOf(BridgeTopicHeader) .. @sizeOf(BridgeTopicHeader) + topic.len], topic);
        if (data.len > 0) {
            @memcpy(frame[@sizeOf(BridgeTopicHeader) + topic.len ..], data);
        }

        self.connections_lock.lock();
        defer self.connections_lock.unlock();

        for (self.connections.items) |ws| {
            ws.send(.binary, frame) catch {};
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
        }

        // Sweep expired blobs on each new connection
        self.sweepExpiredBlobs();

        while (true) {
            const msg = (try ws.receiveMessage(self.allocator)) orelse break;
            defer self.allocator.free(msg.data);

            if (msg.opcode != .binary or msg.data.len < @sizeOf(BridgeFrameHeader)) continue;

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
                        self.native_lock.lock();
                        if (self.native) |nat| {
                            _ = nat.trySendMessageToNative(topic, msg_data);
                        }
                        self.native_lock.unlock();
                    }
                }
                try self.sendAck(ws, token);
                continue;
            }

            if (self.native == null) {
                try self.sendError(ws, token, "No native capabilities loaded");
                continue;
            }

            const nat = self.native.?;
            const fns_list = try nat.allFunctions(self.allocator);
            defer self.allocator.free(fns_list);

            if (fn_id >= fns_list.len) {
                try self.sendError(ws, token, "Unknown function id");
                continue;
            }

            const target_fn = fns_list[fn_id];

            if (target_fn.is_async) {
                self.pending_async_lock.lock();
                try self.pending_async.put(token, .{ .ws = ws });
                self.pending_async_lock.unlock();

                var found_async: ?native_mod.AsyncFn = null;
                for (nat.async_functions.items) |af| {
                    if (std.mem.eql(u8, af.name, target_fn.name)) {
                        found_async = af;
                        break;
                    }
                }

                if (found_async) |af| {
                    self.native_lock.lock();
                    const in_ptr: [*]const u8 = if (payload.len > 0) payload.ptr else @ptrFromInt(0x1);
                    af.func(in_ptr, @intCast(payload.len), token);
                    self.native_lock.unlock();
                } else {
                    self.pending_async_lock.lock();
                    _ = self.pending_async.remove(token);
                    self.pending_async_lock.unlock();
                    try self.sendError(ws, token, "Async function not found");
                }
            } else {
                self.native_lock.lock();
                const raw_res = nat.callRaw(target_fn.name, payload) catch |err| {
                    self.native_lock.unlock();
                    try self.sendError(ws, token, @errorName(err));
                    continue;
                };
                self.native_lock.unlock();

                if (raw_res.ptr == null) {
                    try self.sendError(ws, token, "Native function returned null pointer");
                    continue;
                }

                const out_bytes = @as([*]const u8, @ptrCast(raw_res.ptr.?))[0..raw_res.len];
                try self.sendResult(ws, token, StatusOk, out_bytes);
                nat.freeOutput(raw_res.ptr);
            }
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
            if (tryGzip(self.allocator, payload)) |gz| {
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

    pub fn serveBlob(self: *BridgeServer, io: std.Io, sock: Socket, id_str: []const u8, headers: []const u8) !void {
        const id = std.fmt.parseInt(u64, id_str, 10) catch {
            try sock.writeAll(io, "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
            return;
        };

        self.blobs_lock.lock();
        const handle_opt = self.blobs.fetchRemove(id);
        self.blobs_lock.unlock();

        const handle_kv = handle_opt orelse {
            try sock.writeAll(io, "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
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

        const is_gzip_accepted = std.mem.indexOf(u8, headers, "gzip") != null;
        const is_compressible = isCompressibleMime(handle.mime) and handle.len > CompressionThreshold;

        if (is_compressible and is_gzip_accepted) {
            if (tryGzip(self.allocator, data)) |gz| {
                defer self.allocator.free(gz);
                var res_hdr: [512]u8 = undefined;
                const hdr = try std.fmt.bufPrint(&res_hdr,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: {s}\r\n" ++
                        "Content-Encoding: gzip\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n",
                    .{ handle.mime, gz.len },
                );
                try sock.writeAll(io, hdr);
                try sock.writeAll(io, gz);
                return;
            }
        }

        var res_hdr: [512]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&res_hdr,
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ handle.mime, handle.len },
        );
        try sock.writeAll(io, hdr);
        try sock.writeAll(io, data);
    }
};

fn tryGzip(allocator: std.mem.Allocator, input: []const u8) ?[]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = std.compress.flate.Compress.init(
        &out.writer,
        &window_buf,
        .gzip,
        .default,
    ) catch return null;

    comp.writer.writeAll(input) catch return null;
    comp.finish() catch return null;

    return out.toOwnedSlice() catch null;
}

fn isCompressibleMime(mime: []const u8) bool {
    return std.mem.startsWith(u8, mime, "text/") or
        std.mem.indexOf(u8, mime, "json") != null or
        std.mem.indexOf(u8, mime, "javascript") != null or
        std.mem.indexOf(u8, mime, "svg") != null or
        std.mem.indexOf(u8, mime, "xml") != null;
}
