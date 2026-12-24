const subject = @import("../../src-zig/daemon/protocol.zig");
const std = @import("std");
const Command = subject.Command;
const EnvEntry = subject.EnvEntry;
const LaunchFile = subject.LaunchFile;
const Request = subject.Request;
const parseRequest = subject.parseRequest;
const PingResponse = subject.PingResponse;
const ListResponse = subject.ListResponse;
const LaunchResponse = subject.LaunchResponse;
const ErrorResponse = subject.ErrorResponse;
const ClientResponse = subject.ClientResponse;
const encodeLine = subject.encodeLine;
const encodeLaunchRequest = subject.encodeLaunchRequest;
const collectEnvSubset = subject.collectEnvSubset;

test "protocol: parse ping/list/shutdown" {
    const alloc = std.testing.allocator;
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"ping\"}\n");
        defer r.deinit();
        try std.testing.expectEqual(Command.ping, r.command);
    }
    {
        var r = try parseRequest(alloc, "  {\"v\":1,\"cmd\":\"list\"}  ");
        defer r.deinit();
        try std.testing.expectEqual(Command.list, r.command);
    }
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"shutdown\"}");
        defer r.deinit();
        try std.testing.expectEqual(Command.shutdown, r.command);
    }
}

test "protocol: parse launch request with args, env, and file grants" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"v":1,"cmd":"launch","configPath":"/apps/pdf/aerogel.cfg.json","argv":["/tmp/a.pdf"],"cwd":"/tmp","env":{"LANG":"en_US.UTF-8"},"instanceKey":"/tmp/a.pdf","files":[{"path":"/tmp/a.pdf","read":true,"write":true}]}
    ;
    var r = try parseRequest(alloc, raw);
    defer r.deinit();
    try std.testing.expectEqual(Command.launch, r.command);
    try std.testing.expectEqualStrings("/apps/pdf/aerogel.cfg.json", r.value().configPath.?);
    try std.testing.expectEqualStrings("/tmp", r.value().cwd.?);
    try std.testing.expectEqualStrings("/tmp/a.pdf", r.value().argv.?[0]);
    try std.testing.expectEqualStrings("/tmp/a.pdf", r.value().instanceKey.?);
    try std.testing.expectEqualStrings("en_US.UTF-8", r.value().env.?.map.get("LANG").?);
    const files = r.value().files.?;
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("/tmp/a.pdf", files[0].path);
    try std.testing.expect(files[0].read);
    try std.testing.expect(files[0].write);
}

test "protocol: encodeLaunchRequest round-trips cleanly" {
    const alloc = std.testing.allocator;
    const argv = [_][]const u8{ "file1.pdf", "--page=2" };
    const env = [_]EnvEntry{.{ .key = "DISPLAY", .value = ":0" }};
    const files = [_]LaunchFile{.{ .path = "/home/u/file1.pdf", .read = true, .write = false }};
    const line = try encodeLaunchRequest(alloc, "/x/aerogel.cfg.json", null, null, &argv, "/home/u", &env, null, &files);
    defer alloc.free(line);

    try std.testing.expect(line[line.len - 1] == '\n');
    var parsed = try parseRequest(alloc, line);
    defer parsed.deinit();
    try std.testing.expectEqual(Command.launch, parsed.command);
    try std.testing.expectEqualStrings("/x/aerogel.cfg.json", parsed.value().configPath.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.value().argv.?.len);
    try std.testing.expectEqualStrings("--page=2", parsed.value().argv.?[1]);
    try std.testing.expectEqualStrings(":0", parsed.value().env.?.map.get("DISPLAY").?);
    try std.testing.expectEqualStrings("/home/u/file1.pdf", parsed.value().files.?[0].path);
    try std.testing.expect(!parsed.value().files.?[0].write);
}

test "protocol: rejects bad version, unknown command, missing launch target, empty, invalid json" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.EmptyMessage, parseRequest(alloc, "   \n"));
    try std.testing.expectError(error.InvalidJson, parseRequest(alloc, "{not json"));
    try std.testing.expectError(error.UnsupportedVersion, parseRequest(alloc, "{\"v\":2,\"cmd\":\"ping\"}"));
    try std.testing.expectError(error.UnknownCommand, parseRequest(alloc, "{\"v\":1,\"cmd\":\"bogus\"}"));
    try std.testing.expectError(error.MissingLaunchTarget, parseRequest(alloc, "{\"v\":1,\"cmd\":\"launch\"}"));
    try std.testing.expectError(error.MissingLaunchTarget, parseRequest(alloc, "{\"v\":1,\"cmd\":\"launch\",\"configPath\":\"\"}"));
    try std.testing.expectError(error.MissingTargetId, parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\"}"));
    try std.testing.expectError(error.MissingTargetId, parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\",\"targetId\":\"\"}"));
    try std.testing.expectError(error.MissingUrl, parseRequest(alloc, "{\"v\":1,\"cmd\":\"window\"}"));
    try std.testing.expectError(error.MissingUrl, parseRequest(alloc, "{\"v\":1,\"cmd\":\"window\",\"url\":\"\"}"));
    {
        var r = try parseRequest(alloc, "{\"v\":1,\"cmd\":\"close\",\"targetId\":\"PAGE-1\"}");
        defer r.deinit();
        try std.testing.expectEqual(Command.close, r.command);
        try std.testing.expectEqualStrings("PAGE-1", r.value().targetId.?);
    }
    {
        const line = try encodeLine(alloc, Request{ .cmd = "window", .url = "http://localhost:12345/page.html" });
        defer alloc.free(line);
        var r = try parseRequest(alloc, line);
        defer r.deinit();
        try std.testing.expectEqual(Command.window, r.command);
        try std.testing.expectEqualStrings("http://localhost:12345/page.html", r.value().url.?);
    }
}

