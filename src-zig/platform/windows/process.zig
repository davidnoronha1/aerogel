//! Windows process backend.
//!
//! PARTLY UNVERIFIED. Implemented with plain kernel32 calls (compile-checked
//! only): current pid, child exit check, wait and terminate on a process
//! HANDLE. Not implemented (returns error.UnsupportedOs): spawning the browser
//! with CDP pipes (needs STARTUPINFO handle inheritance for fds 3/4, which
//! Chromium reads via `--remote-debugging-io-pipes`) and detached daemon spawn
//! (CreateProcessW + DETACHED_PROCESS). No stop handler is installed.

const std = @import("std");
const windows = std.os.windows;
const process = @import("../process.zig");

/// The process HANDLE, stored as an integer so `0` can mean "no process".
pub const Pid = usize;

extern "kernel32" fn WaitForSingleObject(h: windows.HANDLE, ms: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn TerminateProcess(h: windows.HANDLE, code: windows.UINT) callconv(.winapi) windows.BOOL;

const WAIT_OBJECT_0: windows.DWORD = 0;
const INFINITE: windows.DWORD = 0xFFFFFFFF;

fn toHandle(pid: Pid) windows.HANDLE {
    return @ptrFromInt(pid);
}

pub fn pidFromChild(id: std.process.Child.Id) Pid {
    return @intFromPtr(id);
}

pub fn currentPid() u32 {
    return windows.GetCurrentProcessId();
}

pub fn effectiveUserId() u32 {
    return 0;
}

pub fn hasExited(pid: Pid) bool {
    return WaitForSingleObject(toHandle(pid), 0) == WAIT_OBJECT_0;
}

/// Not implemented on Windows yet: reports the process as gone, so `aerogel app` stops serving.
pub fn isAlive(pid: Pid) bool {
    _ = pid;
    return false;
}

pub fn waitExit(pid: Pid) void {
    _ = WaitForSingleObject(toHandle(pid), INFINITE);
}

pub fn terminate(pid: Pid) void {
    _ = TerminateProcess(toHandle(pid), 1);
}

pub fn forceKill(pid: Pid) void {
    _ = TerminateProcess(toHandle(pid), 1);
}

pub fn spawnBrowserWithPipes(allocator: std.mem.Allocator, argv: []const []const u8) !process.SpawnedBrowser {
    _ = allocator;
    _ = argv;
    return error.UnsupportedOs;
}

pub fn spawnBackground(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !Pid {
    _ = allocator;
    _ = exe_path;
    _ = argv;
    _ = log_path;
    return error.UnsupportedOs;
}

pub fn spawnDetached(allocator: std.mem.Allocator, exe_path: []const u8, argv: []const []const u8, log_path: []const u8) !void {
    _ = allocator;
    _ = exe_path;
    _ = argv;
    _ = log_path;
    return error.UnsupportedOs;
}

pub fn installStopHandler(flag: *std.atomic.Value(bool)) void {
    _ = flag;
}
