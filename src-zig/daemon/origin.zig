//! Per-app origin derivation and Host-header routing for the daemon HTTP server.
//!
//! Each app runs on its own distinct origin:
//!   `http://<slug>.localhost:<port>`
//! Chromium resolves `*.localhost` to loopback (RFC 6761) without DNS or
//! `/etc/hosts`, giving each tool separate localStorage, IndexedDB, cookies,
//! service workers, and strict WebSocket Origin isolation on one shared port.

const std = @import("std");

pub const MAX_LABEL_LEN: usize = 63;

pub const HostParts = struct {
    /// Lowercased hostname without brackets or port (slice into caller buffer or static).
    host: []const u8,
    port: ?u16,
};

fn isDnsLabelChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
}

fn isCleanDnsLabel(s: []const u8) bool {
    if (s.len == 0 or s.len > MAX_LABEL_LEN) return false;
    if (s[0] == '-' or s[s.len - 1] == '-') return false;
    for (s) |c| {
        if (!isDnsLabelChar(c)) return false;
    }
    return true;
}

/// Derive a DNS-safe, collision-resistant label (≤ 63 chars) from `raw_app_id`.
///
/// - If `raw_app_id` is already a valid lowercase DNS label, it is returned verbatim.
/// - Otherwise, it is normalized (lowercase, non-alnum -> `-`, collapsed, trimmed)
///   and suffixed with a short hash of the original string so distinct IDs like
///   `"My App!"` and `"my-app?"` cannot collide.
pub fn sanitizeAppSlug(allocator: std.mem.Allocator, raw_app_id: []const u8) ![]u8 {
    if (isCleanDnsLabel(raw_app_id)) {
        return try allocator.dupe(u8, raw_app_id);
    }

    var buf: [MAX_LABEL_LEN]u8 = undefined;
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, raw_app_id));
    var hash_buf: [8]u8 = undefined;
    const hash_hex = std.fmt.bufPrint(&hash_buf, "{x:0>8}", .{hash}) catch unreachable;

    // Reserve "-XXXXXXXX" (9 bytes) at the end for the hash suffix.
    const max_prefix = MAX_LABEL_LEN - 9;
    var n: usize = 0;
    var last_dash = true; // trims leading dashes
    for (raw_app_id) |ch| {
        if (n >= max_prefix) break;
        const low = std.ascii.toLower(ch);
        if ((low >= 'a' and low <= 'z') or (low >= '0' and low <= '9')) {
            buf[n] = low;
            n += 1;
            last_dash = false;
        } else if (!last_dash) {
            buf[n] = '-';
            n += 1;
            last_dash = true;
        }
    }
    while (n > 0 and buf[n - 1] == '-') : (n -= 1) {}
    if (n == 0) {
        const prefix = "app";
        @memcpy(buf[0..prefix.len], prefix);
        n = prefix.len;
    }
    buf[n] = '-';
    n += 1;
    @memcpy(buf[n .. n + hash_hex.len], hash_hex);
    n += hash_hex.len;

    return try allocator.dupe(u8, buf[0..n]);
}

/// Format `http://<slug>.localhost:<port>`.
pub fn formatOrigin(allocator: std.mem.Allocator, slug: []const u8, port: u16) ![]u8 {
    return try std.fmt.allocPrint(allocator, "http://{s}.localhost:{d}", .{ slug, port });
}

/// Format `<slug>.localhost:<port>` (the expected HTTP Host header value).
pub fn formatHostHeader(allocator: std.mem.Allocator, slug: []const u8, port: u16) ![]u8 {
    return try std.fmt.allocPrint(allocator, "{s}.localhost:{d}", .{ slug, port });
}

/// Parse an HTTP `Host` header into hostname and optional port.
/// Returns `null` if malformed (empty, invalid port, whitespace inside, etc.).
pub fn parseHostHeader(raw: []const u8) ?HostParts {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;

    if (trimmed[0] == '[') {
        const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return null;
        const host = trimmed[1..close];
        if (host.len == 0) return null;
        const rest = trimmed[close + 1 ..];
        if (rest.len == 0) return .{ .host = host, .port = null };
        if (rest[0] != ':') return null;
        const port = std.fmt.parseInt(u16, rest[1..], 10) catch return null;
        return .{ .host = host, .port = port };
    }

    if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
        const host = trimmed[0..colon];
        if (host.len == 0) return null;
        const port_str = trimmed[colon + 1 ..];
        // Reject multiple colons outside IPv6 brackets
        if (std.mem.indexOfScalar(u8, port_str, ':') != null) return null;
        const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
        return .{ .host = host, .port = port };
    }

    return .{ .host = trimmed, .port = null };
}

/// Extract the `<slug>` from a `<slug>.localhost` hostname (case-insensitive).
/// Returns `null` if `hostname` is bare `localhost`, `127.0.0.1`, nested subdomain
/// (`a.b.localhost`), or any other host.
pub fn extractLocalhostSlug(hostname: []const u8) ?[]const u8 {
    const suffix = ".localhost";
    if (hostname.len <= suffix.len) return null;
    const tail = hostname[hostname.len - suffix.len ..];
    if (!std.ascii.eqlIgnoreCase(tail, suffix)) return null;
    const slug = hostname[0 .. hostname.len - suffix.len];
    if (slug.len == 0) return null;
    // Reject nested subdomains like `evil.app.localhost`
    if (std.mem.indexOfScalar(u8, slug, '.') != null) return null;
    return slug;
}

