//! zmph — compile-time minimal perfect hash tables.
//!
//! Construction runs entirely at comptime and duplicate keys fail the build.
//! A lookup is one hash, one pilot load, one slot computation (plus a remap
//! load for about 3% of keys) and one key compare: O(1), no collisions, no
//! allocation.
//!
//! The key compare is required. A minimal perfect hash sends *every* input
//! to some slot, so a lookup checks that the key stored there is the one
//! asked for.

const std = @import("std");
pub const construct = @import("construct.zig");
pub const hash = @import("hash.zig");
pub const c_header = @import("c_header.zig");

/// A static set of strings, built at comptime.
///
/// Compile errors: an empty key list, or a key that appears twice (the
/// message names the key and both positions).
pub fn Set(comptime keys: []const []const u8) type {
    if (keys.len == 0) @compileError("zmph.Set: empty key set");
    const n = keys.len;

    const built = comptime blk: {
        @setEvalBranchQuota(@min(std.math.maxInt(u32), 200_000 + n * 50_000));
        var arrays: construct.Scratch.Arrays(n) = .{};
        var diag: construct.Diagnostic = .{};
        const params = construct.build(keys, arrays.scratch(), &diag) catch |err| switch (err) {
            error.DuplicateKey => @compileError(std.fmt.comptimePrint(
                "zmph.Set: duplicate key \"{s}\" at index {d} and {d}",
                .{ keys[diag.duplicate[0]], diag.duplicate[0], diag.duplicate[1] },
            )),
            error.EmptyKeySet, error.TooManyKeys, error.SeedsExhausted => @compileError(
                "zmph.Set: construction failed: " ++ @errorName(err),
            ),
        };
        var slot_keys: [n][]const u8 = undefined;
        for (&slot_keys, params.slot_to_key) |*key, i| key.* = keys[i];
        break :blk .{
            .seed = params.seed,
            .pilots = arrays.pilots,
            .slot_to_key = arrays.slot_to_key,
            .remap = arrays.remap,
            .slot_keys = slot_keys,
        };
    };

    return struct {
        /// Number of keys.
        pub const len = n;

        const seed: u64 = built.seed;
        const pilots: [built.pilots.len]construct.Pilot = built.pilots;
        const slot_to_key: [n]u32 = built.slot_to_key;
        const remap: [built.remap.len]u32 = built.remap;
        const slot_keys: [n][]const u8 = built.slot_keys;

        /// Position of `key` in the key list the set was built from, or
        /// null if `key` is not in the set.
        pub fn getIndex(key: []const u8) ?usize {
            const slot = construct.slotOf(seed, &pilots, &remap, n, key);
            if (!std.mem.eql(u8, slot_keys[slot], key)) return null;
            return slot_to_key[slot];
        }

        /// Whether `key` is in the set.
        pub fn contains(key: []const u8) bool {
            return getIndex(key) != null;
        }
    };
}

test Set {
    const Header = Set(&.{ "host", "content-type", "authorization" });
    try std.testing.expectEqual(1, Header.getIndex("content-type"));
    try std.testing.expectEqual(null, Header.getIndex("cookie"));
    try std.testing.expect(Header.contains("host"));
}

/// A static string -> `V` map, built at comptime. Same compile errors as `Set`.
pub fn Map(comptime V: type, comptime entries: []const struct { []const u8, V }) type {
    if (entries.len == 0) @compileError("zmph.Map: no entries");
    const keys = comptime blk: {
        var ks: [entries.len][]const u8 = undefined;
        for (&ks, entries) |*key, entry| key.* = entry[0];
        const final = ks;
        break :blk &final;
    };
    const values = comptime blk: {
        var vs: [entries.len]V = undefined;
        for (&vs, entries) |*value, entry| value.* = entry[1];
        break :blk vs;
    };
    const KeySet = Set(keys);

    return struct {
        /// Number of entries.
        pub const len = entries.len;

        /// The value stored for `key`, or null if `key` is not in the map.
        pub fn get(key: []const u8) ?V {
            const i = KeySet.getIndex(key) orelse return null;
            return values[i];
        }
    };
}

test Map {
    const Status = Map(u16, &.{ .{ "ok", 200 }, .{ "teapot", 418 } });
    try std.testing.expectEqual(418, Status.get("teapot"));
    try std.testing.expectEqual(null, Status.get("gone"));
}

