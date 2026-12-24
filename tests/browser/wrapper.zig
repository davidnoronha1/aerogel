const subject = @import("../../src-zig/browser/wrapper.zig");
const std = @import("std");
const ENV_VAR = subject.ENV_VAR;
const ARGS_ENV_VAR = subject.ARGS_ENV_VAR;
const selectRaw = subject.selectRaw;
const parse = subject.parse;
const freeArgv = subject.freeArgv;
const resolveExecutable = subject.resolveExecutable;
const argvEqual = subject.argvEqual;
const formatArgv = subject.formatArgv;

test "wrapper: selectRaw prefers flag over env (including explicit empty)" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), selectRaw(null, &env, .wrapper));
    try env.put(ENV_VAR, "/env/wrap --a");
    try std.testing.expectEqualStrings("/env/wrap --a", selectRaw(null, &env, .wrapper).?);
    try std.testing.expectEqualStrings("/flag/wrap --b", selectRaw("/flag/wrap --b", &env, .wrapper).?);
    try std.testing.expectEqualStrings("", selectRaw("", &env, .wrapper).?);

    try std.testing.expectEqual(@as(?[]const u8, null), selectRaw(null, &env, .args));
    try env.put(ARGS_ENV_VAR, "--disable-gpu --in-process-gpu");
    try std.testing.expectEqualStrings("--disable-gpu --in-process-gpu", selectRaw(null, &env, .args).?);
    try std.testing.expectEqualStrings("--flag=1", selectRaw("--flag=1", &env, .args).?);
    try std.testing.expectEqualStrings("", selectRaw("", &env, .args).?);
}

test "wrapper: parse splits whitespace, quotes, and escapes without shell expansion" {
    const alloc = std.testing.allocator;

    // Empty / whitespace-only -> null
    try std.testing.expectEqual(@as(?[][]const u8, null), try parse(alloc, "", .wrapper));
    try std.testing.expectEqual(@as(?[][]const u8, null), try parse(alloc, "   \t\r\n  ", .wrapper));
    try std.testing.expectEqual(@as(?[][]const u8, null), try parse(alloc, "   ", .args));

    // Simple command and args
    {
        const argv = (try parse(alloc, "  /usr/bin/wrap   --flag=1  value ", .wrapper)).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 3), argv.len);
        try std.testing.expectEqualStrings("/usr/bin/wrap", argv[0]);
        try std.testing.expectEqualStrings("--flag=1", argv[1]);
        try std.testing.expectEqualStrings("value", argv[2]);
    }

    // Quotes, escapes, literal shell metacharacters, empty non-zero arg
    {
        const argv = (try parse(alloc, "'/opt/my wrap/bin' \"a\\\"b\\\\c\\n\" \"$HOME\" '' a\\ b", .wrapper)).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 5), argv.len);
        try std.testing.expectEqualStrings("/opt/my wrap/bin", argv[0]);
        try std.testing.expectEqualStrings("a\"b\\c\\n", argv[1]);
        try std.testing.expectEqualStrings("$HOME", argv[2]);
        try std.testing.expectEqualStrings("", argv[3]);
        try std.testing.expectEqualStrings("a b", argv[4]);
    }

    // Shell operators stay literal tokens, never interpreted
    {
        const argv = (try parse(alloc, "/bin/wrap; echo $(id) ~/*", .wrapper)).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 4), argv.len);
        try std.testing.expectEqualStrings("/bin/wrap;", argv[0]);
        try std.testing.expectEqualStrings("echo", argv[1]);
        try std.testing.expectEqualStrings("$(id)", argv[2]);
        try std.testing.expectEqualStrings("~/*", argv[3]);
    }

    // Single quotes preserve backslashes verbatim
    {
        const argv = (try parse(alloc, "/bin/wrap 'x\\y\"z'", .wrapper)).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqualStrings("x\\y\"z", argv[1]);
    }

    // Adjacent quoted and unquoted segments merge into one token
    {
        const argv = (try parse(alloc, "wrap --dir=\"/tmp/a b\"/sub", .wrapper)).?;
        defer freeArgv(alloc, argv);
        try std.testing.expectEqual(@as(usize, 2), argv.len);
        try std.testing.expectEqualStrings("--dir=/tmp/a b/sub", argv[1]);
    }

    // .args allows an empty first token and uses the same quoting rules
    {
        const args = (try parse(alloc, "'' --disable-gpu '--label=a b' \"--x=\\\"y\\\"\"", .args)).?;
        defer freeArgv(alloc, args);
        try std.testing.expectEqual(@as(usize, 4), args.len);
        try std.testing.expectEqualStrings("", args[0]);
        try std.testing.expectEqualStrings("--disable-gpu", args[1]);
        try std.testing.expectEqualStrings("--label=a b", args[2]);
        try std.testing.expectEqualStrings("--x=\"y\"", args[3]);
    }
}