/// Strict origin check for daemon mode: matches `expected_origin` exactly
/// (case-insensitive). Does NOT alias `localhost` ↔ `127.0.0.1` or allow
/// sibling `<other-app>.localhost` origins.
pub fn matchesStrictOrigin(origin_header: ?[]const u8, expected_origin: []const u8) bool {
    const orig = origin_header orelse return false;
    return std.ascii.eqlIgnoreCase(orig, expected_origin);
}

/// Route a raw HTTP `Host` header + daemon port to an app slug.
/// Enforces that if a port is present (or always when `require_port` is true),
/// it matches `expected_port`.
pub fn routeHostToSlug(raw_host_header: ?[]const u8, expected_port: u16, require_port: bool) ?[]const u8 {
    const raw = raw_host_header orelse return null;
    const parts = parseHostHeader(raw) orelse return null;
    if (parts.port) |p| {
        if (p != expected_port) return null;
    } else if (require_port) {
        return null;
    }
    return extractLocalhostSlug(parts.host);
}

test "origin: sanitizeAppSlug preserves clean labels" {
    const alloc = std.testing.allocator;
    const uuid = "135ca1f2-9a6c-4823-9b6f-97cc9249fed2";
    const s1 = try sanitizeAppSlug(alloc, uuid);
    defer alloc.free(s1);
    try std.testing.expectEqualStrings(uuid, s1);

    const s2 = try sanitizeAppSlug(alloc, "md-pdf");
    defer alloc.free(s2);
    try std.testing.expectEqualStrings("md-pdf", s2);
}

test "origin: sanitizeAppSlug normalizes and prevents collisions" {
    const alloc = std.testing.allocator;
    const a = try sanitizeAppSlug(alloc, "My App!");
    defer alloc.free(a);
    const b = try sanitizeAppSlug(alloc, "my-app?");
    defer alloc.free(b);

    try std.testing.expect(isCleanDnsLabel(a));
    try std.testing.expect(isCleanDnsLabel(b));
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expect(std.mem.startsWith(u8, a, "my-app-"));

    const empty = try sanitizeAppSlug(alloc, "!!!");
    defer alloc.free(empty);
    try std.testing.expect(isCleanDnsLabel(empty));
    try std.testing.expect(std.mem.startsWith(u8, empty, "app-"));

    const long: [120]u8 = @splat('a');
    const sl = try sanitizeAppSlug(alloc, &long);
    defer alloc.free(sl);
    try std.testing.expect(isCleanDnsLabel(sl));
    try std.testing.expect(sl.len <= MAX_LABEL_LEN);
}

test "origin: parseHostHeader and extractLocalhostSlug" {
    const p1 = parseHostHeader("md-pdf.localhost:45678").?;
    try std.testing.expectEqualStrings("md-pdf.localhost", p1.host);
    try std.testing.expectEqual(@as(?u16, 45678), p1.port);

    const p2 = parseHostHeader("localhost").?;
    try std.testing.expectEqualStrings("localhost", p2.host);
    try std.testing.expectEqual(@as(?u16, null), p2.port);

    const p3 = parseHostHeader("[::1]:8080").?;
    try std.testing.expectEqualStrings("::1", p3.host);
    try std.testing.expectEqual(@as(?u16, 8080), p3.port);

    try std.testing.expect(parseHostHeader("") == null);
    try std.testing.expect(parseHostHeader("foo:notaport") == null);
    try std.testing.expect(parseHostHeader("a:b:c") == null);

    try std.testing.expectEqualStrings("md-pdf", extractLocalhostSlug("md-pdf.localhost").?);
    try std.testing.expectEqualStrings("md-pdf", extractLocalhostSlug("md-pdf.LOCALHOST").?);
    try std.testing.expect(extractLocalhostSlug("localhost") == null);
    try std.testing.expect(extractLocalhostSlug(".localhost") == null);
    try std.testing.expect(extractLocalhostSlug("a.b.localhost") == null);
    try std.testing.expect(extractLocalhostSlug("127.0.0.1") == null);
    try std.testing.expect(extractLocalhostSlug("evil.com") == null);
}

test "origin: routeHostToSlug enforces port and subdomain" {
    try std.testing.expectEqualStrings("app-a", routeHostToSlug("app-a.localhost:12345", 12345, true).?);
    try std.testing.expect(routeHostToSlug("app-a.localhost:9999", 12345, true) == null);
    try std.testing.expect(routeHostToSlug("app-a.localhost", 12345, true) == null);
    try std.testing.expectEqualStrings("app-a", routeHostToSlug("app-a.localhost", 12345, false).?);
    try std.testing.expect(routeHostToSlug("localhost:12345", 12345, true) == null);
    try std.testing.expect(routeHostToSlug("127.0.0.1:12345", 12345, true) == null);
    try std.testing.expect(routeHostToSlug("sub.app-a.localhost:12345", 12345, true) == null);
}

test "origin: matchesStrictOrigin isolates apps" {
    try std.testing.expect(matchesStrictOrigin("http://app-a.localhost:5000", "http://app-a.localhost:5000"));
    try std.testing.expect(matchesStrictOrigin("HTTP://APP-A.LOCALHOST:5000", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin("http://app-b.localhost:5000", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin("http://localhost:5000", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin("http://127.0.0.1:5000", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin("http://app-a.localhost:5001", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin("null", "http://app-a.localhost:5000"));
    try std.testing.expect(!matchesStrictOrigin(null, "http://app-a.localhost:5000"));
}
