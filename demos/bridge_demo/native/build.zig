const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });

    const aerogel_mod = b.createModule(.{
        .root_source_file = b.path("../../../runtime/aerogel.zig"),
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("aerogel", aerogel_mod);

    const lib = b.addLibrary(.{
        .name = "native",
        .root_module = mod,
        .linkage = .dynamic,
    });

    const lib_dest = b.fmt("{s}native{s}", .{ target.result.libPrefix(), target.result.dynamicLibSuffix() });

    const copy_to_native = b.addUpdateSourceFiles();
    copy_to_native.addCopyFileToSource(lib.getEmittedBin(), lib_dest);
    copy_to_native.step.dependOn(&lib.step);

    const native_step = b.step("native", "Build bridge demo native shared library");
    native_step.dependOn(&copy_to_native.step);
    b.default_step.dependOn(&copy_to_native.step);
}
