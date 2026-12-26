const std = @import("std");

/// A module of the host program or its tests, which embed the page runtime.
fn hostModule(b: *std.Build, options: std.Build.Module.CreateOptions, sqlite_c_mod: *std.Build.Module) *std.Build.Module {
    var opts = options;
    opts.root_source_file = options.root_source_file orelse b.path("src-zig/main.zig");
    const mod = b.createModule(opts);
    mod.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });
    if (opts.link_libc orelse false) {
        mod.addImport("sqlite_c", sqlite_c_mod);
    }
    return mod;
}

/// Adds step `name`, which builds `mod` as a shared library and copies it to
/// `dir/native/`, under the file name the app's config expects.
fn nativeLibStep(
    b: *std.Build,
    name: []const u8,
    description: []const u8,
    dir: []const u8,
    mod: *std.Build.Module,
) *std.Build.Step {
    const lib = b.addLibrary(.{ .name = name, .root_module = mod, .linkage = .dynamic });
    const t = mod.resolved_target.?.result;
    const copy = b.addUpdateSourceFiles();
    copy.addCopyFileToSource(
        lib.getEmittedBin(),
        b.fmt("{s}/native/{s}native{s}", .{ dir, t.libPrefix(), t.dynamicLibSuffix() }),
    );
    copy.step.dependOn(&lib.step);
    const step = b.step(name, description);
    step.dependOn(&copy.step);
    return step;
}

const LayerProxySteps = struct {
    install: *std.Build.Step,
    tests: *std.Build.Step,
};

