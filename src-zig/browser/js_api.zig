const std = @import("std");
const runtime_js = @embedFile("aerogel_js");

const shim_js = @embedFile("shim.js");

pub fn buildJSApiSourceWithLaunch(
    allocator: std.mem.Allocator,
    bridge_url: []const u8,
    bridge_origin: []const u8,
    bridge_token: ?[]const u8,
    launch_args_json: ?[]const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}\n{s}({{token:{f},url:{f},origin:{f},launchArgs:{s}}});\n", .{
        runtime_js,
        shim_js,
        std.json.fmt(bridge_token orelse "", .{}),
        std.json.fmt(bridge_url, .{}),
        std.json.fmt(bridge_origin, .{}),
        launch_args_json orelse "null",
    });
}
