const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const target_os = target.result.os.tag;

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("../../runtime"));
    mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{
            "api.c",
            "app.pb-c.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });
    mod.linkSystemLibrary("protobuf-c", .{});
    mod.linkSystemLibrary("gstreamer-1.0", .{});
    mod.linkSystemLibrary("glib-2.0", .{});
    mod.linkSystemLibrary("gobject-2.0", .{});

    const lib = b.addLibrary(.{
        .name = "native",
        .root_module = mod,
        .linkage = .dynamic,
    });

    const lib_dest = if (target_os == .windows)
        "native.dll"
    else if (target_os == .macos)
        "libnative.dylib"
    else
        "libnative.so";

    const copy_to_native = b.addUpdateSourceFiles();
    copy_to_native.addCopyFileToSource(lib.getEmittedBin(), lib_dest);
    copy_to_native.step.dependOn(&lib.step);

    const native_step = b.step("native", "Build gsnode native shared library");
    native_step.dependOn(&copy_to_native.step);

    // Debug CLI executable
    const dbg_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dbg_mod.addIncludePath(b.path("src"));
    dbg_mod.addIncludePath(b.path("../../runtime"));
    dbg_mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{
            "api.c",
            "app.pb-c.c",
            "_dbg.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });
    dbg_mod.linkSystemLibrary("protobuf-c", .{});
    dbg_mod.linkSystemLibrary("gstreamer-1.0", .{});
    dbg_mod.linkSystemLibrary("glib-2.0", .{});
    dbg_mod.linkSystemLibrary("gobject-2.0", .{});

    const exe_dbg = b.addExecutable(.{
        .name = "native-dbg",
        .root_module = dbg_mod,
    });
    const copy_dbg = b.addUpdateSourceFiles();
    copy_dbg.addCopyFileToSource(exe_dbg.getEmittedBin(), "native-dbg");
    copy_dbg.step.dependOn(&exe_dbg.step);

    const dbg_step = b.step("dbg", "Build gsnode debug executable");
    dbg_step.dependOn(&copy_dbg.step);

    b.default_step.dependOn(&copy_to_native.step);
}
