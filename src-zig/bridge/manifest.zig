//! The function and message manifest.

const std = @import("std");
const BridgeServer = @import("bridge.zig").BridgeServer;
const caller = @import("caller.zig");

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

pub const Listeners = struct {
    /// The native library exports `__aerogel_on_message`.
    native: bool,
    /// The host handles the `_aerogel/installer/*` topics.
    installer: bool,
};

pub const Manifest = struct {
    listens: Listeners,
    popoutHeight: ?u31 = null,
    functions: []const FunctionManifest,
    messages: []const MessageManifest,
    /// The latest value of every channel, by name.
    channels: RawJson,
};

const RawJson = struct {
    text: []const u8,

    pub fn jsonStringify(self: RawJson, json: anytype) !void {
        try json.print("{s}", .{self.text});
    }
};

/// The JSON sent to a page after it authenticates: the functions it may call and
/// the layout of their messages. Caller frees.
pub fn build(self: *BridgeServer) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var fn_manifests = std.array_list.Managed(FunctionManifest).init(arena_alloc);
    var msg_manifests = std.array_list.Managed(MessageManifest).init(arena_alloc);

    const fns_list = try caller.listFunctions(arena_alloc, self.native, self.builtin);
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

    if (self.capabilities) |capabilities| {
        const first = fns_list.len;
        var i: usize = 0;
        while (capabilities.function(i)) |function| : (i += 1) {
            const name = try function.name(arena_alloc);
            if (!self.functionAllowed(name)) continue;
            try fn_manifests.append(.{
                .id = @intCast(first + i),
                .name = name,
                .inputType = "json",
                .outputType = "",
                .async = false,
            });
        }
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
        .listens = self.listeners(),
        .popoutHeight = if (self.popout_window) |w| w.popoutHeight() else null,
        .functions = fn_manifests.items,
        .messages = msg_manifests.items,
        .channels = if (self.capabilities) |c| .{ .text = try c.channels.all(arena_alloc) } else .{ .text = "{}" },
    };

    return std.json.Stringify.valueAlloc(self.allocator, manifest, .{});
}
