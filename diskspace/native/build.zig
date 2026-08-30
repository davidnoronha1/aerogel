const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols") orelse (optimize != .debug);
    const target_os = target.result.os.tag;

    var c_files: std.ArrayList([]const u8) = .empty;
    defer c_files.deinit(b.allocator);

    c_files.appendSlice(b.allocator, &.{
        "exports.c",
        "scan.c",
        "archive_reader.c",
        "os_hooks.c",
        "platform_thread.c",
    }) catch @panic("OOM");

    if (target_os == .windows) {
        c_files.append(b.allocator, "fs_scan_windows.c") catch @panic("OOM");
        c_files.append(b.allocator, "os_hooks_windows.c") catch @panic("OOM");
    } else {
        c_files.append(b.allocator, "fs_scan_posix.c") catch @panic("OOM");
        if (target_os == .macos) {
            c_files.append(b.allocator, "os_hooks_macos.c") catch @panic("OOM");
        } else {
            c_files.append(b.allocator, "os_hooks_linux.c") catch @panic("OOM");
        }
    }

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("../../runtime"));
    mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = c_files.items,
        .flags = &.{ "-Wall", "-Wextra", "-std=c11" },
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

    const native_step = b.step("native", "Build diskspace native shared library");
    native_step.dependOn(&copy_to_native.step);

    // Debug CLI executable
    var dbg_c_files: std.ArrayList([]const u8) = .empty;
    defer dbg_c_files.deinit(b.allocator);
    dbg_c_files.appendSlice(b.allocator, &.{
        "_dbg.c",
        "scan.c",
        "os_hooks.c",
        "platform_thread.c",
    }) catch @panic("OOM");
    if (target_os == .windows) {
        dbg_c_files.append(b.allocator, "fs_scan_windows.c") catch @panic("OOM");
        dbg_c_files.append(b.allocator, "os_hooks_windows.c") catch @panic("OOM");
    } else {
        dbg_c_files.append(b.allocator, "fs_scan_posix.c") catch @panic("OOM");
        if (target_os == .macos) {
            dbg_c_files.append(b.allocator, "os_hooks_macos.c") catch @panic("OOM");
        } else {
            dbg_c_files.append(b.allocator, "os_hooks_linux.c") catch @panic("OOM");
        }
    }

    const dbg_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dbg_mod.addIncludePath(b.path("src"));
    dbg_mod.addIncludePath(b.path("../../runtime"));
    dbg_mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = dbg_c_files.items,
        .flags = &.{ "-Wall", "-Wextra", "-std=c11" },
    });

    const exe_dbg = b.addExecutable(.{
        .name = "native-dbg",
        .root_module = dbg_mod,
    });
    const copy_dbg = b.addUpdateSourceFiles();
    copy_dbg.addCopyFileToSource(exe_dbg.getEmittedBin(), "native-dbg");
    copy_dbg.step.dependOn(&exe_dbg.step);

    const dbg_step = b.step("dbg", "Build diskspace debug executable");
    dbg_step.dependOn(&copy_dbg.step);

    b.default_step.dependOn(&copy_to_native.step);
}
