//! Minimal incremental HTTP/1.1 request framing for the daemon's non-blocking
//! connections (`http_conn.zig`).
//!
//! It only answers the questions the event loop needs before a request can be
//! handed to the shared middleware stack: where the head ends, whether the
//! head is acceptable, and how long the body is (Content-Length or chunked).
//! Semantic parsing of the head is still done by `std.http.Server` over the
//! complete, buffered head, so handlers see exactly what standalone mode gives
//! them. Nothing here does I/O or allocates.

const std = @import("std");

/// Largest request head accepted (request line + headers + blank line).
pub const max_head_bytes: usize = 8 * 1024;
/// Most header lines accepted in one head.
pub const max_header_lines: usize = 100;

pub const HeadEnd = union(enum) {
    /// No blank line yet; read more.
    incomplete,
    /// The head is `buf[0..len]`; bytes after it belong to the body (or to a
    /// pipelined request, or to a WebSocket stream after an upgrade).
    complete: usize,
    /// The head does not fit in `limit` bytes (reply 431).
    too_large,
    /// The request starts with a blank line (reply 400).
    bad,
};

/// Find the end of the request head in `buf`, accepting CRLF or bare LF line
/// endings. Only the first `limit` bytes are considered.
pub fn findHeadEnd(buf: []const u8, limit: usize) HeadEnd {
    var line_start: usize = 0;
    const n = @min(buf.len, limit);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (buf[i] != '\n') continue;
        const line = buf[line_start..i];
        const empty = line.len == 0 or (line.len == 1 and line[0] == '\r');
        if (empty) {
            if (line_start == 0) return .bad;
            return .{ .complete = i + 1 };
        }
        line_start = i + 1;
    }
    if (buf.len >= limit) return .too_large;
    return .incomplete;
}

pub const Head = struct {
    method: []const u8,
    target: []const u8,
    http10: bool,
    /// Declared body length; null when absent (and not chunked).
    content_length: ?u64 = null,
    chunked: bool = false,
    expect_continue: bool = false,
    /// `Connection: close` was sent.
    close: bool = false,

    /// Whether another request may follow this one on the same connection.
    /// Chunked bodies are never reused: the loop reads them without knowing
    /// where they end, so bytes of a following request would be lost.
    pub fn reusable(self: Head) bool {
        return !self.http10 and !self.close and !self.chunked;
    }

    pub fn hasBody(self: Head) bool {
        return self.chunked or (self.content_length orelse 0) > 0;
    }
};

pub const HeadError = error{
    /// Malformed request line or header (reply 400).
    BadRequest,
    /// More than `max_header_lines` headers (reply 431).
    TooManyHeaders,
    /// A transfer coding other than `chunked` (reply 501).
    UnsupportedTransferEncoding,
    /// An `Expect` other than `100-continue` (reply 417).
    ExpectationFailed,
};

fn isTokenChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn trimCr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

/// Validate a complete head (as returned by `findHeadEnd`) and extract the
/// framing fields. Rejects request smuggling shapes: both Content-Length and
/// Transfer-Encoding, conflicting Content-Lengths, folded header lines.
pub fn parseHead(head: []const u8) HeadError!Head {
    var lines = std.mem.splitScalar(u8, head, '\n');
    const request_line = trimCr(lines.next() orelse return error.BadRequest);

    const sp1 = std.mem.indexOfScalar(u8, request_line, ' ') orelse return error.BadRequest;
    const sp2 = std.mem.lastIndexOfScalar(u8, request_line, ' ') orelse return error.BadRequest;
    if (sp2 <= sp1) return error.BadRequest;
    const method = request_line[0..sp1];
    const target = request_line[sp1 + 1 .. sp2];
    const version = request_line[sp2 + 1 ..];
    if (method.len == 0 or target.len == 0) return error.BadRequest;
    for (method) |c| if (!isTokenChar(c)) return error.BadRequest;
    for (target) |c| if (c <= ' ' or c == 0x7f) return error.BadRequest;
    const http10 = if (std.mem.eql(u8, version, "HTTP/1.1"))
        false
    else if (std.mem.eql(u8, version, "HTTP/1.0"))
        true
    else
        return error.BadRequest;

    var result: Head = .{ .method = method, .target = target, .http10 = http10 };
    var saw_te = false;
    var count: usize = 0;
    while (lines.next()) |raw| {
        const line = trimCr(raw);
        if (line.len == 0) break;
        count += 1;
        if (count > max_header_lines) return error.TooManyHeaders;
        if (line[0] == ' ' or line[0] == '\t') return error.BadRequest; // obsolete folding
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = line[0..colon];
        if (name.len == 0) return error.BadRequest;
        for (name) |c| if (!isTokenChar(c)) return error.BadRequest;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (value.len == 0 or value.len > 19) return error.BadRequest;
            for (value) |c| if (c < '0' or c > '9') return error.BadRequest;
            const len = std.fmt.parseInt(u64, value, 10) catch return error.BadRequest;
            if (result.content_length) |prev| {
                if (prev != len) return error.BadRequest;
            }
            result.content_length = len;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (saw_te) return error.BadRequest;
            saw_te = true;
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnsupportedTransferEncoding;
            result.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var tokens = std.mem.splitScalar(u8, value, ',');
            while (tokens.next()) |t| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, t, " \t"), "close")) result.close = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            if (!std.ascii.eqlIgnoreCase(value, "100-continue")) return error.ExpectationFailed;
            result.expect_continue = true;
        }
    }
    if (result.chunked and result.content_length != null) return error.BadRequest;
    if (result.chunked and http10) return error.BadRequest;
    return result;
}

