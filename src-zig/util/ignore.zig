const std = @import("std");

pub const Pattern = struct {
    pattern: []const u8,
    is_negated: bool,
    only_dir: bool,
    from_root: bool,
};

pub const IgnoreList = struct {
    allocator: std.mem.Allocator,
    patterns: std.array_list.Managed(Pattern),
    owned_lines: std.array_list.Managed([]u8),

    pub fn init(allocator: std.mem.Allocator) IgnoreList {
        return .{
            .allocator = allocator,
            .patterns = std.array_list.Managed(Pattern).init(allocator),
            .owned_lines = std.array_list.Managed([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *IgnoreList) void {
        self.patterns.deinit();
        for (self.owned_lines.items) |l| self.allocator.free(l);
        self.owned_lines.deinit();
    }

    pub fn addFile(self: *IgnoreList, io: std.Io, path: []const u8) !void {
        const content = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(10 * 1024 * 1024)) catch return;
        defer self.allocator.free(content);
        try self.addContent(content);
    }

    pub fn addContent(self: *IgnoreList, content: []const u8) !void {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            var line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            const is_negated = line[0] == '!';
            if (is_negated) line = line[1..];
            if (line.len == 0) continue;

            const only_dir = line[line.len - 1] == '/';
            if (only_dir) line = line[0 .. line.len - 1];
            if (line.len == 0) continue;

            const from_root = line[0] == '/';
            if (from_root) line = line[1..];
            if (line.len == 0) continue;

            const owned = try self.allocator.dupe(u8, line);
            try self.owned_lines.append(owned);

            try self.patterns.append(.{
                .pattern = owned,
                .is_negated = is_negated,
                .only_dir = only_dir,
                .from_root = from_root,
            });
        }
    }

    pub fn isIgnored(self: IgnoreList, path: []const u8, is_dir: bool) bool {
        var ignored = false;
        const norm_path = std.mem.trimStart(u8, path, "/");

        for (self.patterns.items) |pat| {
            if (pat.only_dir and !is_dir) {
                // If path is a file inside an ignored dir segment
                if (!matchesPath(norm_path, pat.pattern, pat.from_root, true)) continue;
            } else {
                if (!matchesPath(norm_path, pat.pattern, pat.from_root, is_dir)) continue;
            }

            if (pat.is_negated) {
                ignored = false;
            } else {
                ignored = true;
            }
        }
        return ignored;
    }

    fn matchesPath(path: []const u8, pat: []const u8, from_root: bool, is_dir: bool) bool {
        _ = is_dir;
        if (matchGlob(path, pat)) return true;

        if (!from_root) {
            if (std.mem.indexOfScalar(u8, pat, '/') == null) {
                var it = std.mem.splitScalar(u8, path, '/');
                while (it.next()) |segment| {
                    if (matchGlob(segment, pat)) return true;
                }
            } else {
                if (std.mem.endsWith(u8, path, pat)) return true;
                var it = std.mem.splitScalar(u8, path, '/');
                var rem = path;
                while (it.next()) |segment| {
                    if (matchGlob(rem, pat)) return true;
                    if (rem.len > segment.len) {
                        rem = rem[segment.len + 1 ..];
                    } else break;
                }
            }
        }
        return false;
    }

    fn matchGlob(name: []const u8, pat: []const u8) bool {
        if (std.mem.eql(u8, pat, "*")) return true;
        if (std.mem.indexOfScalar(u8, pat, '*') == null and std.mem.indexOfScalar(u8, pat, '?') == null) {
            return std.mem.eql(u8, name, pat);
        }
        var n_i: usize = 0;
        var p_i: usize = 0;
        var star_p: ?usize = null;
        var star_n: usize = 0;

        while (n_i < name.len) {
            if (p_i < pat.len and (pat[p_i] == '?' or pat[p_i] == name[n_i])) {
                n_i += 1;
                p_i += 1;
            } else if (p_i < pat.len and pat[p_i] == '*') {
                star_p = p_i;
                star_n = n_i;
                p_i += 1;
            } else if (star_p) |sp| {
                p_i = sp + 1;
                star_n += 1;
                n_i = star_n;
            } else {
                return false;
            }
        }

        while (p_i < pat.len and pat[p_i] == '*') p_i += 1;
        return p_i == pat.len;
    }
};

test "ignore list matching" {
    const testing = std.testing;
    var ignore = IgnoreList.init(testing.allocator);
    defer ignore.deinit();

    try ignore.addContent(
        \\# comment
        \\*.o
        \\node_modules/
        \\build/
        \\/secret.txt
        \\!keep.o
    );

    try testing.expect(ignore.isIgnored("foo.o", false));
    try testing.expect(!ignore.isIgnored("keep.o", false));
    try testing.expect(ignore.isIgnored("node_modules/pkg/index.js", false));
    try testing.expect(ignore.isIgnored("sub/node_modules/pkg/index.js", false));
    try testing.expect(ignore.isIgnored("build/output.bin", false));
    try testing.expect(ignore.isIgnored("secret.txt", false));
    try testing.expect(!ignore.isIgnored("sub/secret.txt", false));
    try testing.expect(!ignore.isIgnored("src/main.js", false));
}
