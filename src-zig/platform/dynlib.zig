//! Loading native modules (shared libraries).
//!
//! | Piece          | Linux                         | posix (macOS/BSD) | Windows                                 |
//! |----------------|-------------------------------|-------------------|-----------------------------------------|
//! | open/lookup    | std.DynLib                    | std.DynLib        | LoadLibraryW/GetProcAddress/FreeLibrary |
//! | load from RAM  | memfd + /proc/self/fd/N path  | none (temp file)  | none (temp file)                        |

const std = @import("std");
const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .windows => @import("windows/dynlib.zig"),
    else => struct {
        pub const Library = DlLibrary;
    },
};

/// std.DynLib wrapper (dlopen with libc; Zig's ELF loader without).
const DlLibrary = struct {
    inner: std.DynLib,

    pub fn open(path: []const u8) !DlLibrary {
        return .{ .inner = try std.DynLib.open(path) };
    }

    pub fn close(self: *DlLibrary) void {
        self.inner.close();
    }

    pub fn lookup(self: *DlLibrary, comptime T: type, name: [:0]const u8) ?T {
        return self.inner.lookup(T, name);
    }
};

const mem_impl = switch (builtin.os.tag) {
    .linux => @import("linux/dynlib.zig"),
    else => struct {
        pub fn create(allocator: std.mem.Allocator, io: std.Io, name: [:0]const u8, bytes: []const u8) !?MemoryImage {
            _ = allocator;
            _ = io;
            _ = name;
            _ = bytes;
            return null;
        }
        pub fn destroy(img: *MemoryImage, allocator: std.mem.Allocator) void {
            allocator.free(img.path);
        }
    },
};

/// A loaded shared library.
pub const Library = impl.Library;

/// A shared-library image held in anonymous memory, loadable by `path`
/// without writing it to disk. Only some OSes support this.
pub const MemoryImage = struct {
    /// Path `Library.open` accepts (owned).
    path: []u8,
    io: std.Io,
    /// OS resource keeping the image alive.
    file: ?std.Io.File = null,

    /// Returns null if the OS cannot load libraries from memory; the caller
    /// then writes a temp file instead.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, name: [:0]const u8, bytes: []const u8) !?MemoryImage {
        return mem_impl.create(allocator, io, name, bytes);
    }

    pub fn deinit(self: *MemoryImage, allocator: std.mem.Allocator) void {
        mem_impl.destroy(self, allocator);
    }
};

test "dynlib: memory image round-trip" {
    const alloc = std.testing.allocator;
    var img = (try MemoryImage.create(alloc, std.testing.io, "aerogel_test", "hello")) orelse return error.SkipZigTest;
    defer img.deinit(alloc);
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, img.path, alloc, .limited(64));
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello", data);
}