/// Parses an enum tag from its name: a perfect-hash `std.meta.stringToEnum`.
pub fn EnumParser(comptime E: type) type {
    if (@typeInfo(E) != .@"enum") @compileError("zmph.EnumParser: expected an enum, got " ++ @typeName(E));
    // std.meta rather than `@typeInfo(E).@"enum"`, whose layout changed in Zig 0.17.
    const names = std.meta.fieldNames(E);
    if (names.len == 0) @compileError("zmph.EnumParser: " ++ @typeName(E) ++ " has no fields");
    const keys = comptime blk: {
        var ks: [names.len][]const u8 = undefined;
        for (&ks, names) |*key, name| key.* = name;
        const final = ks;
        break :blk &final;
    };
    const tags = std.meta.tags(E);
    const KeySet = Set(keys);

    return struct {
        /// The tag named `name`, or null if no tag has that name. Case-sensitive.
        pub fn parse(name: []const u8) ?E {
            const i = KeySet.getIndex(name) orelse return null;
            return tags[i];
        }
    };
}

test EnumParser {
    const Method = enum { GET, HEAD, POST, PUT, DELETE };
    try std.testing.expectEqual(Method.POST, EnumParser(Method).parse("POST"));
    try std.testing.expectEqual(null, EnumParser(Method).parse("post"));
}

/// A table built at runtime with the same algorithm as `Set`. For tools
/// (such as a header generator) that get their keys at runtime.
pub const Table = struct {
    seed: u64,
    pilots: []construct.Pilot,
    slot_to_key: []u32,
    remap: []u32,
    /// Borrowed from the caller of `init`; must outlive the table.
    keys: []const []const u8,

    pub const InitError = std.mem.Allocator.Error || construct.Error;

    /// Build a table for `keys`. `keys` is borrowed, not copied.
    /// Free the table with `deinit`, using the same allocator.
    ///
    /// Errors: `OutOfMemory`, plus `construct.Error` (see there). On
    /// `DuplicateKey`, `diag` (if given) says which keys.
    pub fn init(gpa: std.mem.Allocator, keys: []const []const u8, diag: ?*construct.Diagnostic) InitError!Table {
        const n = keys.len;
        const b = construct.bucketCount(n);
        const m = construct.slotCount(n);

        const pilots = try gpa.alloc(construct.Pilot, b);
        errdefer gpa.free(pilots);
        const slot_to_key = try gpa.alloc(u32, n);
        errdefer gpa.free(slot_to_key);
        const remap = try gpa.alloc(u32, m - n);
        errdefer gpa.free(remap);

        // Working memory, freed before returning.
        const hashes = try gpa.alloc(u64, n);
        defer gpa.free(hashes);
        const bucket_start = try gpa.alloc(u32, b + 1);
        defer gpa.free(bucket_start);
        const keys_by_bucket = try gpa.alloc(u32, n);
        defer gpa.free(keys_by_bucket);
        const bucket_order = try gpa.alloc(u32, b);
        defer gpa.free(bucket_order);
        const taken = try gpa.alloc(bool, m);
        defer gpa.free(taken);
        const spare_key = try gpa.alloc(u32, m - n);
        defer gpa.free(spare_key);
        const candidate = try gpa.alloc(u32, n);
        defer gpa.free(candidate);

        const params = try construct.build(keys, .{
            .pilots = pilots,
            .slot_to_key = slot_to_key,
            .remap = remap,
            .hashes = hashes,
            .bucket_start = bucket_start,
            .keys_by_bucket = keys_by_bucket,
            .bucket_order = bucket_order,
            .taken = taken,
            .spare_key = spare_key,
            .candidate = candidate,
        }, diag);
        return .{ .seed = params.seed, .pilots = pilots, .slot_to_key = slot_to_key, .remap = remap, .keys = keys };
    }

    /// Free the memory allocated by `init`. Does not touch `keys`.
    pub fn deinit(self: Table, gpa: std.mem.Allocator) void {
        gpa.free(self.pilots);
        gpa.free(self.slot_to_key);
        gpa.free(self.remap);
    }

    /// Position of `key` in the key list, or null if it is not in the table.
    pub fn getIndex(self: Table, key: []const u8) ?usize {
        const slot = construct.slotOf(self.seed, self.pilots, self.remap, self.keys.len, key);
        const i = self.slot_to_key[slot];
        if (!std.mem.eql(u8, self.keys[i], key)) return null;
        return i;
    }
};

test "a comptime Set and a runtime Table built from the same keys are identical" {
    const keys = [_][]const u8{ "accept", "cookie", "date", "etag", "host", "origin", "server" };
    const S = Set(&keys);
    const t = try Table.init(std.testing.allocator, &keys, null);
    defer t.deinit(std.testing.allocator);
    try std.testing.expectEqual(S.seed, t.seed);
    try std.testing.expectEqualSlices(construct.Pilot, &S.pilots, t.pilots);
    try std.testing.expectEqualSlices(u32, &S.slot_to_key, t.slot_to_key);
    try std.testing.expectEqualSlices(u32, &S.remap, t.remap);
}

test {
    _ = hash;
    _ = construct;
    _ = c_header;
    _ = @import("tests.zig");
}
