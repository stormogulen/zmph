//! zmph-gen: write a C99 minimal perfect hash header for a list of keys.
//!
//!     zmph-gen KEYS_FILE PREFIX > prefix.h
//!
//! KEYS_FILE has one key per line (see key_list.zig). PREFIX names
//! everything the header defines and must be a C identifier.
//!
//! All I/O happens here; parsing, construction and header writing are pure.

const std = @import("std");
const zmph = @import("zmph");
const key_list = @import("key_list.zig");

const usage = "usage: zmph-gen KEYS_FILE PREFIX > PREFIX.h\n";
const max_file_size = 64 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    var stderr_buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
    defer stderr.interface.flush() catch {}; // Best effort: nowhere left to report it.

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        try stderr.interface.writeAll(usage);
        return 2;
    }
    const path = args[1];
    const prefix = zmph.c_header.Prefix.parse(args[2]) catch |err| switch (err) {
        error.InvalidPrefix => {
            try stderr.interface.print("zmph-gen: prefix \"{s}\" is not a C identifier of at most {d} characters\n", .{ args[2], zmph.c_header.Prefix.max_len });
            return 2;
        },
    };

    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_size)) catch |err| {
        try stderr.interface.print("zmph-gen: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };

    var list_diag: key_list.Diagnostic = .{};
    const keys = key_list.parse(arena, text, &list_diag) catch |err| switch (err) {
        error.NoKeys => {
            try stderr.interface.print("zmph-gen: {s}: no keys\n", .{path});
            return 1;
        },
        error.EmptyLine => {
            try stderr.interface.print("zmph-gen: {s}:{d}: empty line\n", .{ path, list_diag.line });
            return 1;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    var table_diag: zmph.construct.Diagnostic = .{};
    const table = zmph.Table.init(arena, keys, &table_diag) catch |err| switch (err) {
        error.DuplicateKey => {
            const first, const second = table_diag.duplicate;
            try stderr.interface.print("zmph-gen: {s}:{d}: duplicate of line {d}: \"{s}\"\n", .{ path, second + 1, first + 1, keys[first] });
            return 1;
        },
        error.EmptyKeySet => unreachable, // key_list.parse returns NoKeys first
        error.TooManyKeys, error.SeedsExhausted, error.OutOfMemory => {
            try stderr.interface.print("zmph-gen: construction failed: {s}\n", .{@errorName(err)});
            return 1;
        },
    };

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    try zmph.c_header.write(&stdout.interface, table, prefix);
    try stdout.interface.flush();
    return 0;
}

test {
    _ = key_list;
}
