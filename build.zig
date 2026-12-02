const std = @import("std");
const builtin = @import("builtin");

// The project is pinned to one exact Zig version: `minimum_zig_version` in
// build.zig.zon is the single source, and any other compiler (older, newer or
// a dev build) is rejected here, because Zig's std and build APIs change
// between releases.
comptime {
    const zon: struct {
        name: @EnumLiteral(),
        version: []const u8,
        fingerprint: u64,
        minimum_zig_version: []const u8,
        dependencies: struct {},
        paths: []const []const u8,
    } = @import("build.zig.zon");
    const pinned = std.SemanticVersion.parse(zon.minimum_zig_version) catch unreachable;
    if (builtin.zig_version.order(pinned) != .eq) @compileError(std.fmt.comptimePrint(
        "ramusLite is pinned to Zig {s}, but this is Zig {s}",
        .{ zon.minimum_zig_version, builtin.zig_version_string },
    ));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Model-based test configuration (see src/pagetable_test.zig).
    const test_options = b.addOptions();
    test_options.addOption(?u64, "seed", b.option(u64, "seed", "Model test: run only this seed (a failure prints it)"));
    test_options.addOption(u64, "seeds", b.option(u64, "seeds", "Model test: number of seeds, starting at 0 (default 12)") orelse 12);
    test_options.addOption(usize, "ops", b.option(usize, "ops", "Model test: operations per seed (default 1500)") orelse 1500);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/pagetable.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addOptions("test_options", test_options);
    const tests = b.addTest(.{ .root_module = test_module });
    const test_step = b.step("test", "Run the page table tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
