const std = @import("std");
const platform = @import("../platform/platform.zig");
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
const builtin_fs_mod = @import("../files/builtin_fs.zig");
const FunctionInfo = native_mod.FunctionInfo;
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

pub const MaxBridgeSlots: usize = 64;

/// Legacy pointer kept pointing at the most recently initialized bridge (used
/// only when a slot cannot be allocated). Prefer per-slot trampolines below so
/// multiple daemon-hosted apps never hijack each other's native callbacks.
pub var global_bridge: ?*BridgeServer = null;

var slot_lock: sync.Mutex = .{};
var slot_bridges: [MaxBridgeSlots]?*BridgeServer = @splat(null);

fn makePublishBlobCb(comptime slot: usize) *const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 {
    return &struct {
        fn cb(data: ?*anyopaque, len: u32, mime_ptr: [*:0]const u8, owned: c_int) callconv(.c) u64 {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return 0;
            if (data == null or len == 0) return 0;
            const mime_str = std.mem.span(mime_ptr);
            return br.registerBlob(data, len, mime_str, owned != 0);
        }
    }.cb;
}

fn makeSendMessageCb(comptime slot: usize) *const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void {
    return &struct {
        fn cb(topic_ptr: [*:0]const u8, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return;
            const topic_str = std.mem.span(topic_ptr);
            const data_slice: []const u8 = if (data_ptr != null and len > 0)
                @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
            else
                &[_]u8{};
            br.enqueueMessage(topic_str, data_slice);
        }
    }.cb;
}

fn makeAsyncResultCb(comptime slot: usize) *const fn (u32, ?*const anyopaque, u32) callconv(.c) void {
    return &struct {
        fn cb(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return;
            br.deliverAsyncResult(token, data_ptr, len);
        }
    }.cb;
}

const slot_publish_blob_cbs: [MaxBridgeSlots]*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 = blk: {
    var arr: [MaxBridgeSlots]*const fn (?*anyopaque, u32, [*:0]const u8, c_int) callconv(.c) u64 = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makePublishBlobCb(i);
    break :blk arr;
};

const slot_send_message_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8, ?*const anyopaque, u32) callconv(.c) void = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeSendMessageCb(i);
    break :blk arr;
};

const slot_async_result_cbs: [MaxBridgeSlots]*const fn (u32, ?*const anyopaque, u32) callconv(.c) void = blk: {
    var arr: [MaxBridgeSlots]*const fn (u32, ?*const anyopaque, u32) callconv(.c) void = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeAsyncResultCb(i);
    break :blk arr;
};

fn allocateBridgeSlot(bridge: *BridgeServer) ?usize {
    slot_lock.lock();
    defer slot_lock.unlock();
    for (0..MaxBridgeSlots) |i| {
        if (slot_bridges[i] == null) {
            slot_bridges[i] = bridge;
            return i;
        }
    }
    return null;
}

fn releaseBridgeSlot(slot: ?usize, bridge: *BridgeServer) void {
    const idx = slot orelse return;
    slot_lock.lock();
    defer slot_lock.unlock();
    if (slot_bridges[idx] == bridge) {
        slot_bridges[idx] = null;
    }
}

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
    bridge.enqueueMessage(topic_str, data_slice);
}

export fn asyncResultCallback(token: u32, data_ptr: ?*const anyopaque, len: u32) callconv(.c) void {
    const bridge = global_bridge orelse return;
    bridge.deliverAsyncResult(token, data_ptr, len);
}

fn grantFileFor(bridge: *BridgeServer, path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) c_int {
    const fg = bridge.files orelse return -1;
    if (out_cap < files_mod.TokenLen) return -1;
    const path = std.mem.span(path_ptr);
    const token = fg.grant(path, files_mod.GrantFlags.fromC(flags)) catch return -1;
    @memcpy(out_token[0..files_mod.TokenLen], &token);
    if (out_cap > files_mod.TokenLen) out_token[files_mod.TokenLen] = 0;
    return 0;
}

