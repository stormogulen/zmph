//! Lookup cost: zmph.Set vs std.StaticStringMap, same keys, same queries.
//!
//!     zig build bench -Doptimize=ReleaseFast
//!
//! Each workload runs half hits, half near-misses (a key with its last byte
//! changed), in a fixed shuffled order from a seeded PRNG. Every timing is
//! the best of several runs.

const std = @import("std");
const zmph = @import("zmph");

const http_headers = [_][]const u8{
    "accept",            "accept-encoding", "accept-language", "authorization",
    "cache-control",     "connection",      "content-length",  "content-type",
    "cookie",            "date",            "etag",            "host",
    "if-modified-since", "if-none-match",   "location",        "origin",
    "referer",           "server",          "set-cookie",      "user-agent",
};

fn generatedKeys(comptime n: usize) [n][]const u8 {
    @setEvalBranchQuota(n * 1000);
    var keys: [n][]const u8 = undefined;
    for (&keys, 0..) |*key, i| key.* = std.fmt.comptimePrint("identifier_{d}", .{i * 7919});
    return keys;
}

const many_keys = generatedKeys(500);

fn StdMap(comptime keys: []const []const u8) type {
    const kvs = comptime blk: {
        var list: [keys.len]struct { []const u8, usize } = undefined;
        for (&list, keys, 0..) |*kv, key, i| kv.* = .{ key, i };
        break :blk list;
    };
    return struct {
        const map: std.StaticStringMap(usize) = .initComptime(kvs);
    };
}

const rounds = 2000;
const runs = 7;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const out = &stdout.interface;

    try out.print("{s:<24} {s:>6} {s:>12} {s:>12}\n", .{ "workload", "keys", "zmph ns", "std ns" });
    try runWorkload(gpa, io, out, "http headers", &http_headers);
    try runWorkload(gpa, io, out, "generated identifiers", &many_keys);
    try out.flush();
}

fn runWorkload(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    name: []const u8,
    comptime keys: []const []const u8,
) !void {
    const Set = zmph.Set(keys);
    const map = StdMap(keys).map;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const queries = try makeQueries(arena.allocator(), keys);

    const zmph_ns = best(io, queries, struct {
        fn lookup(key: []const u8) ?usize {
            return Set.getIndex(key);
        }
    }.lookup);
    const std_ns = best(io, queries, struct {
        fn lookup(key: []const u8) ?usize {
            return map.get(key);
        }
    }.lookup);
    try out.print("{s:<24} {d:>6} {d:>12.2} {d:>12.2}\n", .{ name, keys.len, zmph_ns, std_ns });
}

/// Best-of-`runs` nanoseconds per lookup.
fn best(io: std.Io, queries: []const []const u8, comptime lookup: fn ([]const u8) ?usize) f64 {
    var best_ns: i96 = std.math.maxInt(i96);
    for (0..runs) |_| {
        const start = std.Io.Clock.awake.now(io);
        var found: usize = 0;
        for (0..rounds) |_| {
            for (queries) |query| {
                if (lookup(query) != null) found += 1;
            }
        }
        std.mem.doNotOptimizeAway(found);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        best_ns = @min(best_ns, elapsed);
    }
    const lookups: f64 = @floatFromInt(rounds * queries.len);
    return @as(f64, @floatFromInt(best_ns)) / lookups;
}

/// Every key once, plus every key with its last byte changed, shuffled.
/// Everything is allocated from `arena`.
fn makeQueries(arena: std.mem.Allocator, keys: []const []const u8) ![]const []const u8 {
    const queries = try arena.alloc([]const u8, keys.len * 2);
    for (keys, queries[0..keys.len]) |key, *query| query.* = key;
    for (keys, queries[keys.len..]) |key, *query| {
        const miss = try arena.dupe(u8, key);
        miss[miss.len - 1] ^= 0x20;
        query.* = miss;
    }
    var prng = std.Random.DefaultPrng.init(0xBE7C4);
    prng.random().shuffle([]const u8, queries);
    return queries;
}
