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
        dependencies: struct { sqlite: struct { url: []const u8, hash: []const u8 } },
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
    // Differential SQL test (src/vfs_tests/differential_test.zig): random SQL on a
    // branch and on a unix copy, compared statement by statement and byte by byte.
    const sql_seed = b.option(u64, "sql-seed", "SQL differential test: run only this seed (a failure prints it)");
    const sql_seeds = b.option(u64, "sql-seeds", "SQL differential test: number of seeds, starting at 0 (default: test 15, test-long 60, test-soak 150)");
    const sql_ops = b.option(usize, "sql-ops", "SQL differential test: statements per seed (default: test 400, test-long 2000, test-soak 3000)");

    const test_filter = b.option([]const u8, "test-filter", "test / test-long / test-soak: run only tests whose name contains this text");
    const filters: []const []const u8 = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{};

    // Helper executable for the multi-process tests (src/vfs_tests/
    // process_test.zig), started with posix_spawn; its path reaches the tests
    // as test_options.mp_helper.
    const helper_mod = b.createModule(.{
        .root_source_file = b.path("src/mp_helper.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addSqlite(b, helper_mod, false);
    const mp_helper = b.addExecutable(.{ .name = "mp_helper", .root_module = helper_mod }).getEmittedBin();

    const fast = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .long = false,
        .seed = seed,
        .seeds = seeds orelse 4,
        .ops = ops orelse 300,
        .sql = .{ .seed = sql_seed, .seeds = sql_seeds orelse 15, .ops = sql_ops orelse 400 },
        .filters = filters,
        .mp_helper = mp_helper,
    });
    const test_step = b.step("test", "Run the fast test suite");
    test_step.dependOn(&fast.step);

    // libramus.a: the VFS, the C API and our SQLite build in one static library,
    // installed with include/ramus.h and the matching sqlite3.h.
    const lib = addLib(b, target, optimize);
    const lib_install = b.addInstallArtifact(lib, .{});
    b.step("lib", "Build zig-out/lib/libramus.a with zig-out/include/{ramus,sqlite3}.h").dependOn(&lib_install.step);
    b.getInstallStep().dependOn(&lib_install.step);

    // The C ABI as a C program sees it: tests/c_api_test.c includes ramus.h,
    // compiles as strict C99 and links libramus.a. Part of `zig build test`.
    const capi_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    capi_mod.addCSourceFile(.{
        .file = b.path("tests/c_api_test.c"),
        .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
    });
    capi_mod.addIncludePath(b.path("include"));
    capi_mod.addIncludePath(sqliteDir(b));
    capi_mod.linkLibrary(lib);
    const capi_exe = b.addExecutable(.{ .name = "c_api_test", .root_module = capi_mod });
    const capi_run = b.addRunArtifact(capi_exe);
    capi_run.expectExitCode(0);
    test_step.dependOn(&capi_run.step);

    const long = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .long = true,
        .seed = seed,
        .seeds = seeds orelse 40,
        .ops = ops orelse 2500,
        .sql = .{ .seed = sql_seed, .seeds = sql_seeds orelse 60, .ops = sql_ops orelse 2000 },
        .filters = filters,
        .mp_helper = mp_helper,
    });
    b.step("test-long", "Run the full seeded model runs and full-size tests (minutes in Debug)").dependOn(&long.step);

    // Overnight runs: test-long with the SQL differential test at 150 x 3000.
    const soak = addTests(b, .{
        .target = target,
        .optimize = optimize,
        .long = true,
        .seed = seed,
        .seeds = seeds orelse 40,
        .ops = ops orelse 2500,
        .sql = .{ .seed = sql_seed, .seeds = sql_seeds orelse 150, .ops = sql_ops orelse 3000 },
        .filters = filters,
        .mp_helper = mp_helper,
    });
    b.step("test-soak", "test-long with the SQL differential test at 150 seeds x 3000 statements (overnight)").dependOn(&soak.step);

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
        .sql = .{ .seed = null, .seeds = 0, .ops = 0 },
        .sanitize_thread = true,
        .filters = &.{"threads:"},
        .mp_helper = mp_helper,
    });
    b.step("test-tsan", "Run the multithreaded tests under ThreadSanitizer").dependOn(&tsan.step);

    // Benchmark: always ReleaseFast, links libc for c_allocator. `zig build bench`
    // runs it once per allocator (one after the other, never concurrently) and
    // writes bench/results/pagetable-<os>-<arch>-<allocator>.json. Extra
    // arguments go to both runs, e.g. `zig build bench -- --quick`.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/pagetable_bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pagetable", .module = b.createModule(.{
                .root_source_file = b.path("src/pagetable.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }) },
            .{ .name = "counting_allocator", .module = b.createModule(.{
                .root_source_file = b.path("src/counting_allocator.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }) },
        },
    });
    const bench_exe = b.addExecutable(.{ .name = "pagetable_bench", .root_module = bench_mod });

    // VFS read microbenchmark (VFS step 2): ReleaseFast, our SQLite without
    // SQLITE_DEBUG. Installed by `zig build install`; run it on database files,
    // e.g. zig-out/bin/vfs_read_bench --out bench/results/vfs bench/data/*.sqlite
    const ramus_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/ramus.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    addSqlite(b, ramus_bench_mod, false);
    const read_bench_exe = b.addExecutable(.{
        .name = "vfs_read_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/vfs_read_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{.{ .name = "ramus", .module = ramus_bench_mod }},
        }),
    });
    b.installArtifact(read_bench_exe);
    // Cost of ramus_diff / ramus_diff_tables (VFS step 4), e.g.
    // zig-out/bin/diff_bench --out bench/results/vfs bench/data/*.sqlite
    const diff_bench_exe = b.addExecutable(.{
        .name = "diff_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/diff_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{.{ .name = "ramus", .module = ramus_bench_mod }},
        }),
    });
    b.installArtifact(diff_bench_exe);
    const bench_step = b.step("bench", "Run the page table benchmark (ReleaseFast, c_allocator then smp_allocator)");
    var previous: ?*std.Build.Step = null;
    for ([_][]const u8{ "c", "smp" }) |alloc_name| {
        const run = b.addRunArtifact(bench_exe);
        run.setCwd(b.path("."));
        run.addArgs(&.{ "--allocator", alloc_name, "--out", "bench/results" });
        run.addPassthruArgs();
        run.has_side_effects = true;
        if (previous) |p| run.step.dependOn(p);
        previous = &run.step;
        bench_step.dependOn(&run.step);
    }
    b.installArtifact(bench_exe);
}

const TestConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    long: bool,
    seed: ?u64,
    seeds: u64,
    ops: usize,
    sql: struct { seed: ?u64, seeds: u64, ops: usize },
    sanitize_thread: bool = false,
    filters: []const []const u8 = &.{},
    mp_helper: std.Build.LazyPath,
};

fn addTests(b: *std.Build, cfg: TestConfig) *std.Build.Step.Run {
    const options = b.addOptions();
    options.addOption(bool, "long", cfg.long);
    options.addOption(bool, "tsan", cfg.sanitize_thread);
    options.addOption(?u64, "seed", cfg.seed);
    options.addOption(u64, "seeds", cfg.seeds);
    options.addOption(usize, "ops", cfg.ops);
    options.addOption(?u64, "sql_seed", cfg.sql.seed);
    options.addOption(u64, "sql_seeds", cfg.sql.seeds);
    options.addOption(usize, "sql_ops", cfg.sql.ops);
    // Debug test builds compile SQLite with SQLITE_DEBUG: its internal asserts
    // then check how SQLite uses our VFS. Never in the library or the benchmark,
    // and not under TSan: SQLITE_DEBUG writes debug-only globals without
    // synchronization (sqlite3CoverageCounter in testcase(), the parser trace
    // state in sqlite3ParserTrace), which TSan reports (LIMITATIONS.md L21);
    // the TSan step checks SQLite's production code paths.
    const sqlite_debug = cfg.optimize == .debug and !cfg.sanitize_thread;
    options.addOption(bool, "sqlite_debug", sqlite_debug);
    options.addOptionPath("mp_helper", cfg.mp_helper);
    const module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = cfg.target,
        .optimize = cfg.optimize,
        .sanitize_thread = cfg.sanitize_thread,
        // libc is needed by SQLite. Under TSan the page table's threads test also
        // allocates with libc malloc: TSan intercepts it without adding
        // synchronization, whereas std.testing.allocator's mutex would create
        // happens-before edges that hide ordering bugs.
        .link_libc = true,
    });
    addSqlite(b, module, sqlite_debug);
    // posix_spawn / waitpid / fork for the multi-process tests.
    module.addCSourceFile(.{ .file = b.path("src/vfs_tests/proc.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    module.addOptions("test_options", options);
    const tests = b.addTest(.{ .root_module = module, .filters = cfg.filters });
    const run = b.addRunArtifact(tests);
    // Tests run in the build root (fixtures go to .zig-cache/ there).
    run.setCwd(b.path("."));
    // A TSan report does not change the test's exit status by itself.
    if (cfg.sanitize_thread) run.setEnvironmentVariable("TSAN_OPTIONS", "halt_on_error=1");
    return run;
}

// --- SQLite --------------------------------------------------------------------------

/// Compile-time options of our SQLite build (docs/vfs.md). Every binary of the
/// project (library, tests, benchmark) uses this list, so the `unix`-VFS
/// baselines and the `ramus` VFS always run on the same SQLite. Only
/// `SQLITE_DEBUG` is added in Debug test builds.
const sqlite_flags = [_][]const u8{
    "-DSQLITE_THREADSAFE=2",
    "-DSQLITE_ENABLE_DBSTAT_VTAB",
    "-DSQLITE_DEFAULT_MEMSTATUS=0",
    "-DSQLITE_DQS=0",
    "-DSQLITE_OMIT_SHARED_CACHE",
    // Registers the "ramus" VFS (not as the default) at the end of every
    // sqlite3_initialize(); defined in src/vfs.zig.
    "-DSQLITE_EXTRA_INIT=ramus_extra_init",
};

/// The amalgamation directory (sqlite3.c, sqlite3.h): the `sqlite` dependency
/// pinned in build.zig.zon.
fn sqliteDir(b: *std.Build) std.Build.LazyPath {
    return b.dependency("sqlite", .{}).path("");
}

/// Adds the project's C code to `module`, in the module's optimization mode and
/// sanitizer settings: our SQLite build with its Zig bindings (import
/// "sqlite_c") and src/os.c (base file OS calls). The module must link libc.
fn addSqlite(b: *std.Build, module: *std.Build.Module, sqlite_debug: bool) void {
    module.addCSourceFile(.{ .file = b.path("src/os.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    const dir = sqliteDir(b);
    module.addCSourceFile(.{
        .file = dir.path(b, "sqlite3.c"),
        .flags = if (sqlite_debug) &(sqlite_flags ++ [_][]const u8{"-DSQLITE_DEBUG"}) else &sqlite_flags,
    });
    module.addIncludePath(dir);
    const bindings = b.addTranslateC(.{
        .root_source_file = dir.path(b, "sqlite3.h"),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });
    module.addImport("sqlite_c", bindings.createModule());
}

fn addLib(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addSqlite(b, module, false);
    const lib = b.addLibrary(.{ .name = "ramus", .root_module = module });
    lib.installHeader(b.path("include/ramus.h"), "ramus.h");
    lib.installHeader(sqliteDir(b).path(b, "sqlite3.h"), "sqlite3.h");
    return lib;
}
