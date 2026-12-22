const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const target_os = target.result.os.tag;

    // Public library module: consumers use `dep.module("aerogel")`.
    const aerogel_mod = b.addModule("aerogel", .{
        .root_source_file = b.path("src-zig/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    aerogel_mod.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });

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
    b.installArtifact(exe_debug);

    // Standard aerogel executable (defaults to ReleaseSmall stripped so launchers
    // stay thin; pass -Daerogel-optimize=debug to override, or use aerogel-debug).
    const aerogel_opt = b.option(std.builtin.OptimizeMode, "aerogel-optimize", "Optimize mode for the plain aerogel binary") orelse .small;
    const exe_libc = b.addExecutable(.{
        .name = "aerogel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/main.zig"),
            .target = target,
            .optimize = aerogel_opt,
            .strip = (aerogel_opt != .debug),
            .link_libc = true,
        }),
    });
    exe_libc.root_module.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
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
    b.installArtifact(exe_packager);

    const run_packager = b.addRunArtifact(exe_packager);
    run_packager.step.dependOn(b.getInstallStep());
    run_packager.addPassthruArgs();
    const package_step = b.step("package", "Run aerogel packager");
    package_step.dependOn(&run_packager.step);

    // 4b. aerogel-tool (renamed + expanded from aerogel-packager, with libc)
    const exe_tool = b.addExecutable(.{
        .name = "aerogel-tool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src-zig/tool.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    b.installArtifact(exe_tool);

    // ==========================================
    // Native Microapp C Libraries (Zig Build)
    // ==========================================

    // --- 5. demo native library ---
    const demo_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = (optimize != .debug),
        .link_libc = true,
    });
    demo_mod.addIncludePath(b.path("demo/native/src"));
    demo_mod.addIncludePath(b.path("runtime"));
    demo_mod.addCSourceFiles(.{
        .root = b.path("demo/native/src"),
        .files = &.{
            "api.c",
            "app.pb-c.c",
            "protobuf-c.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });
    const demo_lib = b.addLibrary(.{
        .name = "demo-native",
        .root_module = demo_mod,
        .linkage = .dynamic,
    });
    const copy_demo = b.addUpdateSourceFiles();
    copy_demo.addCopyFileToSource(demo_lib.getEmittedBin(), "demo/native/libnative.so");
    copy_demo.step.dependOn(&demo_lib.step);
    const demo_step = b.step("demo-native", "Build demo native shared library");
    demo_step.dependOn(&copy_demo.step);

    // --- 5b. bridge_demo native library (pure Zig) ---
    const bridge_demo_aerogel_mod = b.createModule(.{
        .root_source_file = b.path("runtime/aerogel.zig"),
    });
    const bridge_demo_mod = b.createModule(.{
        .root_source_file = b.path("demos/bridge_demo/native/src/main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .link_libc = true,
    });
    bridge_demo_mod.addImport("aerogel", bridge_demo_aerogel_mod);
    const bridge_demo_lib = b.addLibrary(.{
        .name = "bridge-demo-native",
        .root_module = bridge_demo_mod,
        .linkage = .dynamic,
    });
    const bridge_demo_dest = if (target_os == .windows)
        "demos/bridge_demo/native/native.dll"
    else if (target_os == .macos)
        "demos/bridge_demo/native/libnative.dylib"
    else
        "demos/bridge_demo/native/libnative.so";
    const copy_bridge_demo = b.addUpdateSourceFiles();
    copy_bridge_demo.addCopyFileToSource(bridge_demo_lib.getEmittedBin(), bridge_demo_dest);
    copy_bridge_demo.step.dependOn(&bridge_demo_lib.step);
    const bridge_demo_step = b.step("bridge-demo-native", "Build bridge_demo native shared library (pure Zig)");
    bridge_demo_step.dependOn(&copy_bridge_demo.step);

    // --- 6. diskspace native library ---
    var diskspace_c_files: std.ArrayList([]const u8) = .empty;
    defer diskspace_c_files.deinit(b.allocator);
    diskspace_c_files.appendSlice(b.allocator, &.{
        "exports.c",
        "scan.c",
        "os_hooks.c",
        "platform_thread.c",
    }) catch @panic("OOM");
    if (target_os == .windows) {
        diskspace_c_files.append(b.allocator, "fs_scan_windows.c") catch @panic("OOM");
        diskspace_c_files.append(b.allocator, "os_hooks_windows.c") catch @panic("OOM");
    } else {
        diskspace_c_files.append(b.allocator, "fs_scan_posix.c") catch @panic("OOM");
        if (target_os == .macos) {
            diskspace_c_files.append(b.allocator, "os_hooks_macos.c") catch @panic("OOM");
        } else {
            diskspace_c_files.append(b.allocator, "os_hooks_linux.c") catch @panic("OOM");
        }
    }

    const diskspace_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = (optimize != .debug),
        .link_libc = true,
    });
    diskspace_mod.addIncludePath(b.path("diskspace/native/src"));
    diskspace_mod.addIncludePath(b.path("runtime"));
    diskspace_mod.addCSourceFiles(.{
        .root = b.path("diskspace/native/src"),
        .files = diskspace_c_files.items,
        .flags = &.{ "-Wall", "-Wextra", "-std=c11" },
    });
    const diskspace_lib = b.addLibrary(.{
        .name = "diskspace-native",
        .root_module = diskspace_mod,
        .linkage = .dynamic,
    });
    const diskspace_dest = if (target_os == .windows)
        "diskspace/native/native.dll"
    else if (target_os == .macos)
        "diskspace/native/libnative.dylib"
    else
        "diskspace/native/libnative.so";
    const copy_diskspace = b.addUpdateSourceFiles();
    copy_diskspace.addCopyFileToSource(diskspace_lib.getEmittedBin(), diskspace_dest);
    copy_diskspace.step.dependOn(&diskspace_lib.step);
    const diskspace_step = b.step("diskspace-native", "Build diskspace native shared library");
    diskspace_step.dependOn(&copy_diskspace.step);

    // --- 7. gsnode native library ---
    const gsnode_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = (optimize != .debug),
        .link_libc = true,
    });
    gsnode_mod.addIncludePath(b.path("gsnode/native/src"));
    gsnode_mod.addIncludePath(b.path("runtime"));
    gsnode_mod.addCSourceFiles(.{
        .root = b.path("gsnode/native/src"),
        .files = &.{
            "api.c",
            "app.pb-c.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });
    gsnode_mod.linkSystemLibrary("protobuf-c", .{});
    gsnode_mod.linkSystemLibrary("gstreamer-1.0", .{});
    gsnode_mod.linkSystemLibrary("glib-2.0", .{});
    gsnode_mod.linkSystemLibrary("gobject-2.0", .{});
    const gsnode_lib = b.addLibrary(.{
        .name = "gsnode-native",
        .root_module = gsnode_mod,
        .linkage = .dynamic,
    });
    const gsnode_dest = if (target_os == .windows)
        "gsnode/native/native.dll"
    else if (target_os == .macos)
        "gsnode/native/libnative.dylib"
    else
        "gsnode/native/libnative.so";
    const copy_gsnode = b.addUpdateSourceFiles();
    copy_gsnode.addCopyFileToSource(gsnode_lib.getEmittedBin(), gsnode_dest);
    copy_gsnode.step.dependOn(&gsnode_lib.step);
    const gsnode_step = b.step("gsnode-native", "Build gsnode native shared library");
    gsnode_step.dependOn(&copy_gsnode.step);

    // All native libs step
    const all_native_step = b.step("all-native", "Build all microapp native libraries");
    all_native_step.dependOn(&copy_demo.step);
    all_native_step.dependOn(&copy_diskspace.step);
    all_native_step.dependOn(&copy_gsnode.step);
    all_native_step.dependOn(&copy_bridge_demo.step);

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
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    // Runtime unit tests
    const runtime_test_mod = b.createModule(.{
        .root_source_file = b.path("runtime/aerogel.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    });
    const runtime_tests = b.addTest(.{
        .root_module = runtime_test_mod,
    });
    const run_runtime_tests = b.addRunArtifact(runtime_tests);
    test_step.dependOn(&run_runtime_tests.step);
}
