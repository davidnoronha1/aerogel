//! URL validation and matching for the daemon's `window` control command.
//!
//! Only `http://` URLs targeting `localhost`, `127.0.0.1`, or `*.localhost`
//! are accepted, and the daemon's own HTTP port is always refused.

const std = @import("std");

pub const WindowUrlError = error{
    InvalidUrl,
    UnsupportedScheme,
    InvalidHost,
    ForbiddenHost,
    InvalidPort,
    ForbiddenDaemonPort,
};

fn componentToRaw(comp: std.Uri.Component, buf: []u8) ![]const u8 {
    return comp.toRaw(buf);
}

pub fn isAllowedLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    const suffix = ".localhost";
    if (!std.mem.endsWith(u8, host, suffix)) return false;
    const prefix = host[0 .. host.len - suffix.len];
    if (prefix.len == 0 or prefix.len > 240) return false;
    var it = std.mem.splitScalar(u8, prefix, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
        }
    }
    return true;
}

/// Validate a URL requested via the daemon `window` command.
pub fn validateWindowUrl(url: []const u8, daemon_port: u16) WindowUrlError!void {
    if (url.len == 0 or url.len > 4096) return error.InvalidUrl;
    for (url) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return error.InvalidUrl;
    }

    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedScheme;
    if (uri.user != null or uri.password != null) return error.InvalidUrl;

    const host_comp = uri.host orelse return error.InvalidHost;
    var host_buf: [256]u8 = undefined;
    const host_raw = componentToRaw(host_comp, &host_buf) catch return error.InvalidHost;
    if (host_raw.len == 0) return error.InvalidHost;
    var lower_buf: [256]u8 = undefined;
    for (host_raw, 0..) |ch, i| lower_buf[i] = std.ascii.toLower(ch);
    const host = lower_buf[0..host_raw.len];

    if (!isAllowedLoopbackHost(host)) return error.ForbiddenHost;

    const port: u16 = uri.port orelse 80;
    if (port == 0) return error.InvalidPort;
    if (port == daemon_port) return error.ForbiddenDaemonPort;
}

/// Return true if `actual` refers to the same HTTP origin, path, and query as
/// `wanted` (ignoring URL fragment and treating empty path as `/`).
pub fn windowUrlMatches(wanted: []const u8, actual: []const u8) bool {
    const w = std.Uri.parse(wanted) catch return false;
    const a = std.Uri.parse(actual) catch return false;

    if (!std.ascii.eqlIgnoreCase(w.scheme, a.scheme)) return false;

    const w_host_comp = w.host orelse return false;
    const a_host_comp = a.host orelse return false;
    var wh_buf: [256]u8 = undefined;
    var ah_buf: [256]u8 = undefined;
    const wh = componentToRaw(w_host_comp, &wh_buf) catch return false;
    const ah = componentToRaw(a_host_comp, &ah_buf) catch return false;
    if (!std.ascii.eqlIgnoreCase(wh, ah)) return false;

    const wp: u16 = w.port orelse 80;
    const ap: u16 = a.port orelse 80;
    if (wp != ap) return false;

    var wp_buf: [2048]u8 = undefined;
    var ap_buf: [2048]u8 = undefined;
    const w_path_raw = componentToRaw(w.path, &wp_buf) catch return false;
    const a_path_raw = componentToRaw(a.path, &ap_buf) catch return false;
    const w_path = if (w_path_raw.len == 0) "/" else w_path_raw;
    const a_path = if (a_path_raw.len == 0) "/" else a_path_raw;
    if (!std.mem.eql(u8, w_path, a_path)) return false;

    var wq_buf: [2048]u8 = undefined;
    var aq_buf: [2048]u8 = undefined;
    const w_q: ?[]const u8 = if (w.query) |q| (componentToRaw(q, &wq_buf) catch return false) else null;
    const a_q: ?[]const u8 = if (a.query) |q| (componentToRaw(q, &aq_buf) catch return false) else null;
    if (w_q == null and a_q == null) return true;
    if (w_q == null or a_q == null) return false;
    return std.mem.eql(u8, w_q.?, a_q.?);
}

test "window_url: accepts allowed loopback http URLs" {
    try validateWindowUrl("http://localhost:12345/app.html", 22000);
    try validateWindowUrl("http://127.0.0.1:8080/", 22000);
    try validateWindowUrl("http://widget.localhost:9000/page?a=1", 22000);
    try validateWindowUrl("http://sub.widget.localhost:9000", 22000);
    try validateWindowUrl("http://LOCALHOST:9000/x", 22000);
}

test "window_url: rejects bad schemes, hosts, userinfo, control chars, and daemon port" {
    try std.testing.expectError(error.InvalidUrl, validateWindowUrl("", 22000));
    try std.testing.expectError(error.InvalidUrl, validateWindowUrl("http://localhost:8080/a b", 22000));
    try std.testing.expectError(error.InvalidUrl, validateWindowUrl("http://user@localhost:8080/", 22000));
    try std.testing.expectError(error.UnsupportedScheme, validateWindowUrl("https://localhost:8080/", 22000));
    try std.testing.expectError(error.UnsupportedScheme, validateWindowUrl("file:///etc/passwd", 22000));
    try std.testing.expectError(error.UnsupportedScheme, validateWindowUrl("javascript:alert(1)", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://example.com:8080/", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://[::1]:8080/", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://.localhost:8080/", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://a..localhost:8080/", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://notlocalhost:8080/", 22000));
    try std.testing.expectError(error.ForbiddenHost, validateWindowUrl("http://localhost.evil.com:8080/", 22000));
    try std.testing.expectError(error.InvalidPort, validateWindowUrl("http://localhost:0/", 22000));
    try std.testing.expectError(error.ForbiddenDaemonPort, validateWindowUrl("http://localhost:22000/page", 22000));
    try std.testing.expectError(error.ForbiddenDaemonPort, validateWindowUrl("http://127.0.0.1:22000/", 22000));
    try std.testing.expectError(error.ForbiddenDaemonPort, validateWindowUrl("http://app.localhost:22000/", 22000));
}

test "window_url: windowUrlMatches normalizes root path and ignores fragment" {
    try std.testing.expect(windowUrlMatches("http://localhost:8080", "http://localhost:8080/"));
    try std.testing.expect(windowUrlMatches("http://localhost:8080/app.html", "http://localhost:8080/app.html#sec"));
    try std.testing.expect(windowUrlMatches("http://LOCALHOST:8080/app.html?x=1", "http://localhost:8080/app.html?x=1"));
    try std.testing.expect(!windowUrlMatches("http://localhost:8080/a.html", "http://localhost:8080/b.html"));
    try std.testing.expect(!windowUrlMatches("http://localhost:8080/a.html", "http://localhost:8081/a.html"));
    try std.testing.expect(!windowUrlMatches("http://localhost:8080/a.html?x=1", "http://localhost:8080/a.html?x=2"));
}
