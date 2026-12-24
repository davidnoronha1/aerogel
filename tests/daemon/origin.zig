const subject = @import("../../src-zig/daemon/origin.zig");
const std = @import("std");
const MAX_LABEL_LEN = subject.MAX_LABEL_LEN;
const isCleanDnsLabel = subject.isCleanDnsLabel;
const sanitizeAppSlug = subject.sanitizeAppSlug;
const parseHostHeader = subject.parseHostHeader;
const extractLocalhostSlug = subject.extractLocalhostSlug;
const routeHostToSlug = subject.routeHostToSlug;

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
    try std.testing.expectEqualStrings("app-a", routeHostToSlug("app-a.localhost:12345", 12345).?);
    try std.testing.expect(routeHostToSlug("app-a.localhost:9999", 12345) == null);
    try std.testing.expect(routeHostToSlug("app-a.localhost", 12345) == null);
    try std.testing.expect(routeHostToSlug("localhost:12345", 12345) == null);
    try std.testing.expect(routeHostToSlug("127.0.0.1:12345", 12345) == null);
    try std.testing.expect(routeHostToSlug("sub.app-a.localhost:12345", 12345) == null);
}