fn revokeFileFor(bridge: *BridgeServer, token_ptr: [*:0]const u8) c_int {
    const fg = bridge.files orelse return -1;
    return if (fg.revoke(std.mem.span(token_ptr))) 0 else -1;
}

export fn grantFileCallback(path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    return grantFileFor(bridge, path_ptr, flags, out_token, out_cap);
}

export fn revokeFileCallback(token_ptr: [*:0]const u8) callconv(.c) c_int {
    const bridge = global_bridge orelse return -1;
    return revokeFileFor(bridge, token_ptr);
}

// Per-slot file-grant callbacks: in daemon mode each app's native library
// must grant into its own app's registry, never the last-initialized bridge.
fn makeGrantFileCb(comptime slot: usize) *const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int {
    return &struct {
        fn cb(path_ptr: [*:0]const u8, flags: c_int, out_token: [*]u8, out_cap: u32) callconv(.c) c_int {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return -1;
            return grantFileFor(br, path_ptr, flags, out_token, out_cap);
        }
    }.cb;
}

fn makeRevokeFileCb(comptime slot: usize) *const fn ([*:0]const u8) callconv(.c) c_int {
    return &struct {
        fn cb(token_ptr: [*:0]const u8) callconv(.c) c_int {
            slot_lock.lock();
            const bridge = slot_bridges[slot];
            slot_lock.unlock();
            const br = bridge orelse return -1;
            return revokeFileFor(br, token_ptr);
        }
    }.cb;
}

const slot_grant_file_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8, c_int, [*]u8, u32) callconv(.c) c_int = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeGrantFileCb(i);
    break :blk arr;
};

const slot_revoke_file_cbs: [MaxBridgeSlots]*const fn ([*:0]const u8) callconv(.c) c_int = blk: {
    var arr: [MaxBridgeSlots]*const fn ([*:0]const u8) callconv(.c) c_int = undefined;
    for (0..MaxBridgeSlots) |i| arr[i] = makeRevokeFileCb(i);
    break :blk arr;
};

const config_mod = @import("../config.zig");
pub const PermissionsConfig = config_mod.PermissionsConfig;

pub const OutboundFrame = struct {
    /// Target connection id in event-loop mode (`0` = broadcast to all connections of this app).
    conn_id: u64,
    data: []u8,
};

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
    ws: ?*WebSocket = null,
    /// Used in daemon event-loop mode (zero cross-thread socket writes).
    conn_id: u64 = 0,
};

/// Decides when standalone mode should exit. The browser process we spawned
/// exiting is not enough: standalone apps share one profile, so a second app's
/// Chromium hands its window to the first app's process and exits at once,
/// while the window (served by us) stays open. So also wait until no page is
/// connected to the bridge.
pub const ExitWatch = struct {
    /// After the last page disconnected (covers a reload).
    pub const reconnect_grace_ms: i64 = 2_000;
    /// After the browser exit if no page has connected yet (a handed-off
    /// window that is still loading).
    pub const first_connect_grace_ms: i64 = 10_000;

    connected_once: bool = false,
    idle_since_ms: ?i64 = null,

    pub fn shouldExit(self: *ExitWatch, now_ms: i64, browser_exited: bool, clients: usize) bool {
        if (clients > 0) {
            self.connected_once = true;
            self.idle_since_ms = null;
            return false;
        }
        if (!browser_exited) return false;
        const since = self.idle_since_ms orelse {
            self.idle_since_ms = now_ms;
            return false;
        };
        return now_ms - since >= if (self.connected_once) reconnect_grace_ms else first_connect_grace_ms;
    }

    /// When the grace period pending after `shouldExit` set `idle_since_ms` ends,
    /// or null when no grace period is pending (nothing to time out).
    pub fn deadlineMs(self: *const ExitWatch) ?i64 {
        const since = self.idle_since_ms orelse return null;
        return since + if (self.connected_once) reconnect_grace_ms else first_connect_grace_ms;
    }
};

