# zmph

[![CI](https://github.com/stormogulen/zmph/actions/workflows/main.yml/badge.svg)](https://github.com/stormogulen/zmph/actions/workflows/main.yml)
[![Zig](https://img.shields.io/badge/zig-0.16.0%20%7C%200.17.1-orange)](https://ziglang.org/)

Compile-time minimal perfect hash tables for Zig 0.16 and 0.17.

<!-- zig-snippet: quick-start -->
```zig
const zmph = @import("zmph");

const Header = zmph.Set(&.{ "host", "content-type", "authorization" });
const Method = enum { GET, HEAD, POST, PUT, DELETE };
const Status = zmph.Map(u16, &.{ .{ "ok", 200 }, .{ "teapot", 418 } });

test "lookups" {
    try std.testing.expectEqual(1, Header.getIndex("content-type"));
    try std.testing.expectEqual(null, Header.getIndex("cookie"));
    try std.testing.expectEqual(Method.POST, zmph.EnumParser(Method).parse("POST"));
    try std.testing.expectEqual(418, Status.get("teapot"));
}
```

Duplicate keys fail the build:

```
error: zmph.Set: duplicate key "a" at index 0 and 2
```

## C header generator

`zmph-gen` builds the same table at runtime and writes it as one C99 header,
for C, C++ or anything with a C FFI:

```sh
zig build                                   # zig-out/bin/zmph-gen
zmph-gen http_headers.txt http_header > http_header.h
```

The keys file has one key per line (CRLF is fine; empty lines are an
error). The header defines `http_header_lookup(key, len)`, which returns
the key's position in the file or -1, plus `http_header_keys`,
`http_header_key_lens` and `HTTP_HEADER_COUNT`. It needs only `<stddef.h>`,
`<stdint.h>` and `<string.h>`, and no 128-bit integers, so MSVC builds it
too. Keys may hold any bytes, including NUL.

`zig build test` generates a header for `tools/c_test/keys.txt`, compiles
it with `-std=c99 -Wall -Wextra -Werror -pedantic` and runs a C program
that looks up every key and some near-misses, so the C hash can't drift
from `src/hash.zig`.

## How it works

PTHash-style hash-and-displace:

1. Each key is hashed once (`src/hash.zig`: one multiply-xorshift `mix` per
   8 bytes, owned by zmph so tables stay the same across Zig versions).
2. The hash picks a bucket (about 3 keys per bucket). Each bucket stores a
   `u16` pilot, chosen so that `displace(hash, pilot)` puts its keys in
   distinct free slots. Buckets are placed largest first.
3. There are about 3% more slots than keys, so even the last buckets find
   a free slot quickly. Keys that land in a spare slot are moved to the
   free slots below `n` through a small `remap` table, so the result is
   minimal: lookups end at an index below `n`.

Lookup: hash → bucket → pilot → slot (→ remap, ~3% of keys) → one
`std.mem.eql`. The compare is required: a minimal perfect hash maps
*every* input to some slot.

Construction (`src/construct.zig`) is a pure function over caller-provided
memory — no allocator, no randomness — so comptime (`Set`), runtime
(`Table.init`) and `zmph-gen` produce identical tables. A test asserts this.

Memory per table: 2 bytes per bucket (pilots), 4 bytes per key (slot → key
index), 4 bytes per spare slot (remap), plus the key slices.

## Numbers

Lookup, `zig build bench -Doptimize=ReleaseFast` (x86-64 Linux; half hits,
half near-misses, best of 7 runs):

| Workload | Keys | zmph | `std.StaticStringMap` |
|---|---:|---:|---:|
| HTTP header names | 20 | 6.2 ns | 5.0 ns |
| Same-length identifiers | 500 | 7.8 ns | 1 300 ns |

`StaticStringMap` buckets keys by length and scans each bucket, which is
hard to beat for a few keys of mixed lengths and slow when many keys share
a length. zmph costs the same for any key set.

Construction:

| Keys | Comptime (Debug) | Runtime (ReleaseFast) |
|---:|---:|---:|
| 500 | ~0.2 s | < 1 ms |
| 5 000 | ~2.7 s | < 1 ms |
| 1 000 000 | — | 170 ms |

Comptime figures leave out generating the test keys with `comptimePrint`.

## Next steps

- Benchmark on aarch64 (macOS) and against gperf output.
- A `zmph-gen` mode that also emits an enum of the keys.

`zig build test` · `zig build bench -Doptimize=ReleaseFast` · `zig build gen -- KEYS_FILE PREFIX`
