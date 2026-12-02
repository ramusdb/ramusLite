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

    // Model-based test configuration (see src/pagetable_test.zig). `test` is the
    // fast default suite; `test-long` runs the same tests with full sizes.
    const seed = b.option(u64, "seed", "Model test: run only this seed (a failure prints it)");
    const seeds = b.option(u64, "seeds", "Model test: number of seeds, starting at 0 (default: test 4, test-long 40)");
    const ops = b.option(usize, "ops", "Model test: operations per seed (default: test 300, test-long 2500)");

    const fast = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .long = false,
        .seed = seed,
        .seeds = seeds orelse 4,
        .ops = ops orelse 300,
    });
    b.step("test", "Run the fast test suite (a few seconds)").dependOn(&fast.step);

    const long = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .long = true,
        .seed = seed,
        .seeds = seeds orelse 40,
        .ops = ops orelse 2500,
    });
    b.step("test-long", "Run the full seeded model runs and full-size tests (minutes in Debug)").dependOn(&long.step);

    // The multithreaded tests under ThreadSanitizer (LIMITATIONS.md L2).
    const tsan = addTests(b, .{
        .target = target,
        // Always Debug: the memory poisoning that lets TSan see a missing
        // release/acquire on the last drop is only visible to it there (L2).
        .optimize = .Debug,
        .long = true,
        .seed = seed,
        .seeds = 0,
        .ops = 0,
        .sanitize_thread = true,
        .filters = &.{"threads:"},
    });
    b.step("test-tsan", "Run the multithreaded tests under ThreadSanitizer").dependOn(&tsan.step);
}

const TestConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    long: bool,
    seed: ?u64,
    seeds: u64,
    ops: usize,
    sanitize_thread: bool = false,
    filters: []const []const u8 = &.{},
};

fn addTests(b: *std.Build, cfg: TestConfig) *std.Build.Step.Run {
    const options = b.addOptions();
    options.addOption(bool, "long", cfg.long);
    options.addOption(bool, "tsan", cfg.sanitize_thread);
    options.addOption(?u64, "seed", cfg.seed);
    options.addOption(u64, "seeds", cfg.seeds);
    options.addOption(usize, "ops", cfg.ops);
    const module = b.createModule(.{
        .root_source_file = b.path("src/pagetable.zig"),
        .target = cfg.target,
        .optimize = cfg.optimize,
        .sanitize_thread = cfg.sanitize_thread,
        // Under TSan the threads test allocates with libc malloc: TSan intercepts
        // it without adding synchronization, whereas std.testing.allocator's
        // mutex would create happens-before edges that hide ordering bugs.
        .link_libc = if (cfg.sanitize_thread) true else null,
    });
    module.addOptions("test_options", options);
    const tests = b.addTest(.{ .root_module = module, .filters = cfg.filters });
    const run = b.addRunArtifact(tests);
    // A TSan report does not change the test's exit status by itself.
    if (cfg.sanitize_thread) run.setEnvironmentVariable("TSAN_OPTIONS", "halt_on_error=1");
    return run;
}