test "wrapper: parse rejects malformed syntax and empty executable" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnclosedQuote, parse(alloc, "/bin/wrap 'unterminated", .wrapper));
    try std.testing.expectError(error.UnclosedQuote, parse(alloc, "/bin/wrap \"unterminated", .wrapper));
    try std.testing.expectError(error.TrailingBackslash, parse(alloc, "/bin/wrap \\", .wrapper));
    try std.testing.expectError(error.EmptyWrapperExecutable, parse(alloc, "\"\" --flag", .wrapper));
    try std.testing.expectError(error.EmptyWrapperExecutable, parse(alloc, "''", .wrapper));
    try std.testing.expectError(error.UnclosedQuote, parse(alloc, "--x='oops", .args));
}

test "wrapper: resolveExecutable finds executable paths and rejects missing or non-exec" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/good", .data = "#!/bin/sh\n" });
    try tmp.dir.setFilePermissions(io, "bin/good", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/noexec", .data = "#!/bin/sh\n" });
    try tmp.dir.setFilePermissions(io, "bin/noexec", .fromMode(0o644), .{});

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_abs);
    const bin_abs = try std.fs.path.join(alloc, &.{ dir_abs, "bin" });
    defer alloc.free(bin_abs);
    const good_abs = try std.fs.path.join(alloc, &.{ bin_abs, "good" });
    defer alloc.free(good_abs);
    const noexec_abs = try std.fs.path.join(alloc, &.{ bin_abs, "noexec" });
    defer alloc.free(noexec_abs);
    const missing_abs = try std.fs.path.join(alloc, &.{ bin_abs, "missing" });
    defer alloc.free(missing_abs);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", bin_abs);

    // Absolute executable path
    {
        const resolved = try resolveExecutable(alloc, io, &env, good_abs);
        defer alloc.free(resolved);
        try std.testing.expectEqualStrings(good_abs, resolved);
    }

    // Bare name resolved from PATH
    {
        const resolved = try resolveExecutable(alloc, io, &env, "good");
        defer alloc.free(resolved);
        try std.testing.expectEqualStrings(good_abs, resolved);
    }

    // Missing path and missing bare name
    try std.testing.expectError(error.BrowserWrapperNotFound, resolveExecutable(alloc, io, &env, missing_abs));
    try std.testing.expectError(error.BrowserWrapperNotFound, resolveExecutable(alloc, io, &env, "does-not-exist-anywhere"));

    // Non-executable file and directory
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, noexec_abs));
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, "noexec"));
    try std.testing.expectError(error.BrowserWrapperNotExecutable, resolveExecutable(alloc, io, &env, bin_abs));
}

test "wrapper: argvEqual and formatArgv" {
    const alloc = std.testing.allocator;

    const a = [_][]const u8{ "/bin/wrap", "--flag" };
    const b = [_][]const u8{ "/bin/wrap", "--flag" };
    const c = [_][]const u8{ "/bin/wrap", "--other" };
    const empty = [_][]const u8{};

    try std.testing.expect(argvEqual(null, null));
    try std.testing.expect(argvEqual(null, &empty));
    try std.testing.expect(argvEqual(&a, &b));
    try std.testing.expect(!argvEqual(&a, &c));
    try std.testing.expect(!argvEqual(&a, null));

    const none_str = try formatArgv(alloc, null);
    defer alloc.free(none_str);
    try std.testing.expectEqualStrings("(none)", none_str);

    const quoted_str = try formatArgv(alloc, &.{ "/my wrap/bin", "--k=v" });
    defer alloc.free(quoted_str);
    try std.testing.expectEqualStrings("\"/my wrap/bin\" --k=v", quoted_str);
}
