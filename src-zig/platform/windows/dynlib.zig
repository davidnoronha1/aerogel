//! Windows native-module loader: a tiny shim over LoadLibraryW /
//! GetProcAddress / FreeLibrary (std.DynLib does not support Windows).
//! Compile-checked only; not run on Windows from this repo's CI.

const std = @import("std");
const windows = std.os.windows;

extern "kernel32" fn LoadLibraryW(name: windows.LPCWSTR) callconv(.winapi) ?windows.HMODULE;
extern "kernel32" fn GetProcAddress(module: windows.HMODULE, name: windows.LPCSTR) callconv(.winapi) ?windows.FARPROC;
extern "kernel32" fn FreeLibrary(module: windows.HMODULE) callconv(.winapi) windows.BOOL;

pub const Library = struct {
    module: windows.HMODULE,

    pub fn open(path: []const u8) !Library {
        var wbuf: [32768]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], path) catch return error.InvalidUtf8;
        wbuf[n] = 0;
        const module = LoadLibraryW(wbuf[0..n :0].ptr) orelse return error.FileNotFound;
        return .{ .module = module };
    }

    pub fn close(self: *Library) void {
        _ = FreeLibrary(self.module);
    }

    pub fn lookup(self: *Library, comptime T: type, name: [:0]const u8) ?T {
        const sym = GetProcAddress(self.module, name.ptr) orelse return null;
        return @ptrCast(@alignCast(sym));
    }
};
