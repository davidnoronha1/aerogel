//! The function and message manifest.

const std = @import("std");
const BridgeServer = @import("bridge.zig").BridgeServer;
const caller = @import("caller.zig");
const message = @import("../protocol/message.zig");

pub const FunctionManifest = struct {
    /// For binary calls. A function whose `inputType` is `json` is called by name.
    id: ?u16 = null,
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
    /// A loaded library exports `__aerogel_on_message`.
    listens: bool,
    popoutHeight: ?u31 = null,
    functions: []const FunctionManifest,
    messages: []const MessageManifest,
    /// The latest value of every channel, by name.
    channels: message.Raw,
};

/// The reply to a page's `aerogel.hello`: the functions it may call and
/// the layout of their messages. Caller frees.
pub fn build(self: *BridgeServer, id: ?u32) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var fn_manifests = std.array_list.Managed(FunctionManifest).init(arena_alloc);
    var msg_manifests = std.array_list.Managed(MessageManifest).init(arena_alloc);

    const fns_list = try caller.listFunctions(arena_alloc, self.natives, self.builtin);
    for (fns_list) |f| {
        if (!self.functionAllowed(f.name)) continue;
        try fn_manifests.append(.{
            .id = if (std.mem.eql(u8, f.inputType, "json")) null else @intCast(f.id),
            .name = f.name,
            .inputType = f.inputType,
            .outputType = f.outputType,
            .async = f.is_async,
        });
    }

    if (self.capabilities) |capabilities| {
        var i: usize = 0;
        while (capabilities.function(i)) |function| : (i += 1) {
            const name = try function.name(arena_alloc);
            if (!self.functionAllowed(name)) continue;
            try fn_manifests.append(.{
                .name = name,
                .inputType = "json",
                .outputType = "",
                .async = false,
            });
        }
    }

    // The schema is one flat list of message structs, so two libraries that
    // export the same struct name would silently collide in the page's
    // `AEROGEL.compileSchema`.
    var seen_messages = std.StringHashMap(void).init(arena_alloc);
    for (self.natives) |nat| {
        for (nat.messages.items) |m| {
            if (seen_messages.contains(m.name)) return error.DuplicateMessageType;
            try seen_messages.put(m.name, {});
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
        .listens = self.nativeListens(),
        .popoutHeight = if (self.popout_window) |w| w.popoutHeight() else null,
        .functions = fn_manifests.items,
        .messages = msg_manifests.items,
        .channels = if (self.capabilities) |c| .{ .text = try c.channels.all(arena_alloc) } else .{ .text = "{}" },
    };

    return message.result(self.allocator, id, manifest);
}
