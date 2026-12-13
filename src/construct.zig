//! Minimal perfect hash construction (PTHash-style hash-and-displace).
//!
//! Each key is hashed once to a 64-bit value `h`. `h` picks a bucket; each
//! bucket gets a small "pilot" so that `reduce(displace(h, pilot), m)` sends
//! every key of the bucket to a distinct, still-free slot. Buckets are placed
//! largest first, which keeps the pilot search short.
//!
//! There are `m` = slotCount(n) slots, about 3% more than keys, so even the
//! last bucket placed finds a free slot within a few dozen pilots. Keys that
//! land in the extra slots (`>= n`) are then moved into the free slots
//! below `n` through a small `remap` table, which makes the result minimal:
//! a lookup always ends at an index below `n`.
//!
//! The whole construction is a pure function over caller-provided memory:
//! no allocator, no globals, no randomness. The same keys always produce the
//! same table, and the same code runs at comptime (zmph.Set) and at runtime
//! (zmph.Table, zmph-gen).

const std = @import("std");
const hash = @import("hash.zig");

/// Average keys per bucket. Lower = more pilots stored, faster construction.
pub const keys_per_bucket = 3;

/// Pilots are u16: 2 bytes per bucket. If a bucket cannot be placed within
/// this many tries, construction restarts with the next global seed.
pub const Pilot = u16;
pub const max_pilot = std.math.maxInt(Pilot);

/// How many global seeds to try before giving up. Hitting this in practice
/// means something is badly wrong (e.g. a broken hash), not bad luck.
pub const max_seed_attempts = 64;

pub const Error = error{
    /// No keys: there is nothing to hash.
    EmptyKeySet,
    /// More keys than a `u32` slot index can address.
    TooManyKeys,
    /// The same key appears twice; `Diagnostic.duplicate` says where.
    DuplicateKey,
    /// No seed in `max_seed_attempts` produced a table. Not expected to
    /// happen with a working hash; report it as a bug.
    SeedsExhausted,
};

/// Filled in on `error.DuplicateKey`: indices into `keys` of the first pair found.
pub const Diagnostic = struct {
    duplicate: [2]u32 = .{ 0, 0 },
};

/// Number of slots for `n` keys: about 3% spare. Small tables get none,
/// which is fine: with few keys the pilot search stays short anyway.
pub fn slotCount(n: usize) usize {
    return n + n / 32;
}

/// Number of buckets (and pilots) for `n` keys.
pub fn bucketCount(n: usize) usize {
    return @max(1, (n + keys_per_bucket - 1) / keys_per_bucket);
}

/// The finished table, minus the keys themselves. Slices point into the
/// caller's memory.
pub const Params = struct {
    seed: u64,
    pilots: []const Pilot,
    /// Slot below `n` -> index into the original `keys`.
    slot_to_key: []const u32,
    /// Slot `n + i` -> slot below `n` where that slot's key was moved.
    /// Entries for slots that held no key are 0.
    remap: []const u32,
};

