//! Parses a key file: one key per line.
//!
//! Lines end with `\n`; a `\r` right before it is dropped, so CRLF files
//! work. A final newline is optional. Empty lines are rejected rather than
//! read as the empty key, because a stray blank line is almost always a
//! mistake.

const std = @import("std");

pub const ParseError = error{
    /// The file has no keys.
    NoKeys,
    /// An empty line; `Diagnostic.line` says which (1-based).
    EmptyLine,
} || std.mem.Allocator.Error;

pub const Diagnostic = struct {
    line: usize = 0,
};

/// Split `text` into keys. The returned slice is allocated with `gpa` and
/// owned by the caller; the keys in it borrow from `text`.
pub fn parse(gpa: std.mem.Allocator, text: []const u8, diag: ?*Diagnostic) ParseError![]const []const u8 {
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    if (body.len == 0) return error.NoKeys;

    var keys: std.ArrayList([]const u8) = .empty;
    errdefer keys.deinit(gpa);

    var lines = std.mem.splitScalar(u8, body, '\n');
    var line_number: usize = 0;
    while (lines.next()) |raw| {
        line_number += 1;
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (line.len == 0) {
            if (diag) |d| d.line = line_number;
            return error.EmptyLine;
        }
        try keys.append(gpa, line);
    }
    return keys.toOwnedSlice(gpa);
}

test "parse: one key per line, optional final newline, CRLF" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "a\nbc\nd", "a\nbc\nd\n", "a\r\nbc\r\nd\r\n" }) |text| {
        const keys = try parse(gpa, text, null);
        defer gpa.free(keys);
        try std.testing.expectEqual(3, keys.len);
        try std.testing.expectEqualStrings("bc", keys[1]);
    }
}

test "parse: only one \\r is dropped per line" {
    const gpa = std.testing.allocator;
    const keys = try parse(gpa, "a\r\r\nb\r\n", null);
    defer gpa.free(keys);
    try std.testing.expectEqualStrings("a\r", keys[0]);
    try std.testing.expectEqualStrings("b", keys[1]);
}

test "parse: empty lines and empty files are rejected" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.EmptyLine, parse(gpa, "a\n\nb\n", &diag));
    try std.testing.expectEqual(2, diag.line);
    try std.testing.expectError(error.NoKeys, parse(gpa, "", null));
    try std.testing.expectError(error.NoKeys, parse(gpa, "\n", null));
}
