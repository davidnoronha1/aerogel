const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zstd_dep = b.dependency("zstd", .{
        .target = target,
        .optimize = optimize,
    });
    const zstd_mod = zstd_dep.module("zstd");

    // 1. Production ReleaseSmall runtime (with libc) — stripped for smallest footprint
    const exe_prod = b.addExecutable(.{
        .name = "aerogel-prod",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .link_libc = true,
        }),
    });
    exe_prod.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    exe_prod.root_module.addImport("zstd", zstd_mod);
    b.installArtifact(exe_prod);

    // 2. Debug runtime (with libc) — with full symbols
    const exe_debug = b.addExecutable(.{
        .name = "aerogel-debug",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        }),
    });
    exe_debug.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    exe_debug.root_module.addImport("zstd", zstd_mod);
    b.installArtifact(exe_debug);

    // Standard aerogel executable alias (with libc)
    const exe_libc = b.addExecutable(.{
        .name = "aerogel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe_libc.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    exe_libc.root_module.addImport("zstd", zstd_mod);
    b.installArtifact(exe_libc);

    const run_cmd = b.addRunArtifact(exe_libc);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run aerogel");
    run_step.dependOn(&run_cmd.step);

    // 3. Optional pure static aerogel-nolibc executable (without libc)
    const build_nolibc = b.option(bool, "nolibc", "Build aerogel-nolibc binary") orelse false;
    const exe_nolibc = b.addExecutable(.{
        .name = "aerogel-nolibc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }),
    });
    exe_nolibc.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    exe_nolibc.root_module.addImport("zstd", zstd_mod);
    const install_nolibc = b.addInstallArtifact(exe_nolibc, .{});
    const nolibc_step = b.step("nolibc", "Build aerogel-nolibc binary");
    nolibc_step.dependOn(&install_nolibc.step);

    if (build_nolibc) {
        b.getInstallStep().dependOn(&install_nolibc.step);
    }

    // 4. Pure static aerogel-packager tool (without libc, debug build)
    const exe_packager = b.addExecutable(.{
        .name = "aerogel-packager",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/packager.zig"),
            .target = target,
            .optimize = .Debug,
            .link_libc = false,
        }),
    });
    exe_packager.root_module.addImport("zstd", zstd_mod);
    b.installArtifact(exe_packager);

    const run_packager = b.addRunArtifact(exe_packager);
    run_packager.step.dependOn(b.getInstallStep());
    run_packager.addPassthruArgs();
    const package_step = b.step("package", "Run aerogel packager");
    package_step.dependOn(&run_packager.step);

    // Tests (runs with libc)
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src-zig/main.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    });
    test_mod.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    test_mod.addImport("zstd", zstd_mod);
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}