/// Incremental decoder for `Transfer-Encoding: chunked` bodies. Feed it
/// whatever bytes arrived; it returns how many it consumed and the slice of
/// body data among them (at most one contiguous run per call).
pub const ChunkedDecoder = struct {
    state: State = .size,
    remaining: u64 = 0,
    digits: u8 = 0,

    const State = enum { size, ext, size_lf, data, data_cr, data_lf, trailer_start, trailer_line, trailer_lf, done };

    pub const Error = error{BadChunk};
    pub const Step = struct { consumed: usize, data: []const u8 };

    pub fn isDone(self: *const ChunkedDecoder) bool {
        return self.state == .done;
    }

    pub fn feed(self: *ChunkedDecoder, in: []const u8) Error!Step {
        var i: usize = 0;
        while (i < in.len) {
            const c = in[i];
            switch (self.state) {
                .done => break,
                .size => {
                    if (std.fmt.charToDigit(c, 16)) |d| {
                        if (self.digits >= 15) return error.BadChunk;
                        self.remaining = self.remaining * 16 + d;
                        self.digits += 1;
                    } else |_| {
                        if (self.digits == 0) return error.BadChunk;
                        switch (c) {
                            ';', ' ', '\t' => self.state = .ext,
                            '\r' => self.state = .size_lf,
                            '\n' => self.endSizeLine(),
                            else => return error.BadChunk,
                        }
                    }
                    i += 1;
                },
                .ext => {
                    if (c == '\r') self.state = .size_lf else if (c == '\n') self.endSizeLine();
                    i += 1;
                },
                .size_lf => {
                    if (c != '\n') return error.BadChunk;
                    self.endSizeLine();
                    i += 1;
                },
                .data => {
                    const take: usize = @intCast(@min(self.remaining, in.len - i));
                    self.remaining -= take;
                    if (self.remaining == 0) self.state = .data_cr;
                    return .{ .consumed = i + take, .data = in[i .. i + take] };
                },
                .data_cr => {
                    if (c == '\r') self.state = .data_lf else if (c == '\n') self.state = .size else return error.BadChunk;
                    i += 1;
                },
                .data_lf => {
                    if (c != '\n') return error.BadChunk;
                    self.state = .size;
                    i += 1;
                },
                .trailer_start => {
                    if (c == '\r') self.state = .trailer_lf else if (c == '\n') self.state = .done else self.state = .trailer_line;
                    i += 1;
                },
                .trailer_line => {
                    if (c == '\n') self.state = .trailer_start;
                    i += 1;
                },
                .trailer_lf => {
                    if (c != '\n') return error.BadChunk;
                    self.state = .done;
                    i += 1;
                },
            }
        }
        return .{ .consumed = i, .data = in[0..0] };
    }

    fn endSizeLine(self: *ChunkedDecoder) void {
        self.digits = 0;
        self.state = if (self.remaining == 0) .trailer_start else .data;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "http_parse: head end found only once the blank line arrives (byte by byte)" {
    const req = "GET /a HTTP/1.1\r\nHost: x\r\n\r\n";
    var i: usize = 0;
    while (i < req.len) : (i += 1) {
        try std.testing.expectEqual(HeadEnd.incomplete, findHeadEnd(req[0..i], max_head_bytes));
    }
    try std.testing.expectEqual(HeadEnd{ .complete = req.len }, findHeadEnd(req, max_head_bytes));
    // Bare LF line endings are accepted too.
    try std.testing.expectEqual(HeadEnd{ .complete = 24 }, findHeadEnd("GET / HTTP/1.1\nHost: x\n\n", max_head_bytes));
}

test "http_parse: pipelined requests split at the first head and parse in turn" {
    const two = "GET /one HTTP/1.1\r\nHost: a\r\n\r\nPUT /two HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabcGET /three HTTP/1.1\r\n\r\n";
    const first_len = findHeadEnd(two, max_head_bytes).complete;
    const h1 = try parseHead(two[0..first_len]);
    try std.testing.expectEqualStrings("GET", h1.method);
    try std.testing.expectEqualStrings("/one", h1.target);
    try std.testing.expect(!h1.hasBody());

    const rest = two[first_len..];
    const second_len = findHeadEnd(rest, max_head_bytes).complete;
    const h2 = try parseHead(rest[0..second_len]);
    try std.testing.expectEqualStrings("PUT", h2.method);
    try std.testing.expectEqual(@as(?u64, 3), h2.content_length);
    try std.testing.expectEqualStrings("abc", rest[second_len .. second_len + 3]);

    const third = rest[second_len + 3 ..];
    const h3 = try parseHead(third[0..findHeadEnd(third, max_head_bytes).complete]);
    try std.testing.expectEqualStrings("/three", h3.target);
}

test "http_parse: bad requests are rejected" {
    const E = HeadError;
    try std.testing.expectError(E.BadRequest, parseHead("GET\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("GET / HTTP/2.0\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("G(T / HTTP/1.1\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("GET /a b HTTP/1.1\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("GET / HTTP/1.1\r\nNoColon\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("GET / HTTP/1.1\r\nBad Name: v\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("GET / HTTP/1.1\r\nA: b\r\n folded\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("PUT / HTTP/1.1\r\nContent-Length: 1x\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("PUT / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"));
    try std.testing.expectError(E.BadRequest, parseHead("PUT / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try std.testing.expectError(E.UnsupportedTransferEncoding, parseHead("PUT / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try std.testing.expectError(E.ExpectationFailed, parseHead("PUT / HTTP/1.1\r\nExpect: magic\r\n\r\n"));
    try std.testing.expectEqual(HeadEnd.bad, findHeadEnd("\r\nGET / HTTP/1.1\r\n\r\n", max_head_bytes));

    // Equal duplicate Content-Length values are tolerated.
    const ok = try parseHead("PUT / HTTP/1.1\r\nContent-Length: 4\r\ncontent-length: 4\r\nExpect: 100-continue\r\n\r\n");
    try std.testing.expectEqual(@as(?u64, 4), ok.content_length);
    try std.testing.expect(ok.expect_continue);
}

test "http_parse: which requests allow the connection to be reused" {
    try std.testing.expect((try parseHead("GET / HTTP/1.1\r\n\r\n")).reusable());
    try std.testing.expect((try parseHead("GET / HTTP/1.1\r\nConnection: keep-alive\r\n\r\n")).reusable());
    try std.testing.expect(!(try parseHead("GET / HTTP/1.0\r\n\r\n")).reusable());
    try std.testing.expect(!(try parseHead("GET / HTTP/1.1\r\nConnection: TE, Close\r\n\r\n")).reusable());
    try std.testing.expect(!(try parseHead("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")).reusable());
}

test "http_parse: header size and count limits" {
    var big: [max_head_bytes + 64]u8 = undefined;
    @memset(&big, 'a');
    @memcpy(big[0..18], "GET / HTTP/1.1\r\nX:");
    try std.testing.expectEqual(HeadEnd.too_large, findHeadEnd(&big, max_head_bytes));
    // A head that ends exactly at the limit is still accepted.
    var exact: [64]u8 = undefined;
    @memset(&exact, 'a');
    @memcpy(exact[0..18], "GET / HTTP/1.1\r\nX:");
    @memcpy(exact[60..64], "\r\n\r\n");
    try std.testing.expectEqual(HeadEnd{ .complete = 64 }, findHeadEnd(&exact, 64));
    try std.testing.expectEqual(HeadEnd.too_large, findHeadEnd(&exact, 63));

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "GET / HTTP/1.1\r\n");
    var i: usize = 0;
    while (i <= max_header_lines) : (i += 1) try many.appendSlice(std.testing.allocator, "A: b\r\n");
    try many.appendSlice(std.testing.allocator, "\r\n");
    try std.testing.expectError(error.TooManyHeaders, parseHead(many.items));
}

test "http_parse: chunked decoder handles arbitrary splits, extensions and trailers" {
    const body = "4;ext=1\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\nTrailer: x\r\n\r\nNEXT";
    var split: usize = 1;
    while (split <= body.len) : (split += 1) {
        var dec: ChunkedDecoder = .{};
        var out: [64]u8 = undefined;
        var out_len: usize = 0;
        var pos: usize = 0;
        while (pos < body.len and !dec.isDone()) {
            const end = @min(body.len, pos + split);
            const step = try dec.feed(body[pos..end]);
            @memcpy(out[out_len .. out_len + step.data.len], step.data);
            out_len += step.data.len;
            pos += step.consumed;
        }
        try std.testing.expect(dec.isDone());
        try std.testing.expectEqualStrings("Wikipedia in\r\n\r\nchunks.", out[0..out_len]);
        try std.testing.expectEqualStrings("NEXT", body[pos..]);
    }

    try std.testing.expectError(error.BadChunk, drainChunked("zz\r\n"));
    try std.testing.expectError(error.BadChunk, drainChunked("1\r\nab"));
    try std.testing.expectError(error.BadChunk, drainChunked("1000000000000000\r\n"));
}

fn drainChunked(in: []const u8) !void {
    var dec: ChunkedDecoder = .{};
    var pos: usize = 0;
    while (pos < in.len and !dec.isDone()) {
        const step = try dec.feed(in[pos..]);
        if (step.consumed == 0) break;
        pos += step.consumed;
    }
}