/// Installs md-layer-proxy, and exposes its Wayland code as `dep.module("wayland")`.
fn addLayerProxy(b: *std.Build, target: std.Build.ResolvedTarget) LayerProxySteps {
    const recording = b.createModule(.{ .root_source_file = b.path("wlproxy/tools/recording.zig") });
    const layer = b.createModule(.{ .root_source_file = b.path("src-zig/protocol/layer.zig") });
    const wayland = b.addModule("wayland", .{ .root_source_file = b.path("wlproxy/src/wayland.zig") });
    wayland.addImport("layer", layer);
    const exe = b.addExecutable(.{
        .name = "md-layer-proxy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("wlproxy/src/main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .link_libc = false,
        }),
    });
    exe.root_module.addImport("recording", recording);
    exe.root_module.addImport("layer", layer);
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("wlproxy/test.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = false,
    });
    test_mod.addImport("recording", recording);
    test_mod.addImport("layer", layer);
    test_mod.addAnonymousImport("fixture_c2s", .{ .root_source_file = b.path("wlproxy/testdata/chromium-c2s.bin") });
    test_mod.addAnonymousImport("fixture_s2c", .{ .root_source_file = b.path("wlproxy/testdata/chromium-s2c.bin") });
    const run = b.addRunArtifact(b.addTest(.{ .name = "md-layer-proxy-tests", .root_module = test_mod }));
    return .{ .install = &install.step, .tests = &run.step };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const target_os = target.result.os.tag;

    // Translate system <sqlite3.h> once and share it across all libc targets.
    const sqlite_header = b.addWriteFiles().add("sqlite3_c.h", "#include <sqlite3.h>\n");
    const sqlite_tc = b.addTranslateC(.{
        .root_source_file = sqlite_header,
        .target = target,
        .optimize = optimize,
    });
    sqlite_tc.linkSystemLibrary("sqlite3", .{});
    const sqlite_c_mod = sqlite_tc.createModule();

    // Public library module: consumers use `dep.module("aerogel")`.
    const aerogel_mod = b.addModule("aerogel", .{
        .root_source_file = b.path("src-zig/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    aerogel_mod.addImport("sqlite_c", sqlite_c_mod);
    aerogel_mod.addAnonymousImport("aerogel_js", .{
        .root_source_file = b.path("runtime/aerogel.js"),
    });

    // 1. Production ReleaseSmall runtime (with libc) — stripped for smallest footprint
    const exe_prod = b.addExecutable(.{
        .name = "aerogel-prod",
        .root_module = hostModule(b, .{
            .target = target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .link_libc = true,
        }, sqlite_c_mod),
    });
    const install_prod = b.addInstallArtifact(exe_prod, .{});
    b.getInstallStep().dependOn(&install_prod.step);
    const runtime_step = b.step("runtime", "Build aerogel-prod and md-layer-proxy");
    runtime_step.dependOn(&install_prod.step);

    // 2. Debug runtime (with libc) — with full symbols
    const exe_debug = b.addExecutable(.{
        .name = "aerogel-debug",
        .root_module = hostModule(b, .{
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        }, sqlite_c_mod),
    });
    b.installArtifact(exe_debug);

    // Compiles without writing a binary, for `make watch`. Its own artifact: the installed one would
    // be linked and, under --watch -fincremental, not copied again (Zig 0.17.1).
    const check = b.addExecutable(.{ .name = "aerogel-debug", .root_module = exe_debug.root_module });
    b.step("check", "Check that aerogel-debug compiles").dependOn(&check.step);

    // Standard aerogel executable (defaults to ReleaseSmall stripped so launchers
    // stay thin; pass -Daerogel-optimize=debug to override, or use aerogel-debug).
    const aerogel_opt = b.option(std.builtin.OptimizeMode, "aerogel-optimize", "Optimize mode for the plain aerogel binary") orelse .small;
    const exe_libc = b.addExecutable(.{
        .name = "aerogel",
        .root_module = hostModule(b, .{
            .target = target,
            .optimize = aerogel_opt,
            .strip = (aerogel_opt != .debug),
            .link_libc = true,
        }, sqlite_c_mod),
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
        .root_module = hostModule(b, .{
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }, sqlite_c_mod),
    });
    const install_nolibc = b.addInstallArtifact(exe_nolibc, .{});
    const nolibc_step = b.step("nolibc", "Build aerogel-nolibc binary");
    nolibc_step.dependOn(&install_nolibc.step);

    if (build_nolibc) {
        b.getInstallStep().dependOn(&install_nolibc.step);
    }

    // 4. aerogel-tool: packaging and TypeScript type generation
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

    const run_tool = b.addRunArtifact(exe_tool);
    run_tool.step.dependOn(b.getInstallStep());
    run_tool.addArg("package");
    run_tool.addPassthruArgs();
    const package_step = b.step("package", "Build a package with aerogel-tool");
    package_step.dependOn(&run_tool.step);

    // ==========================================
    // Native Microapp C Libraries (Zig Build)
    // ==========================================

    // --- 5. bridge_demo native library (pure Zig) ---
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
    const bridge_demo_step = nativeLibStep(
        b,
        "bridge-demo-native",
        "Build bridge_demo native shared library (pure Zig)",
        "demos/bridge_demo",
        bridge_demo_mod,
    );

    // --- 6. diskspace native library ---
    const diskspace_os_files: []const []const u8 = switch (target_os) {
        .windows => &.{ "fs_scan_windows.c", "os_hooks_windows.c" },
        .macos => &.{ "fs_scan_posix.c", "os_hooks_macos.c" },
        else => &.{ "fs_scan_posix.c", "os_hooks_linux.c" },
    };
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
        .files = std.mem.concat(b.allocator, []const u8, &.{
            &.{ "exports.c", "scan.c", "archive_reader.c", "os_hooks.c", "platform_thread.c" },
            diskspace_os_files,
        }) catch @panic("OOM"),
        .flags = &.{ "-Wall", "-Wextra", "-std=c11" },
    });
    const diskspace_step = nativeLibStep(
        b,
        "diskspace-native",
        "Build diskspace native shared library",
        "diskspace",
        diskspace_mod,
    );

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
            "exports.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });
    gsnode_mod.linkSystemLibrary("gstreamer-1.0", .{});
    gsnode_mod.linkSystemLibrary("glib-2.0", .{});
    gsnode_mod.linkSystemLibrary("gobject-2.0", .{});
    const gsnode_step = nativeLibStep(
        b,
        "gsnode-native",
        "Build gsnode native shared library",
        "gsnode",
        gsnode_mod,
    );

    // All native libs step
    const all_native_step = b.step("all-native", "Build all microapp native libraries");
    all_native_step.dependOn(diskspace_step);
    all_native_step.dependOn(gsnode_step);
    all_native_step.dependOn(bridge_demo_step);

    // md-layer-proxy, which shows Chromium windows as Wayland panels. A program of its own.
    const proxy_steps: ?LayerProxySteps = if (target_os == .linux) addLayerProxy(b, target) else null;
    if (proxy_steps) |ps| runtime_step.dependOn(ps.install);

    // Tests (runs with libc)
    const test_mod = hostModule(b, .{
        .root_source_file = b.path("test.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    }, sqlite_c_mod);
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
    if (proxy_steps) |ps| test_step.dependOn(ps.tests);
    // Tests only analyse what they reach; building the program too catches
    // compile errors in the rest (the daemon loop, the CLI).
    test_step.dependOn(&exe_debug.step);

    // Runtime unit tests
    const runtime_test_mod = b.createModule(.{
        .root_source_file = b.path("test_runtime.zig"),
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