/// All memory the construction needs. Sizes: `n` = keys.len,
/// `m` = slotCount(n), `b` = bucketCount(n).
/// Contents on entry don't matter: `build` writes every element before reading it.
pub const Scratch = struct {
    // outputs
    pilots: []Pilot, // b
    slot_to_key: []u32, // n
    remap: []u32, // m - n
    // working memory
    hashes: []u64, // n
    bucket_start: []u32, // b + 1
    keys_by_bucket: []u32, // n
    bucket_order: []u32, // b
    taken: []bool, // m
    spare_key: []u32, // m - n: key placed in slot n + i
    candidate: []u32, // n (only max-bucket-size entries used)

    /// Fixed-size backing storage, for comptime use. Starts `undefined`
    /// because `build` writes every element before reading it.
    pub fn Arrays(comptime n: usize) type {
        const b = bucketCount(n);
        const m = slotCount(n);
        return struct {
            pilots: [b]Pilot = undefined,
            slot_to_key: [n]u32 = undefined,
            remap: [m - n]u32 = undefined,
            hashes: [n]u64 = undefined,
            bucket_start: [b + 1]u32 = undefined,
            keys_by_bucket: [n]u32 = undefined,
            bucket_order: [b]u32 = undefined,
            taken: [m]bool = undefined,
            spare_key: [m - n]u32 = undefined,
            candidate: [n]u32 = undefined,

            pub fn scratch(self: *@This()) Scratch {
                return .{
                    .pilots = &self.pilots,
                    .slot_to_key = &self.slot_to_key,
                    .remap = &self.remap,
                    .hashes = &self.hashes,
                    .bucket_start = &self.bucket_start,
                    .keys_by_bucket = &self.keys_by_bucket,
                    .bucket_order = &self.bucket_order,
                    .taken = &self.taken,
                    .spare_key = &self.spare_key,
                    .candidate = &self.candidate,
                };
            }
        };
    }

    fn sizesMatch(s: Scratch, n: usize) bool {
        const b = bucketCount(n);
        const m = slotCount(n);
        return s.pilots.len == b and s.slot_to_key.len == n and
            s.remap.len == m - n and s.hashes.len == n and
            s.bucket_start.len == b + 1 and s.keys_by_bucket.len == n and
            s.bucket_order.len == b and s.taken.len == m and
            s.spare_key.len == m - n and s.candidate.len == n;
    }
};

/// The one lookup function, shared by comptime and runtime tables so they
/// can never disagree. Returns a slot below `n`, the number of keys.
pub fn slotOf(seed: u64, pilots: []const Pilot, remap: []const u32, n: usize, key: []const u8) usize {
    const h = hash.bytes(seed, key);
    const bucket = bucketOf(h, pilots.len);
    const slot = slotFor(h, pilots[bucket], n + remap.len);
    if (slot < n) return slot;
    return remap[slot - n];
}

/// The cast is safe: `reduce` returns a value below `b`, which is a `usize`.
/// Without it, `u64` indices don't compile on 32-bit targets.
fn bucketOf(h: u64, b: usize) usize {
    return @intCast(hash.reduce(h, b));
}

fn slotFor(h: u64, pilot: Pilot, m: usize) usize {
    return @intCast(hash.reduce(hash.displace(h, pilot), m));
}

fn seedFor(attempt: u64) u64 {
    return hash.mix(0x7A6D7068 +% attempt); // "zmph"
}

/// Build a minimal perfect hash for `keys`. Pure and deterministic: the same
/// keys give the same `Params`. The returned slices point into `s`.
pub fn build(keys: []const []const u8, s: Scratch, diag: ?*Diagnostic) Error!Params {
    const n = keys.len;
    if (n == 0) return error.EmptyKeySet;
    if (slotCount(n) > std.math.maxInt(u32)) return error.TooManyKeys;
    std.debug.assert(s.sizesMatch(n));

    var attempt: u64 = 0;
    while (attempt < max_seed_attempts) : (attempt += 1) {
        const seed = seedFor(attempt);
        if (try tryBuild(keys, s, seed, diag)) {
            fillRemap(s, n);
            // Minimal and perfect: every slot below n got exactly one key.
            if (std.debug.runtime_safety) for (s.taken[0..n]) |taken| std.debug.assert(taken);
            return .{ .seed = seed, .pilots = s.pilots, .slot_to_key = s.slot_to_key, .remap = s.remap };
        }
    }
    return error.SeedsExhausted;
}

