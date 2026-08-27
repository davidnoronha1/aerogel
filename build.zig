const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "aerogel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = optimize,
            // Why libc? DynLib (dlopen) + std.posix.getenv/chdir use libc on
            // glibc targets. You can set .link_libc = false for a ~30-50KB
            // smaller static binary that uses ElfDynLib + direct syscalls,
            // but then you must replace getenv/chdir with init.environ/Io.
            // We keep libc linked for now for minimal code churn; toggle
            // here to measure size difference (ReleaseSmall).
            .link_libc = true,
        }),
    });

    // Embed runtime JS
    exe.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run aerogel");
    run_step.dependOn(&run_cmd.step);

    // Tests
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src-zig/main.zig"),
        .target = target,
        .optimize = .Debug,
    });
    test_mod.link_libc = true;
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}
