const subject = @import("../../src-zig/net/ws_frame.zig");
const std = @import("std");
const Opcode = subject.Opcode;
const max_message_bytes = subject.max_message_bytes;
const max_header_bytes = subject.max_header_bytes;
const encodeHeader = subject.encodeHeader;
const applyMask = subject.applyMask;
const Decoder = subject.Decoder;

test "ws_frame: fragmented masked message with a ping between, one byte at a time" {
    const a = std.testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    const key = [4]u8{ 1, 2, 3, 4 };
    const big: []const u8 = &@as([300]u8, @splat('x'));
    for ([_]struct { Opcode, bool, []const u8 }{
        .{ Opcode.text, false, "hello " },
        .{ Opcode.ping, true, "p" },
        .{ Opcode.continuation, true, big },
    }) |frame| {
        var buf: [max_header_bytes]u8 = undefined;
        const header = encodeHeader(&buf, frame[0], frame[2].len, key);
        const at = wire.items.len;
        try wire.appendSlice(a, header);
        if (!frame[1]) wire.items[at] &= 0x7f;
        const payload_at = wire.items.len;
        try wire.appendSlice(a, frame[2]);
        applyMask(wire.items[payload_at..], key, 0);
    }

    var decoder: Decoder = .{};
    defer decoder.deinit(a);
    var seen: usize = 0;
    for (wire.items) |byte| {
        try decoder.feed(a, &.{byte});
        while (try decoder.next(a)) |msg| {
            defer a.free(msg.data);
            if (seen == 0) {
                try std.testing.expectEqual(Opcode.ping, msg.opcode);
            } else {
                try std.testing.expectEqualStrings("hello " ++ big, msg.data);
            }
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "ws_frame: rejects oversized and out-of-order frames" {
    const a = std.testing.allocator;
    var buf: [max_header_bytes]u8 = undefined;
    var decoder: Decoder = .{};
    defer decoder.deinit(a);
    try decoder.feed(a, encodeHeader(&buf, .binary, max_message_bytes + 1, null));
    try std.testing.expectError(error.MessageTooLarge, decoder.next(a));

    var stray: Decoder = .{};
    defer stray.deinit(a);
    try stray.feed(a, encodeHeader(&buf, .continuation, 0, null));
    try std.testing.expectError(error.InvalidFrame, stray.next(a));
}
