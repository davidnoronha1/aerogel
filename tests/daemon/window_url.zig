const subject = @import("../../src-zig/daemon/window_url.zig");
const std = @import("std");
const validateWindowUrl = subject.validateWindowUrl;
const windowUrlMatches = subject.windowUrlMatches;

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
