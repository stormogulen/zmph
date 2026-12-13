//! A small, frozen 64-bit string hash.
//!
//! zmph owns this function instead of using `std.hash` so that table
//! parameters stay stable across Zig versions, and so that a future C header
//! generator can emit a byte-for-byte identical implementation.
//!
//! Pure, no state, runs identically at comptime and runtime.

const std = @import("std");

pub const k0: u64 = 0x9E3779B97F4A7C15;
pub const k1: u64 = 0xBF58476D1CE4E5B9;
pub const k2: u64 = 0x94D049BB133111EB;

/// SplitMix64 / Stafford "mix13" finalizer. Bijective on u64.
pub fn mix(x0: u64) u64 {
    var x = x0;
    x ^= x >> 30;
    x *%= k1;
    x ^= x >> 27;
    x *%= k2;
    x ^= x >> 31;
    return x;
}

/// Hash `key` with `seed`. Reads 8-byte little-endian words and zero-pads
/// the last one, which holds 1..8 bytes (0 for the empty key). Exactly one
/// `mix` per word; the length goes into the starting value, so keys that
/// differ only in trailing zero bytes still hash differently.
pub fn bytes(seed: u64, key: []const u8) u64 {
    var h: u64 = seed ^ (@as(u64, key.len) *% k0);
    var i: usize = 0;
    while (key.len - i > 8) : (i += 8) {
        h = mix(h ^ std.mem.readInt(u64, key[i..][0..8], .little));
    }
    var last: u64 = 0;
    for (key[i..], 0..) |c, j| last |= @as(u64, c) << @intCast(j * 8);
    return mix(h ^ last);
}

/// Move hash `h` by `pilot`: a different, well-spread value per pilot.
/// One multiply on the lookup path; `xor` then multiply by an odd constant
/// carries every bit of `h ^ pilot * k2` into the high bits that `reduce` uses.
pub fn displace(h: u64, pilot: u64) u64 {
    return (h ^ (pilot *% k2)) *% k1;
}

/// Map a uniform u64 into [0, n) without division (Lemire's fastrange).
pub fn reduce(x: u64, n: u64) u64 {
    return @intCast((@as(u128, x) * n) >> 64);
}

test "hash is stable across comptime and runtime" {
    const at_comptime = comptime bytes(1, "Content-Type");
    var runtime_key: []const u8 = "Content-Type";
    _ = &runtime_key;
    try std.testing.expectEqual(at_comptime, bytes(1, runtime_key));
}

test "hash values are frozen" {
    // Tables and generated C headers depend on these exact values, on every
    // Zig version and target (s390x checks big-endian). If this fails, the
    // hash changed and every existing table with it.
    const seed = 0x7A6D7068;
    try std.testing.expectEqual(0xD4394C12F9EEFF8C, bytes(seed, ""));
    try std.testing.expectEqual(0x03F65EE8522DD6BC, bytes(seed, "a"));
    try std.testing.expectEqual(0xE44E74F1780DA203, bytes(seed, "Content-Type"));
    try std.testing.expectEqual(0xCE1A72AF69EF88B0, bytes(seed, "exactly8"));
    try std.testing.expectEqual(0x8B126C52BBE405FF, bytes(seed, "a key longer than sixteen bytes"));
}

test "hash distinguishes length and tail padding" {
    try std.testing.expect(bytes(0, "a") != bytes(0, "a\x00"));
    try std.testing.expect(bytes(0, "") != bytes(0, "\x00"));
    try std.testing.expect(bytes(0, "abcdefgh") != bytes(0, "abcdefgh\x00"));
}

test "reduce stays in range" {
    try std.testing.expectEqual(@as(u64, 0), reduce(0, 7));
    try std.testing.expectEqual(@as(u64, 6), reduce(std.math.maxInt(u64), 7));
}