test "protocol: encodeLine formats error and ping responses" {
    const alloc = std.testing.allocator;
    const err_line = try encodeLine(alloc, ErrorResponse{ .code = "bad_request", .@"error" = "nope" });
    defer alloc.free(err_line);
    const parsed = try std.json.parseFromSlice(ClientResponse, alloc, err_line, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.ok);
    try std.testing.expectEqualStrings("bad_request", parsed.value.code.?);
    try std.testing.expectEqualStrings("nope", parsed.value.@"error".?);
}

test "protocol: collectEnvSubset filters non-allowlisted vars" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("LANG", "C.UTF-8");
    try env.put("AWS_SECRET_ACCESS_KEY", "should-not-leak");
    try env.put("CUSTOM_FLAG", "yes");

    const subset = try collectEnvSubset(alloc, &env, &.{"CUSTOM_FLAG"});
    defer alloc.free(subset);

    var saw_lang = false;
    var saw_custom = false;
    var saw_secret = false;
    for (subset) |e| {
        if (std.mem.eql(u8, e.key, "LANG")) saw_lang = true;
        if (std.mem.eql(u8, e.key, "CUSTOM_FLAG")) saw_custom = true;
        if (std.mem.eql(u8, e.key, "AWS_SECRET_ACCESS_KEY")) saw_secret = true;
    }
    try std.testing.expect(saw_lang);
    try std.testing.expect(saw_custom);
    try std.testing.expect(!saw_secret);
}

test "protocol: browserWrapper and windowIdentity are optional and backward compatible" {
    const alloc = std.testing.allocator;

    // Without optional fields -> omitted on wire
    {
        const ping_line = try encodeLine(alloc, PingResponse{
            .pid = 42,
            .port = 21000,
            .browserAlive = false,
            .apps = 0,
            .windows = 0,
            .idleExitMs = 300000,
            .uptimeMs = 10,
        });
        defer alloc.free(ping_line);
        try std.testing.expect(std.mem.indexOf(u8, ping_line, "browserWrapper") == null);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, ping_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserWrapper);
    }

    // With browserWrapper -> round-trips cleanly
    {
        const wrap = [_][]const u8{ "/usr/bin/wrap", "--flag" };
        const ping_line = try encodeLine(alloc, PingResponse{
            .pid = 42,
            .port = 21000,
            .browserAlive = true,
            .apps = 1,
            .windows = 1,
            .idleExitMs = 300000,
            .uptimeMs = 10,
            .browserWrapper = &wrap,
        });
        defer alloc.free(ping_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, ping_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const got = parsed.value.browserWrapper.?;
        try std.testing.expectEqual(@as(usize, 2), got.len);
        try std.testing.expectEqualStrings("/usr/bin/wrap", got[0]);
        try std.testing.expectEqualStrings("--flag", got[1]);
    }

    // ListResponse with browserWrapper
    {
        const wrap = [_][]const u8{"/bin/wrap"};
        const list_line = try encodeLine(alloc, ListResponse{
            .apps = &.{},
            .browserWrapper = &wrap,
        });
        defer alloc.free(list_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, list_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.browserWrapper.?.len);
        try std.testing.expectEqualStrings("/bin/wrap", parsed.value.browserWrapper.?[0]);
    }

    // LaunchResponse with and without windowIdentity
    {
        const plain = try encodeLine(alloc, LaunchResponse{
            .appId = "demo",
            .origin = "http://demo.localhost:21000",
            .url = "http://demo.localhost:21000/",
            .targetId = "T1",
            .reused = false,
        });
        defer alloc.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "windowIdentity") == null);

        const pwa_line = try encodeLine(alloc, LaunchResponse{
            .appId = "demo",
            .origin = "http://demo.localhost:21000",
            .url = "http://demo.localhost:21000/",
            .targetId = "T2",
            .reused = false,
            .windowIdentity = "chrome-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-Default",
        });
        defer alloc.free(pwa_line);

        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, pwa_line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqualStrings("chrome-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-Default", parsed.value.windowIdentity.?);
    }

    // Older daemon reply without new fields parses cleanly
    {
        const old_reply = "{\"v\":1,\"ok\":true,\"appId\":\"old\",\"origin\":\"http://old.localhost:21000\",\"url\":\"http://old.localhost:21000/\",\"targetId\":\"T0\",\"reused\":false}\n";
        const parsed = try std.json.parseFromSlice(ClientResponse, alloc, old_reply, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.windowIdentity);
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserWrapper);
        try std.testing.expectEqual(@as(?[]const []const u8, null), parsed.value.browserArgs);
    }
}