/// Returns false if this seed doesn't work (retry with the next one).
fn tryBuild(keys: []const []const u8, s: Scratch, seed: u64, diag: ?*Diagnostic) Error!bool {
    const n = keys.len;
    const m = s.taken.len;
    const b = s.pilots.len;

    for (keys, s.hashes) |key, *h| h.* = hash.bytes(seed, key);

    // Group keys by bucket (counting sort, stable).
    @memset(s.bucket_start, 0);
    for (s.hashes) |h| s.bucket_start[bucketOf(h, b) + 1] += 1;
    var max_size: u32 = 0;
    for (1..b + 1) |i| {
        max_size = @max(max_size, s.bucket_start[i]);
        s.bucket_start[i] += s.bucket_start[i - 1];
    }
    {
        // Reuse `candidate` as per-bucket fill cursors.
        const cursor = s.candidate[0..b];
        @memcpy(cursor, s.bucket_start[0..b]);
        for (s.hashes, 0..) |h, i| {
            const bucket = bucketOf(h, b);
            s.keys_by_bucket[cursor[bucket]] = @intCast(i);
            cursor[bucket] += 1;
        }
    }

    // Equal 64-bit hashes can never be separated by a pilot. Equal keys are a
    // user error; equal hashes of different keys just mean "try another seed".
    for (0..b) |bucket| {
        const members = s.keys_by_bucket[s.bucket_start[bucket]..s.bucket_start[bucket + 1]];
        for (members, 0..) |i, x| for (members[x + 1 ..]) |j| {
            if (s.hashes[i] != s.hashes[j]) continue;
            if (std.mem.eql(u8, keys[i], keys[j])) {
                if (diag) |d| d.duplicate = .{ @min(i, j), @max(i, j) };
                return error.DuplicateKey;
            }
            return false;
        };
    }

    // Order buckets by size, largest first. Sizes are small, so a pass per size is cheap.
    {
        var out: usize = 0;
        var size = max_size;
        while (size > 0) : (size -= 1) {
            for (0..b) |bucket| {
                if (s.bucket_start[bucket + 1] - s.bucket_start[bucket] == size) {
                    s.bucket_order[out] = @intCast(bucket);
                    out += 1;
                }
            }
        }
        for (0..b) |bucket| { // empty buckets last
            if (s.bucket_start[bucket + 1] == s.bucket_start[bucket]) {
                s.bucket_order[out] = @intCast(bucket);
                out += 1;
            }
        }
        std.debug.assert(out == b);
    }

    // Place buckets.
    @memset(s.taken, false);
    for (s.bucket_order) |bucket| {
        const members = s.keys_by_bucket[s.bucket_start[bucket]..s.bucket_start[bucket + 1]];
        if (members.len == 0) {
            s.pilots[bucket] = 0;
            continue;
        }
        const pilot = findPilot(members, s, m) orelse return false;
        s.pilots[bucket] = pilot;
        for (members, s.candidate[0..members.len]) |key_index, slot| {
            s.taken[slot] = true;
            if (slot < n) s.slot_to_key[slot] = key_index else s.spare_key[slot - n] = key_index;
        }
    }
    return true;
}

/// Move the keys in spare slots (`>= n`) into the free slots below `n`, in
/// ascending order. There are exactly as many of one as of the other.
fn fillRemap(s: Scratch, n: usize) void {
    var free: usize = 0;
    for (s.taken[n..], s.remap, s.spare_key) |taken, *target, key_index| {
        if (!taken) {
            target.* = 0;
            continue;
        }
        while (s.taken[free]) free += 1;
        std.debug.assert(free < n);
        s.taken[free] = true;
        s.slot_to_key[free] = key_index;
        target.* = @intCast(free);
    }
}

/// On success, `s.candidate[0..members.len]` holds the chosen slots.
fn findPilot(members: []const u32, s: Scratch, m: usize) ?Pilot {
    var pilot: u32 = 0;
    search: while (pilot <= max_pilot) : (pilot += 1) {
        for (members, 0..) |key_index, x| {
            const slot = slotFor(s.hashes[key_index], @intCast(pilot), m);
            if (s.taken[slot]) continue :search;
            for (s.candidate[0..x]) |other| if (other == slot) continue :search;
            s.candidate[x] = @intCast(slot);
        }
        return @intCast(pilot);
    }
    return null;
}
