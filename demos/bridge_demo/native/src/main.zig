const std = @import("std");
const aerogel = @import("aerogel");

/// Disable Zig's per-thread 256 KB signal-stack TLS buffer. In a shared
/// library this becomes a 256 KB .tdata/TLS block copied per thread.
pub const std_options: std.Options = .{ .signal_stack_size = null };

pub const ParentInfo = extern struct {
    first_name: aerogel.String,
    last_name: aerogel.String,
};

pub const ChildInfo = extern struct {
    age: i32,
    parent: ParentInfo,
};

pub const PackingTest = extern struct {
    value: i32,
    name: aerogel.String,
    is_active: bool,
    child: ChildInfo,
    numbers: aerogel.Array(i32),
};

pub const DetailsInfo = extern struct {
    description: aerogel.String,
    is_valid: bool,
};

pub const ExtraInfo = extern struct {
    id: i32,
    details: DetailsInfo,
};

pub const UnpackInput = extern struct {
    name: aerogel.String,
};

pub const UnpackResult = extern struct {
    reply: aerogel.String,
    result: i32,
    value: f32,
    extra_info: ExtraInfo,
};

pub const HelloInput = extern struct {
    name: aerogel.String,
};

pub const HelloOutput = extern struct {
    reply: aerogel.String,
    result: i32,
};

fn testPacking(arena: *aerogel.Arena, input: *const PackingTest, raw_in: []const u8) !void {
    _ = arena;
    const name = input.name.slice(raw_in);
    const p_first = input.child.parent.first_name.slice(raw_in);
    const p_last = input.child.parent.last_name.slice(raw_in);
    const numbers = input.numbers.slice(raw_in);
    std.debug.print("[NATIVE ZIG] PackingTest: value={d}, name={s}, active={}, child.age={d}, parent={s} {s}, numbers={any}\n", .{
        input.value, name, input.is_active, input.child.age, p_first, p_last, numbers,
    });
}

fn testUnpacking(arena: *aerogel.Arena, input: *const UnpackInput, raw_in: []const u8) !UnpackResult {
    const name = input.name.slice(raw_in);
    std.debug.print("[NATIVE ZIG] Unpacking Test: Name={s}\n", .{name});
    return .{
        .reply = try arena.string("Hello from pure Zig native library!"),
        .result = 123,
        .value = 3.14159,
        .extra_info = .{
            .id = 456,
            .details = .{
                .description = try arena.string("extra info from Zig"),
                .is_valid = true,
            },
        },
    };
}

fn hello(arena: *aerogel.Arena, input: *const HelloInput, raw_in: []const u8) !HelloOutput {
    const name = input.name.slice(raw_in);
    std.debug.print("[NATIVE ZIG] Hello called with name: {s}\n", .{name});
    var buf: [128]u8 = undefined;
    const greeting = try std.fmt.bufPrint(&buf, "Hello {s}, greetings from Zig!", .{name});
    return .{
        .reply = try arena.string(greeting),
        .result = 42,
    };
}

fn onMessage(topic: [:0]const u8, data: []const u8) void {
    std.debug.print("[NATIVE ZIG] Received message on topic '{s}': {s}\n", .{ topic, data });
}


// Declare exports: comptime reference pulls all C-exported symbols into the binary.
// (pub usingnamespace was removed in Zig 0.14+; use comptime { _ = X; } instead.)
const _aerogel_exports = aerogel.exportLibrary(.{
    .functions = .{
        aerogel.fnDef("test_packing", testPacking),
        aerogel.fnDef("test_unpacking", testUnpacking),
        aerogel.fnDef("hello", hello),
    },
    .on_message = onMessage,
});
comptime {
    _ = _aerogel_exports;
}

