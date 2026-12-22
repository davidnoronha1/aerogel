//! Launch-argument files: the grants a launcher asks for (`LaunchOptions.files`)
//! and the `launchArgs` JSON the page reads. Shared by the daemon, which sends
//! the request over its control socket, and the standalone fallback, which runs
//! the same grants in-process, so both expose `launchArgs.files` the same way.

const std = @import("std");
const protocol = @import("protocol.zig");
const FileGrants = @import("../files/grants.zig").FileGrants;
const log_mod = @import("../util/log.zig");

/// One granted launch-argument file, exposed to the page in `launchArgs.files`.
pub const LaunchFileGrant = struct {
    path: []const u8,
    token: []const u8,
    etag: []const u8,
    size: u64,
    mtimeMs: i64,
    mode: u32,
    read: bool,
    write: bool,
};

pub const LaunchPayload = struct {
    launchId: u64,
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: ?std.json.ArrayHashMap([]const u8) = null,
    reused: bool = false,
    instanceKey: ?[]const u8 = null,
    /// File grants for launcher-resolved file arguments. Omitted when empty.
    /// Each token resolves at `<origin>/_aerogel/file/<token>`.
    files: ?[]const LaunchFileGrant = null,
};

/// Grant `entries` into `registry` under `scope`. Failures (missing file, not
/// a regular file, unreadable, OOM) are logged and skipped; launch-argument
/// grants are best-effort and must never prevent a window from opening.
/// Strings in the returned slice are allocated from `allocator` (typically a
/// per-launch arena).
pub fn grantFiles(
    allocator: std.mem.Allocator,
    tag: []const u8,
    registry: *FileGrants,
    entries: []const protocol.LaunchFile,
    scope: u64,
) []LaunchFileGrant {
    var out: std.ArrayList(LaunchFileGrant) = .empty;
    for (entries) |entry| {
        if (entry.path.len == 0) continue;
        if (!std.fs.path.isAbsolute(entry.path)) {
            log_mod.logger.warn("[{s}] Skipping non-absolute launch file path '{s}'", .{ tag, entry.path });
            continue;
        }
        if (entry.read == false and entry.write == false) continue;

        const info = registry.grantWithInfoScoped(entry.path, .{
            .read = entry.read,
            .write = entry.write,
        }, scope) catch |err| {
            log_mod.logger.warn("[{s}] Refusing to grant launch file '{s}': {any}", .{ tag, entry.path, err });
            continue;
        };
        const path_copy = allocator.dupe(u8, info.path) catch {
            registry.allocator.free(info.path);
            continue;
        };
        registry.allocator.free(info.path);
        const token_copy = allocator.dupe(u8, &info.token) catch {
            allocator.free(path_copy);
            continue;
        };
        var etag_buf: [96]u8 = undefined;
        const etag_copy = allocator.dupe(u8, info.identity.formatTag(&etag_buf)) catch {
            allocator.free(path_copy);
            allocator.free(token_copy);
            continue;
        };
        out.append(allocator, .{
            .path = path_copy,
            .token = token_copy,
            .etag = etag_copy,
            .size = info.identity.size,
            .mtimeMs = info.identity.mtimeMs(),
            .mode = info.mode,
            .read = entry.read,
            .write = entry.write,
        }) catch {
            allocator.free(path_copy);
            allocator.free(token_copy);
            allocator.free(etag_copy);
            continue;
        };
    }
    return out.toOwnedSlice(allocator) catch &.{};
}
