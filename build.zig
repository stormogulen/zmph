const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zmph_module = b.addModule("zmph", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Test
    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{ .root_module = zmph_module });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Every Zig block in README.md, compiled, run, and compared with the
    // README text (see readme_test.zig).
    const readme_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("readme_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmph", .module = zmph_module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(readme_tests).step);

    // zmph-gen: keys file in, C99 header out.
    const gen = b.addExecutable(.{
        .name = "zmph-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zmph_gen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmph", .module = zmph_module }},
        }),
    });
    b.installArtifact(gen);

    const gen_tests = b.addTest(.{ .root_module = gen.root_module });
    test_step.dependOn(&b.addRunArtifact(gen_tests).step);

    const run_gen = b.addRunArtifact(gen);
    addPassthroughArgs(b, run_gen);
    b.step("gen", "Run zmph-gen (zig build gen -- KEYS_FILE PREFIX)").dependOn(&run_gen.step);

    // The generated header, compiled by a C compiler and checked by a C
    // program, so the C hash can't drift away from hash.zig.
    const gen_fixture = b.addRunArtifact(gen);
    gen_fixture.addFileArg(b.path("tools/c_test/keys.txt"));
    gen_fixture.addArg("test_keys");
    const header = gen_fixture.captureStdOut(.{ .basename = "test_keys.h" });

    const c_test_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_test_module.addCSourceFile(.{ .file = b.path("tools/c_test/main.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror", "-pedantic" } });
    c_test_module.addIncludePath(header.dirname());
    const c_test = b.addExecutable(.{ .name = "zmph-c-test", .root_module = c_test_module });
    const run_c_test = b.addRunArtifact(c_test);
    run_c_test.expectExitCode(0);
    test_step.dependOn(&run_c_test.step);

    // Lookup benchmark; meaningful with -Doptimize=ReleaseFast.
    const bench = b.addExecutable(.{
        .name = "zmph-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmph", .module = zmph_module }},
        }),
    });
    b.step("bench", "Run the lookup benchmark (use -Doptimize=ReleaseFast)").dependOn(&b.addRunArtifact(bench).step);

    // Compiles the unit tests without running them.
    const check_step = b.step("check", "Compile the unit tests without running them");
    check_step.dependOn(&tests.step);
    check_step.dependOn(&readme_tests.step);
    check_step.dependOn(&gen_tests.step);
    check_step.dependOn(&bench.step);

    // Format
    const fmt_step = b.step("fmt", "Format Zig source files");
    const fmt = addFmt(b, &.{ "build.zig", "build.zig.zon", "readme_test.zig", "src", "tools", "bench" });
    fmt_step.dependOn(&fmt.step);
}

/// `zig fmt` over `paths`. Zig 0.17 takes `LazyPath`s here, 0.16 plain strings.
fn addFmt(b: *std.Build, comptime paths: []const []const u8) *std.Build.Step.Fmt {
    if (@FieldType(std.Build.Step.Fmt.Options, "paths") == []const std.Build.LazyPath) {
        var lazy: [paths.len]std.Build.LazyPath = undefined;
        for (&lazy, paths) |*l, p| l.* = b.path(p);
        return b.addFmt(.{ .paths = &lazy }); // copied by addFmt
    }
    return b.addFmt(.{ .paths = paths });
}

/// Forward `zig build <step> -- ARGS`. Zig 0.17 replaced `b.args` with `addPassthruArgs`.
fn addPassthroughArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run.addPassthruArgs();
    } else if (b.args) |args| {
        run.addArgs(args);
    }
}