test "bridge: a browser exit ends standalone mode only once no page is connected" {
    // Handed-off window: our child is gone, but the page connects and stays.
    var handed_off: ExitWatch = .{};
    try std.testing.expect(!handed_off.shouldExit(0, true, 0));
    try std.testing.expect(!handed_off.shouldExit(1_000, true, 1));
    try std.testing.expect(!handed_off.shouldExit(3_600_000, true, 1));
    // Its window closes.
    try std.testing.expect(!handed_off.shouldExit(3_601_000, true, 0));
    try std.testing.expect(!handed_off.shouldExit(3_602_000, true, 0));
    try std.testing.expect(handed_off.shouldExit(3_603_000, true, 0));

    // A browser that is running keeps us alive without any page.
    var running: ExitWatch = .{};
    try std.testing.expect(!running.shouldExit(0, false, 0));
    try std.testing.expect(!running.shouldExit(1_000_000, false, 0));

    // Never connected: longer grace.
    var never: ExitWatch = .{};
    try std.testing.expect(!never.shouldExit(0, true, 0));
    try std.testing.expect(!never.shouldExit(9_000, true, 0));
    try std.testing.expect(never.shouldExit(10_000, true, 0));
}

test "bridge: ExitWatch exposes its grace deadline only while one is pending" {
    var w: ExitWatch = .{};
    try std.testing.expectEqual(@as(?i64, null), w.deadlineMs());
    // Browser gone, nobody connected: the grace starts at the first look.
    _ = w.shouldExit(500, true, 0);
    try std.testing.expectEqual(@as(?i64, 10_500), w.deadlineMs());
    // A page connects: nothing pending.
    _ = w.shouldExit(600, true, 1);
    try std.testing.expectEqual(@as(?i64, null), w.deadlineMs());
    // The page leaves: the reconnect grace applies from now.
    _ = w.shouldExit(700, true, 0);
    try std.testing.expectEqual(@as(?i64, 2_700), w.deadlineMs());
}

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
    /// Set once `watchBrowser` has been called; the browser's pid is owned by `browser_waiter`.
    browser_pid: ?platform.process.Pid = null,
    /// Blocked on the browser's pid; reaps it. Joined in `deinit`.
    browser_waiter: ?platform.process.ExitWaiter = null,
    /// Stored by the waiter thread when the browser has exited.
    browser_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_watch: ExitWatch = .{},
    /// Per-instance callback slot (isolates native callbacks across daemon apps).
    callback_slot: ?usize = null,
    /// Set by `stopWorker()` (used in daemon mode) to exit `waitForNativeCall()`.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// True in daemon mode. The waiter no longer reads it: a daemon bridge has no
    /// `browser_pid`, so it only ever stops through `stopWorker`.
    managed_lifecycle: bool = false,
    /// True when driven by the daemon's single-threaded `poll()` event loop.
    event_loop_mode: bool = false,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    outbound_lock: sync.Mutex = .{},
    outbound_frames: std.ArrayList(OutboundFrame) = .empty,
    pending_async_conn: std.AutoHashMap(u32, u64),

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
            .pending_async_conn = std.AutoHashMap(u32, u64).init(allocator),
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

    pub fn setEventLoopNotifier(self: *BridgeServer, ctx: ?*anyopaque, callback: ?*const fn (ctx: ?*anyopaque) void) void {
        self.event_loop_mode = (callback != null);
        self.notify_ctx = ctx;
        self.notify_fn = callback;
    }

    fn notifyEventLoop(self: *BridgeServer) void {
        if (self.notify_fn) |f| f(self.notify_ctx);
    }

    pub fn enqueueOutbound(self: *BridgeServer, conn_id: u64, frame: []const u8) void {
        const copy = self.allocator.dupe(u8, frame) catch return;
        self.outbound_lock.lock();
        self.outbound_frames.append(self.allocator, .{ .conn_id = conn_id, .data = copy }) catch {
            self.outbound_lock.unlock();
            self.allocator.free(copy);
            return;
        };
        self.outbound_lock.unlock();
        self.notifyEventLoop();
    }

    pub fn drainOutboundFrames(self: *BridgeServer, out: *std.ArrayList(OutboundFrame)) void {
        self.outbound_lock.lock();
        defer self.outbound_lock.unlock();
        if (self.outbound_frames.items.len == 0) return;
        out.appendSlice(self.allocator, self.outbound_frames.items) catch return;
        self.outbound_frames.clearRetainingCapacity();
    }

    pub fn drainQueuedMessages(self: *BridgeServer, out: *std.ArrayList(QueuedMessage)) void {
        self.queued_lock.lock();
        defer self.queued_lock.unlock();
        if (self.queued_messages.items.len == 0) return;
        out.appendSlice(self.allocator, self.queued_messages.items) catch return;
        self.queued_messages.clearRetainingCapacity();
    }

    pub fn removeEventLoopConn(self: *BridgeServer, conn_id: u64) void {
        self.pending_async_lock.lock();
        defer self.pending_async_lock.unlock();
        var to_remove: std.ArrayList(u32) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.pending_async_conn.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* == conn_id) {
                to_remove.append(self.allocator, kv.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |tok| {
            _ = self.pending_async_conn.remove(tok);
        }
    }

    fn sendAckEventLoop(self: *BridgeServer, conn_id: u64, token: u32) void {
        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = StatusOk,
            .flags = 0,
        };
        self.enqueueOutbound(conn_id, std.mem.asBytes(&header));
    }

    fn sendErrorEventLoop(self: *BridgeServer, conn_id: u64, token: u32, message: []const u8) void {
        const frame = self.allocator.alloc(u8, @sizeOf(BridgeFrameHeader) + message.len) catch return;
        defer self.allocator.free(frame);
        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = StatusError,
            .flags = 0,
        };
        @memcpy(frame[0..@sizeOf(BridgeFrameHeader)], std.mem.asBytes(&header));
        @memcpy(frame[@sizeOf(BridgeFrameHeader)..], message);
        self.enqueueOutbound(conn_id, frame);
    }

    fn sendResultEventLoop(self: *BridgeServer, conn_id: u64, token: u32, status: u16, payload: []const u8) void {
        var flags: u16 = 0;
        var final_payload = payload;
        var compressed_buf: ?[]u8 = null;
        defer if (compressed_buf) |b| self.allocator.free(b);

        if (payload.len > CompressionThreshold) {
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

        const frame = self.allocator.alloc(u8, @sizeOf(BridgeFrameHeader) + final_payload.len) catch return;
        defer self.allocator.free(frame);
        const header = BridgeFrameHeader{
            .token = token,
            .status_or_id = status,
            .flags = flags,
        };
        @memcpy(frame[0..@sizeOf(BridgeFrameHeader)], std.mem.asBytes(&header));
        @memcpy(frame[@sizeOf(BridgeFrameHeader)..], final_payload);
        self.enqueueOutbound(conn_id, frame);
    }

    /// Process one incoming binary bridge frame from the daemon event loop.
    /// Takes ownership of `msg_data`.
    pub fn handleEventLoopFrame(self: *BridgeServer, conn_id: u64, msg_data: []u8) void {
        if (msg_data.len < @sizeOf(BridgeFrameHeader)) {
            self.allocator.free(msg_data);
            return;
        }
        const header_ptr: *const BridgeFrameHeader = @ptrCast(@alignCast(msg_data[0..@sizeOf(BridgeFrameHeader)].ptr));
        const token = header_ptr.token;
        const fn_id = header_ptr.status_or_id;
        const flags = header_ptr.flags;
        const payload = msg_data[@sizeOf(BridgeFrameHeader)..];

        if ((flags & FlagMessage) != 0) {
            if (payload.len >= 2) {
                var topic_len: u16 = undefined;
                @memcpy(std.mem.asBytes(&topic_len), payload[0..2]);
                if (2 + topic_len <= payload.len) {
                    const topic = payload[2 .. 2 + topic_len];
                    const body = payload[2 + topic_len ..];
                    if (std.mem.eql(u8, topic, "_aerogel/installer/install")) {
                        if (self.install_handler) |h| h.callback(h.ctx);
                    } else if (std.mem.eql(u8, topic, "_aerogel/installer/uninstall")) {
                        if (self.uninstall_handler) |h| h.callback(h.ctx);
                    }
                    self.native_lock.lock();
                    if (self.native) |nat| _ = nat.trySendMessageToNative(topic, body);
                    self.native_lock.unlock();
                }
            }
            self.sendAckEventLoop(conn_id, token);
            self.allocator.free(msg_data);
            return;
        }

        if (!self.hasFunctions()) {
            self.sendErrorEventLoop(conn_id, token, "No native capabilities loaded");
            self.allocator.free(msg_data);
            return;
        }

        const fns_list = self.functionList(self.allocator) catch {
            self.sendErrorEventLoop(conn_id, token, "Failed to enumerate functions");
            self.allocator.free(msg_data);
            return;
        };
        defer self.allocator.free(fns_list);

        if (fn_id >= fns_list.len) {
            self.sendErrorEventLoop(conn_id, token, "Unknown function id");
            self.allocator.free(msg_data);
            return;
        }
        const target_fn = fns_list[fn_id];
        if (!self.functionAllowed(target_fn.name)) {
            log_mod.logger.warn("Bridge: permission denied for function '{s}'", .{target_fn.name});
            self.sendErrorEventLoop(conn_id, token, "Permission denied for function");
            self.allocator.free(msg_data);
            return;
        }

        if (target_fn.is_async) {
            self.pending_async_lock.lock();
            self.pending_async_conn.put(token, conn_id) catch {
                self.pending_async_lock.unlock();
                self.sendErrorEventLoop(conn_id, token, "Failed to register async call");
                self.allocator.free(msg_data);
                return;
            };
            self.pending_async_lock.unlock();
        }

        const req = NativeCallRequest{
            .token = token,
            .fn_id = fn_id,
            .is_async = target_fn.is_async,
            .payload = payload,
            .msg_data = msg_data,
            .ws = null,
            .conn_id = conn_id,
        };
        self.native_work_lock.lock(self.io) catch {
            if (target_fn.is_async) {
                self.pending_async_lock.lock();
                _ = self.pending_async_conn.remove(token);
                self.pending_async_lock.unlock();
            }
            self.sendErrorEventLoop(conn_id, token, "Failed to dispatch native call");
            self.allocator.free(msg_data);
            return;
        };
        self.native_work_queue.append(req) catch {
            self.native_work_lock.unlock(self.io);
            if (target_fn.is_async) {
                self.pending_async_lock.lock();
                _ = self.pending_async_conn.remove(token);
                self.pending_async_lock.unlock();
            }
            self.sendErrorEventLoop(conn_id, token, "Failed to dispatch native call");
            self.allocator.free(msg_data);
            return;
        };
        self.native_work_lock.unlock(self.io);
        self.native_work_cond.signal(self.io);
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

    pub fn stopWorker(self: *BridgeServer) void {
        self.stopping.store(true, .release);
        self.native_work_lock.lock(self.io) catch {
            self.native_work_cond.broadcast(self.io);
            return;
        };
        self.native_work_cond.broadcast(self.io);
        self.native_work_lock.unlock(self.io);
    }

    pub fn connectionCount(self: *BridgeServer) usize {
        self.connections_lock.lock();
        defer self.connections_lock.unlock();
        return self.connections.items.len;
    }

    /// Start blocking on the browser's exit. The browser exiting (and every page
    /// connecting or disconnecting) wakes `waitForNativeCall`; nothing polls.
    pub fn watchBrowser(self: *BridgeServer, pid: platform.process.Pid) !void {
        if (self.browser_waiter != null) return error.AlreadyWatching;
        self.browser_waiter = try platform.process.ExitWaiter.start(pid, self, onBrowserExit);
        self.browser_pid = pid;
    }

    fn onBrowserExit(ctx: *anyopaque) void {
        const self: *BridgeServer = @ptrCast(@alignCast(ctx));
        self.browser_exited.store(true, .release);
        self.wakeWaiter();
    }

    /// Wake `waitForNativeCall` so it re-checks its state. Takes the queue lock,
    /// so a waiter between its check and its wait cannot miss the signal.
    fn wakeWaiter(self: *BridgeServer) void {
        self.native_work_lock.lock(self.io) catch {
            self.native_work_cond.broadcast(self.io);
            return;
        };
        self.native_work_cond.broadcast(self.io);
        self.native_work_lock.unlock(self.io);
    }

    /// Blocks until a native call is queued (returns it), or until the bridge
    /// should stop: `stopWorker` was called, or standalone mode has seen the
    /// browser exit with no page connected for the grace period. The wait is
    /// untimed, except while a grace deadline is pending.
    pub fn waitForNativeCall(self: *BridgeServer) ?NativeCallRequest {
        self.native_work_lock.lock(self.io) catch return null;
        while (self.native_work_queue.items.len == 0) {
            if (self.stopping.load(.acquire)) {
                self.native_work_lock.unlock(self.io);
                return null;
            }
            if (self.browser_waiter != null) {
                const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
                const clients = self.connectionCount();
                const exited = self.browser_exited.load(.acquire);
                if (self.exit_watch.shouldExit(now, exited, clients)) {
                    log_mod.logger.info("Browser process exited and no window is connected, shutting down", .{});
                    self.native_work_lock.unlock(self.io);
                    return null;
                }
                if (self.exit_watch.deadlineMs()) |deadline| {
                    // Only a pending grace period needs a timed wait.
                    const wait_ms = @max(deadline - now, 1);
                    self.native_work_cond.waitTimeout(self.io, &self.native_work_lock, .{
                        .duration = .{
                            .raw = .{ .nanoseconds = wait_ms * std.time.ns_per_ms },
                            .clock = .awake,
                        },
                    }) catch {};
                    continue;
                }
            }
            self.native_work_cond.waitUncancelable(self.io, &self.native_work_lock);
        }
        const req = self.native_work_queue.orderedRemove(0);
        self.native_work_lock.unlock(self.io);
        return req;
    }

    pub fn executeNativeCall(self: *BridgeServer, req: NativeCallRequest) void {
        defer self.allocator.free(req.msg_data);

        const use_ev = (req.conn_id != 0 and req.ws == null);
        const reply_err = struct {
            fn send(br: *BridgeServer, r: NativeCallRequest, ev: bool, msg: []const u8) void {
                if (ev) br.sendErrorEventLoop(r.conn_id, r.token, msg) else if (r.ws) |w| br.sendError(w, r.token, msg) catch {};
            }
        }.send;

        if (!self.hasFunctions()) {
            reply_err(self, req, use_ev, "No native capabilities loaded");
            return;
        }
        const native_count = self.nativeFunctionCount();

        if (req.is_async) {
            const nat = self.native orelse {
                reply_err(self, req, use_ev, "Async function not found");
                return;
            };
            const async_offset = nat.functions.items.len;
            if (req.fn_id < async_offset) {
                reply_err(self, req, use_ev, "Invalid async function id");
                return;
            }
            const async_idx = req.fn_id - async_offset;
            if (async_idx >= nat.async_functions.items.len) {
                reply_err(self, req, use_ev, "Async function not found");
                return;
            }
            const af = nat.async_functions.items[async_idx];
            const in_ptr: [*]const u8 = if (req.payload.len > 0) req.payload.ptr else @ptrFromInt(0x1);
            af.func(in_ptr, @intCast(req.payload.len), req.token);
        } else {
            if (req.fn_id >= native_count) {
                // Built-in filesystem function; its id is after every native one.
                const b = self.builtin orelse {
                    reply_err(self, req, use_ev, "Unknown function id");
                    return;
                };
                const bi = req.fn_id - native_count;
                if (bi >= builtin_fs_mod.function_names.len) {
                    reply_err(self, req, use_ev, "Unknown function id");
                    return;
                }
                const out = b.call(builtin_fs_mod.function_names[bi], req.payload, self.allocator) catch |err| {
                    reply_err(self, req, use_ev, @errorName(err));
                    return;
                };
                defer self.allocator.free(out);
                if (use_ev) {
                    self.sendResultEventLoop(req.conn_id, req.token, StatusOk, out);
                } else if (req.ws) |w| {
                    self.sendResult(w, req.token, StatusOk, out) catch {};
                }
                return;
            }

            const nat = self.native orelse {
                reply_err(self, req, use_ev, "No native capabilities loaded");
                return;
            };
            const fns_list = nat.allFunctions(self.allocator) catch {
                reply_err(self, req, use_ev, "Failed to enumerate functions");
                return;
            };
            defer self.allocator.free(fns_list);

            if (req.fn_id >= fns_list.len) {
                reply_err(self, req, use_ev, "Unknown function id");
                return;
            }
            const target_fn = fns_list[req.fn_id];

            const raw_res = nat.callRaw(target_fn.name, req.payload) catch |err| {
                reply_err(self, req, use_ev, @errorName(err));
                return;
            };
            if (raw_res.ptr == null) {
                reply_err(self, req, use_ev, "Native function returned null pointer");
                return;
            }
            const out_bytes = @as([*]const u8, @ptrCast(raw_res.ptr.?))[0..raw_res.len];
            if (use_ev) {
                self.sendResultEventLoop(req.conn_id, req.token, StatusOk, out_bytes);
            } else if (req.ws) |w| {
                self.sendResult(w, req.token, StatusOk, out_bytes) catch {};
            }
            nat.freeOutput(raw_res.ptr);
        }
    }

    pub fn installHostApi(self: *BridgeServer) void {
        if (self.native) |nat| {
            if (self.callback_slot == null) {
                self.callback_slot = allocateBridgeSlot(self);
            }
            if (self.callback_slot) |slot| {
                nat.installHostApi(.{
                    .publish_blob = @ptrCast(slot_publish_blob_cbs[slot]),
                    .send_message = @ptrCast(slot_send_message_cbs[slot]),
                    .async_result = @ptrCast(slot_async_result_cbs[slot]),
                    .grant_file = @ptrCast(slot_grant_file_cbs[slot]),
                    .revoke_file = @ptrCast(slot_revoke_file_cbs[slot]),
                });
            } else {
                log_mod.logger.warn("Bridge: all {d} callback slots in use; falling back to global_bridge", .{MaxBridgeSlots});
                nat.installHostApi(.{
                    .publish_blob = @ptrCast(&publishBlobCallback),
                    .send_message = @ptrCast(&sendMessageCallback),
                    .async_result = @ptrCast(&asyncResultCallback),
                    .grant_file = @ptrCast(&grantFileCallback),
                    .revoke_file = @ptrCast(&revokeFileCallback),
                });
            }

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
        self.stopWorker();
        // The waiter thread holds `self`: stop it before freeing anything. A
        // browser still running here is one we launched for this window, so it
        // is asked to exit; the waiter reaps it and then returns.
        if (self.browser_waiter) |*w| {
            if (self.browser_pid) |pid| {
                if (!self.browser_exited.load(.acquire)) platform.process.terminate(pid);
            }
            w.join();
            self.browser_waiter = null;
        }
        if (global_bridge == self) {
            global_bridge = null;
        }
        releaseBridgeSlot(self.callback_slot, self);
        self.callback_slot = null;

        self.closeAllConnections();

        // Drain any unexecuted queued native requests to avoid leaking msg_data.
        self.native_work_lock.lock(self.io) catch {};
        for (self.native_work_queue.items) |req| {
            self.allocator.free(req.msg_data);
        }
        self.native_work_queue.deinit();
        self.native_work_lock.unlock(self.io);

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
        self.pending_async_conn.deinit();
        self.pending_async_lock.unlock();

        self.outbound_lock.lock();
        for (self.outbound_frames.items) |f| self.allocator.free(f.data);
        self.outbound_frames.deinit(self.allocator);
        self.outbound_lock.unlock();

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

    fn hasFunctions(self: *const BridgeServer) bool {
        return self.native != null or self.builtin != null;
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
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var fn_manifests = std.array_list.Managed(FunctionManifest).init(arena_alloc);
        var msg_manifests = std.array_list.Managed(MessageManifest).init(arena_alloc);

        const fns_list = try self.functionList(arena_alloc);
        for (fns_list) |f| {
            if (!self.functionAllowed(f.name)) continue;
            try fn_manifests.append(.{
                .id = @intCast(f.id),
                .name = f.name,
                .inputType = f.inputType,
                .outputType = f.outputType,
                .async = f.is_async,
            });
        }

        if (self.native) |nat| {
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
        self.queued_messages.append(.{ .topic = t, .data = d }) catch {
            self.queued_lock.unlock();
            self.allocator.free(t);
            self.allocator.free(d);
            return;
        };
        const qlen = self.queued_messages.items.len;
        self.queued_lock.unlock();
        self.notifyEventLoop();
        log_mod.logger.debug("enqueue topic='{s}' topic_len={d} data_len={d} queue={d}", .{ t, t.len, d.len, qlen });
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
        if (self.event_loop_mode) {
            self.pending_async_lock.lock();
            const conn_opt = self.pending_async_conn.fetchRemove(token);
            self.pending_async_lock.unlock();
            if (conn_opt) |kv| {
                const slice: []const u8 = if (data_ptr != null and len > 0)
                    @as([*]const u8, @ptrCast(data_ptr.?))[0..len]
                else
                    &[_]u8{};
                if (data_ptr == null) {
                    self.sendErrorEventLoop(kv.value, token, "async call returned no data");
                } else {
                    self.sendResultEventLoop(kv.value, token, StatusOk, slice);
                }
                if (data_ptr != null and self.native != null) {
                    self.native.?.freeOutput(@constCast(data_ptr));
                }
            }
            return;
        }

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
        self.wakeWaiter();

        defer {
            self.connections_lock.lock();
            for (self.connections.items, 0..) |item, i| {
                if (item == ws) {
                    _ = self.connections.swapRemove(i);
                    break;
                }
            }
            self.connections_lock.unlock();
            self.wakeWaiter();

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

            if (!self.hasFunctions()) {
                self.sendError(ws, token, "No native capabilities loaded") catch {};
                self.allocator.free(msg.data);
                continue;
            }

            const fns_list = self.functionList(self.allocator) catch {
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

            if (!self.functionAllowed(target_fn.name)) {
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

test "bridge: callback slots isolate messages across multiple bridges" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const br_a = try BridgeServer.init(alloc, io, null, "http://app-a.localhost:5000", null);
    defer br_a.deinit();
    const br_b = try BridgeServer.init(alloc, io, null, "http://app-b.localhost:5000", null);
    defer br_b.deinit();

    const slot_a = allocateBridgeSlot(br_a).?;
    br_a.callback_slot = slot_a;
    const slot_b = allocateBridgeSlot(br_b).?;
    br_b.callback_slot = slot_b;
    try std.testing.expect(slot_a != slot_b);

    slot_send_message_cbs[slot_a]("topic_a", "hello_a", 7);
    slot_send_message_cbs[slot_b]("topic_b", "hello_b", 7);

    br_a.queued_lock.lock();
    const a_len = br_a.queued_messages.items.len;
    const a_topic = if (a_len > 0) br_a.queued_messages.items[0].topic else "";
    br_a.queued_lock.unlock();

    br_b.queued_lock.lock();
    const b_len = br_b.queued_messages.items.len;
    const b_topic = if (b_len > 0) br_b.queued_messages.items[0].topic else "";
    br_b.queued_lock.unlock();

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
    try std.testing.expect(br.browser_exited.load(.acquire));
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
