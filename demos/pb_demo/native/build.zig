const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
    const target_os = target.result.os.tag;

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("../../../runtime"));
    mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{
            "api.c",
            "app.pb-c.c",
            "protobuf-c.c",
        },
        .flags = &.{ "-Wall", "-Wextra" },
    });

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

    const native_step = b.step("native", "Build demo native shared library");
    native_step.dependOn(&copy_to_native.step);

    b.default_step.dependOn(&copy_to_native.step);
}
