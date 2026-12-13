//! Behaviour tests. Short examples live next to each declaration in root.zig.

const std = @import("std");
const zmph = @import("root.zig");
const testing = std.testing;

const http_headers = [_][]const u8{
    "accept",            "accept-encoding", "accept-language", "authorization",
    "cache-control",     "connection",      "content-length",  "content-type",
    "cookie",            "date",            "etag",            "host",
    "if-modified-since", "if-none-match",   "location",        "origin",
    "referer",           "server",          "set-cookie",      "user-agent",
};

test "Set: every key maps to its own index" {
    const H = zmph.Set(&http_headers);
    for (http_headers, 0..) |key, i| {
        try testing.expectEqual(@as(?usize, i), H.getIndex(key));
    }
}

test "Set: non-members are rejected" {
    const H = zmph.Set(&http_headers);
    for ([_][]const u8{ "", "Host", "hos", "hostt", "x-forwarded-for", "accept\x00" }) |key| {
        try testing.expectEqual(@as(?usize, null), H.getIndex(key));
    }
}

test "Set: single key" {
    const S = zmph.Set(&.{"only"});
    try testing.expectEqual(@as(?usize, 0), S.getIndex("only"));
    try testing.expect(!S.contains("other"));
}

test "Set: empty-string key is a valid key" {
    const S = zmph.Set(&.{ "", "a", "b" });
    try testing.expectEqual(@as(?usize, 0), S.getIndex(""));
    try testing.expectEqual(@as(?usize, 2), S.getIndex("b"));
}

test "Map" {
    const Status = zmph.Map(u16, &.{
        .{ "ok", 200 },
        .{ "not_found", 404 },
        .{ "teapot", 418 },
    });
    try testing.expectEqual(@as(?u16, 418), Status.get("teapot"));
    try testing.expectEqual(@as(?u16, null), Status.get("gone"));
}

test "EnumParser" {
    const Method = enum { GET, HEAD, POST, PUT, DELETE, CONNECT, OPTIONS, TRACE, PATCH };
    const P = zmph.EnumParser(Method);
    try testing.expectEqual(@as(?Method, .PATCH), P.parse("PATCH"));
    try testing.expectEqual(@as(?Method, null), P.parse("get"));
    inline for (comptime std.meta.tags(Method)) |tag| {
        try testing.expectEqual(@as(?Method, tag), P.parse(@tagName(tag)));
    }
}

fn generatedKeys(comptime n: usize) [n][]const u8 {
    @setEvalBranchQuota(n * 1000);
    var ks: [n][]const u8 = undefined;
    for (&ks, 0..) |*k, i| k.* = std.fmt.comptimePrint("key_{d}", .{i});
    return ks;
}

test "Set: a few hundred comptime keys" {
    const keys = comptime generatedKeys(500);
    const S = zmph.Set(&keys);
    for (keys, 0..) |key, i| try testing.expectEqual(@as(?usize, i), S.getIndex(key));
    try testing.expectEqual(@as(?usize, null), S.getIndex("key_500"));
}

test "runtime: duplicate key is reported" {
    const keys = [_][]const u8{ "a", "b", "c", "b" };
    var diag: zmph.construct.Diagnostic = .{};
    try testing.expectError(error.DuplicateKey, zmph.Table.init(testing.allocator, &keys, &diag));
    try testing.expectEqual([2]u32{ 1, 3 }, diag.duplicate);
}

test "runtime: empty key set is an error" {
    try testing.expectError(error.EmptyKeySet, zmph.Table.init(testing.allocator, &.{}, null));
}

test "runtime: large random key sets are perfect and minimal" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const rand = prng.random();

    for ([_]usize{ 1, 2, 3, 7, 100, 1_000, 20_000 }) |n| {
        // Distinct keys: the index in a fixed width, then random bytes. The
        // fixed-width prefix is what makes them unique; a variable-length
        // random prefix before the index isn't ("1" ++ "97" == "" ++ "197").
        // `u32` rather than `usize` keeps the random sequence, and so the
        // keys, the same on 32- and 64-bit targets.
        const storage = try gpa.alloc([24]u8, n);
        defer gpa.free(storage);
        const keys = try gpa.alloc([]const u8, n);
        defer gpa.free(keys);
        for (storage, keys, 0..) |*buf, *key, i| {
            _ = std.fmt.bufPrint(buf[0..8], "{x:0>8}", .{i}) catch unreachable;
            const suffix_len = rand.uintAtMost(u32, 12);
            rand.bytes(buf[8..][0..suffix_len]);
            key.* = buf[0 .. 8 + suffix_len];
        }

        const t = try zmph.Table.init(gpa, keys, null);
        defer t.deinit(gpa);

        const seen = try gpa.alloc(bool, n);
        defer gpa.free(seen);
        @memset(seen, false);
        for (keys, 0..) |key, i| {
            const slot = zmph.construct.slotOf(t.seed, t.pilots, t.remap, n, key);
            try testing.expect(!seen[slot]);
            seen[slot] = true;
            try testing.expectEqual(@as(?usize, i), t.getIndex(key));
        }
    }
}

test "fuzz: arbitrary input never crashes and never false-positives" {
    const H = zmph.Set(&http_headers);
    try testing.fuzz(H, struct {
        fn run(_: type, smith: *testing.Smith) !void {
            var buf: [64]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            if (H.getIndex(input)) |i| try testing.expectEqualStrings(http_headers[i], input);
        }
    }.run, .{});
}
