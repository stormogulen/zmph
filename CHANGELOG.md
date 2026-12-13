# Changelog

## Unreleased

### Added
- Builds and passes its tests on Zig 0.16.0 and 0.17.1.
- `Set`, `Map` and `EnumParser`: minimal perfect hash tables built at
  comptime; duplicate keys are a compile error.
- `Table`: the same construction at runtime.
- `zmph-gen`: writes a table as a self-contained C99 header, checked by a
  C test program in `zig build test`.
- `zig build bench`: lookup cost against `std.StaticStringMap`.
- `readme_test.zig`: every Zig block in the README is compiled, run and
  compared with the README text.
