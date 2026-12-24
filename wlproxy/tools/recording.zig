//! Raw stream recording for regenerating the proxy's binary replay fixtures.
const std = @import("std");
const linux = std.os.linux;

pub const Recording = struct {
    client_to_server: linux.fd_t = -1,
    server_to_client: linux.fd_t = -1,

    pub fn open(dir: []const u8, connection_id: u32) Recording {
        return .{
            .client_to_server = openFile(dir, connection_id, "c2s"),
            .server_to_client = openFile(dir, connection_id, "s2c"),
        };
    }

    pub fn close(self: Recording) void {
        if (self.client_to_server >= 0) _ = linux.close(self.client_to_server);
        if (self.server_to_client >= 0) _ = linux.close(self.server_to_client);
    }
};

fn openFile(dir: []const u8, connection_id: u32, suffix: []const u8) linux.fd_t {
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/conn-{d}-{s}.bin", .{ dir, connection_id, suffix }, 0) catch return -1;
    const result = linux.open(path.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o600);
    if (linux.errno(result) != .SUCCESS) return -1;
    return @intCast(result);
}
