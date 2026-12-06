//! Test 10 (out of memory), with test 11 (leaks) as a side condition.
//!
//! The db runs on a `fault.Fault` allocator over `std.testing.allocator`, so
//! every allocation ramus makes can be failed and every leak is reported.
//!
//! * Write path: a scenario (a few statements) runs on a fresh branch of a
//!   start snapshot, once for every allocation it makes, with that allocation
//!   failing (`.once`). The statement that hits it must fail with SQLITE_NOMEM
//!   or SQLITE_IOERR_NOMEM; after the rollback the branch must equal the
//!   start state (a unix oracle file), `verify` must pass, the branch must
//!   not be poisoned, and closing it must free everything it allocated. The
//!   first run without a failure must equal the oracle that ran the scenario.
//!   Scenarios: spills inside a transaction, writes at COMMIT, truncation by
//!   auto_vacuum=FULL, incremental_vacuum, growth; all on top of a start
//!   snapshot that already holds pages (path copies of shared nodes).
//! * Handles: db open, snapshot, branch, branch snapshot, fork, the registry,
//!   and SQLite's own allocations in `Branch.open` / `Snapshot.open` (through
//!   `SqliteFault`). Each fails with `OutOfMemory` (RAMUS_NOMEM) and leaves
//!   everything as it was: names, reference counts, accounting, the branch's
//!   connection slot.
//! * Poisoned branch (L25): an allocation failing while SQLite replays its
//!   in-memory journal. Two triggers: (1) an ordinary ROLLBACK with every
//!   allocation from the k-th on failing; (2) a memory-limit refusal with
//!   every later allocation failing until the refused statement ends. For a
//!   poisoned branch every ramus call except close returns RAMUS_CORRUPT,
//!   SQLite calls on its connection fail, close works, nothing leaks, and the
//!   parent snapshot and a sibling branch still equal their oracles; a branch
//!   that is not poisoned must equal its oracle.
//!
//! `test` runs a subset (every allocation of the small scenarios, a stride
//! over the large ones, a few seeds for trigger 2); `test-long` the full sweep.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const capi = @import("../c_api.zig");
const registry = @import("../registry.zig");
const pagetable = @import("../pagetable.zig");
const sql = @import("sql.zig");
const sqlgen = @import("sqlgen.zig");
const fixtures = @import("fixtures.zig");
const dt = @import("differential_test.zig");
const fault = @import("fault.zig");
const test_options = @import("test_options");

const Fault = fault.Fault;

fn isNomem(rc: c_int) bool {
    return rc & 0xff == c.SQLITE_NOMEM or rc == c.SQLITE_IOERR_NOMEM;
}

/// A fixture on a failing allocator with a start snapshot (base + `setup`)
/// and a unix oracle file holding the same state.
const Fixture = struct {
    gpa: Allocator,
    fault: *Fault,
    env: dt.Env,
    start: *ramus.Snapshot,
    /// `pre.db`: the start state, through the unix VFS.
    pre: [:0]u8,

    fn init(gpa: Allocator, cfg: dt.Config, setup: []const [:0]const u8) !Fixture {
        const f = try gpa.create(Fault);
        errdefer gpa.destroy(f);
        f.* = .init(gpa);
        var env = try dt.Env.initWith(gpa, cfg, f.allocator());
        errdefer env.deinit();
        const pre = try env.tmp.file(gpa, "pre.db");
        errdefer gpa.free(pre);
        try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "pre.db", .data = env.base_bytes });
        {
            const o = try sql.open(pre, c.SQLITE_OPEN_READWRITE, "unix");
            defer sql.close(o);
            try dt.setPragmas(o, cfg.cache_size);
            for (setup) |s| try sql.exec(o, s);
        }
        const sb = try env.root.branch(.{});
        defer sb.close() catch unreachable;
        {
            const conn = try sb.open(.{ .cache_size = cfg.cache_size });
            defer sql.close(conn);
            for (setup) |s| try sql.exec(conn, s);
        }
        const start = try sb.snapshot();
        return .{ .gpa = gpa, .fault = f, .env = env, .start = start, .pre = pre };
    }

    fn deinit(x: *Fixture) void {
        x.fault.disarm();
        x.start.release();
        x.gpa.free(x.pre);
        x.env.deinit();
        x.gpa.destroy(x.fault);
    }

    fn preConn(x: *Fixture) !*c.sqlite3 {
        return sql.open(x.pre, c.SQLITE_OPEN_READONLY, "unix");
    }

    /// Fails if `conn` differs from the start state.
    fn expectStart(x: *Fixture, conn: *c.sqlite3) !void {
        const o = try x.preConn();
        defer sql.close(o);
        if (try dt.compareState(x.gpa, o, conn)) |m| {
            defer x.gpa.free(m);
            std.debug.print("against the start state: {s}\n", .{m});
            return error.TestUnexpectedResult;
        }
    }
};

// --- write path -------------------------------------------------------------------

/// One atomic unit: a single autocommit statement or BEGIN ... COMMIT, so
/// that a failure anywhere leaves the start state.
const Scenario = struct {
    name: []const u8,
    cfg: dt.Config,
    /// Applied to the start snapshot, so the scenario's branch shares pages
    /// (and tree nodes) with it.
    setup: []const [:0]const u8,
    stmts: []const [:0]const u8,
};

const setup_common = [_][:0]const u8{"UPDATE t1 SET d = d + 1 WHERE id % 2 = 1"};

const scenarios = [_]Scenario{
    .{
        .name = "spills in a transaction",
        .cfg = .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 },
        .setup = &setup_common,
        .stmts = &.{
            "BEGIN",
            "UPDATE t1 SET b = b || 'x' WHERE id % 3 = 0",
            "INSERT INTO t1(a, b, c) SELECT a, b, c FROM t1 WHERE id < 150",
            "DELETE FROM t2 WHERE v % 2 = 0",
            "COMMIT",
        },
    },
    .{
        .name = "all writes at COMMIT (default cache)",
        .cfg = .{ .page_size = 1024, .auto_vacuum = .none, .cache_size = -2000 },
        .setup = &setup_common,
        .stmts = &.{
            "BEGIN",
            "UPDATE t1 SET a = coalesce(a, 0) + 1 WHERE id % 4 = 1",
            "INSERT INTO t2(k, v, w) SELECT k || '-n', v + 100000, w FROM t2 WHERE v % 5 = 0",
            "COMMIT",
        },
    },
    .{
        .name = "auto_vacuum=FULL truncation at commit (autocommit)",
        .cfg = .{ .page_size = 4096, .auto_vacuum = .full, .cache_size = 10 },
        .setup = &setup_common,
        .stmts = &.{"DELETE FROM t1 WHERE id > 300"},
    },
    .{
        .name = "incremental_vacuum and growth in one transaction",
        .cfg = .{ .page_size = 512, .auto_vacuum = .incremental, .cache_size = 100 },
        .setup = &setup_common,
        .stmts = &.{
            "BEGIN",
            "DELETE FROM t1 WHERE id % 2 = 0",
            "PRAGMA incremental_vacuum",
            "INSERT INTO t1(a, b) SELECT a, printf('%.600c', 'g') FROM t1 WHERE id < 200",
            "COMMIT",
        },
    },
};

const SweepTotals = struct {
    runs: usize = 0,
    nomem: usize = 0,
    ioerr_nomem: usize = 0,
    allocs: usize = 0,
};

/// Runs `sc` once without failures (it must equal the oracle that ran it, and
/// it counts the allocation points N), then once per chosen allocation point
/// k < N with that allocation failing: all of them (`full`), or 24 spread
/// over 0..N-1 including the first and the last.
fn sweep(gpa: Allocator, sc: Scenario, full: bool) !SweepTotals {
    var x = try Fixture.init(gpa, sc.cfg, sc.setup);
    defer x.deinit();
    const db = x.env.db;
    // The oracle of a run without failures.
    {
        const bytes = try x.env.tmp.dir.dir.readFileAlloc(testing.io, "pre.db", gpa, .unlimited);
        defer gpa.free(bytes);
        try x.env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "post.db", .data = bytes });
    }
    const post = try x.env.tmp.file(gpa, "post.db");
    defer gpa.free(post);
    {
        const o = try sql.open(post, c.SQLITE_OPEN_READWRITE, "unix");
        defer sql.close(o);
        try dt.setPragmas(o, sc.cfg.cache_size);
        for (sc.stmts) |s| try sql.exec(o, s);
    }

    const baseline = db.stats();
    const names = registry.count();
    var t: SweepTotals = .{};
    t.allocs = try runOnce(gpa, &x, sc, null, post);
    try testing.expect(t.allocs > 0);
    const n_points: usize = if (full) t.allocs else @min(t.allocs, 24);
    for (0..n_points) |j| {
        const k = if (full or n_points < 2) j else j * (t.allocs - 1) / (n_points - 1);
        errdefer std.debug.print("OOM sweep \"{s}\": allocation {d} of {d} failing\n", .{ sc.name, k, t.allocs });
        _ = try runOnce(gpa, &x, sc, .{ .k = k, .totals = &t }, post);
        const now = db.stats();
        try testing.expectEqual(baseline.overlay_bytes, now.overlay_bytes);
        try testing.expectEqual(baseline.live_branches, now.live_branches);
        try testing.expectEqual(baseline.live_snapshots, now.live_snapshots);
        try testing.expectEqual(@as(u64, 0), now.branch_owned_bytes);
        try testing.expectEqual(names, registry.count());
    }
    return t;
}

const Injection = struct { k: usize, totals: *SweepTotals };

/// One run of `sc` on a fresh branch of the start snapshot; with `inject`,
/// allocation `k` fails and the run must fail and roll back. Returns the
/// number of allocations the run made.
fn runOnce(gpa: Allocator, x: *Fixture, sc: Scenario, inject: ?Injection, post: [:0]const u8) !usize {
    const br = try x.start.branch(.{});
    defer br.close() catch unreachable;
    const conn = try br.open(.{ .cache_size = sc.cfg.cache_size });
    defer sql.close(conn);

    x.fault.arm(if (inject) |i| i.k else std.math.maxInt(usize) - 1, .once);
    var failed_at: ?usize = null;
    var rc: c_int = c.SQLITE_OK;
    for (sc.stmts, 0..) |s, i| {
        var o = try dt.execute(gpa, conn, s);
        defer o.deinit(gpa);
        if (o.rc != c.SQLITE_OK) {
            failed_at = i;
            rc = o.rc;
            break;
        }
    }
    const injected = x.fault.failed();
    const allocs = x.fault.allocs.load(.monotonic);
    x.fault.disarm();

    const inj = inject orelse {
        if (failed_at) |i| {
            std.debug.print("statement {d} failed ({d}) without an injected failure\n", .{ i, rc });
            return error.TestUnexpectedResult;
        }
        const o = try sql.open(post, c.SQLITE_OPEN_READONLY, "unix");
        defer sql.close(o);
        if (try dt.compareState(gpa, o, conn)) |m| {
            defer gpa.free(m);
            std.debug.print("after the full scenario: {s}\n", .{m});
            return error.TestUnexpectedResult;
        }
        return allocs;
    };
    inj.totals.runs += 1;
    try testing.expectEqual(@as(usize, 1), injected);
    const at = failed_at orelse {
        std.debug.print("an allocation failed, but every statement succeeded\n", .{});
        return error.TestUnexpectedResult;
    };
    if (!isNomem(rc)) {
        std.debug.print("statement {d} \"{s}\" failed with {d} ({s}), expected SQLITE_NOMEM or SQLITE_IOERR_NOMEM\n", .{ at, sc.stmts[at], rc, c.sqlite3_errstr(rc) });
        return error.TestUnexpectedResult;
    }
    if (rc == c.SQLITE_IOERR_NOMEM) inj.totals.ioerr_nomem += 1 else inj.totals.nomem += 1;
    if (c.sqlite3_get_autocommit(conn) == 0) try sql.exec(conn, "ROLLBACK");
    try sql.exec(conn, "SELECT count(*) FROM sqlite_schema");
    try testing.expect(!br.isPoisoned());
    try testing.expect(!br.rollback_window);
    try x.expectStart(conn);
    _ = try pagetable.verify(gpa, &.{ x.env.root.tree.overlay(), x.start.tree.overlay(), &br.overlay });
    return allocs;
}

test "oom: every allocation on the write path fails in turn; rollback restores the start state; nothing leaks" {
    const gpa = testing.allocator;
    for (scenarios) |sc| {
        const t = try sweep(gpa, sc, test_options.long);
        std.debug.print("OOM sweep \"{s}\" (page_size={d}): {d} allocation points, {d} runs: {d} SQLITE_NOMEM, {d} SQLITE_IOERR_NOMEM\n", .{
            sc.name, sc.cfg.page_size, t.allocs, t.runs, t.nomem, t.ioerr_nomem,
        });
        try testing.expect(t.runs >= @min(t.allocs, 24));
    }
}

// --- handles ------------------------------------------------------------------------

/// Everything a failed handle call must leave unchanged.
const World = struct {
    stats: ramus.Stats,
    names: usize,
    start_refs: u32,
    owned_estimate: u64,
    file_set: bool,
    opener_set: bool,
    conn_set: bool,

    fn take(db: *ramus.Db, start: *ramus.Snapshot, br: *ramus.Branch) World {
        return .{
            .stats = db.stats(),
            .names = registry.count(),
            .start_refs = start.refs.load(.monotonic),
            .owned_estimate = br.owned_estimate,
            .file_set = br.file != null,
            .opener_set = br.opener != null,
            .conn_set = br.conn != null,
        };
    }

    fn expectSame(a: World, b: World) !void {
        try testing.expectEqualDeep(a, b);
    }
};

/// Calls `op` with allocation k failing for k = 0, 1, ... until it succeeds
/// without a failure; every failure must be `OutOfMemory` and leave `World`
/// unchanged. `op` frees what it created on success. Returns the number of
/// allocation points.
fn sweepHandle(gpa: Allocator, x: *Fixture, br: *ramus.Branch, comptime what: []const u8, ctx: anytype, comptime op: fn (@TypeOf(ctx)) ramus.Error!void) !usize {
    var k: usize = 0;
    while (true) : (k += 1) {
        const before = World.take(x.env.db, x.start, br);
        x.fault.arm(k, .once);
        const r = op(ctx);
        const injected = x.fault.failed();
        x.fault.disarm();
        if (r) |_| {
            if (injected != 0) {
                std.debug.print(what ++ ": allocation {d} failed, but the call succeeded\n", .{k});
                return error.TestUnexpectedResult;
            }
            return k;
        } else |e| {
            errdefer std.debug.print(what ++ ": allocation {d} failing\n", .{k});
            try testing.expectEqual(error.OutOfMemory, e);
            try World.expectSame(before, World.take(x.env.db, x.start, br));
            _ = try pagetable.verify(gpa, &.{ x.env.root.tree.overlay(), x.start.tree.overlay(), &br.overlay });
        }
    }
}

/// Same with the registry's `add` failing (after `after` successful adds).
fn failRegistry(x: *Fixture, br: *ramus.Branch, after: u32, ctx: anytype, comptime op: fn (@TypeOf(ctx)) ramus.Error!void) !void {
    const before = World.take(x.env.db, x.start, br);
    registry.test_fail_add_after = after;
    defer registry.test_fail_add_after = null;
    try testing.expectError(error.OutOfMemory, op(ctx));
    try testing.expectEqual(@as(?u32, null), registry.test_fail_add_after);
    try World.expectSame(before, World.take(x.env.db, x.start, br));
}

const Ops = struct {
    x: *Fixture,
    br: *ramus.Branch,

    fn dbSnapshot(o: Ops) ramus.Error!void {
        const s = try o.x.env.db.snapshot();
        s.release();
    }
    fn snapshotBranch(o: Ops) ramus.Error!void {
        const b = try o.x.start.branch(.{});
        b.close() catch unreachable;
    }
    fn branchSnapshot(o: Ops) ramus.Error!void {
        const s = try o.br.snapshot();
        s.release();
        // Undo the accounting reset of a successful snapshot for the next
        // round's comparison: the branch's pages are its own again.
        _ = o.br.stats();
    }
    fn branchFork(o: Ops) ramus.Error!void {
        const b = try o.br.fork(.{});
        b.close() catch unreachable;
        _ = o.br.stats();
    }
};

test "oom: db open, snapshot, branch, fork and the registry fail with OutOfMemory and change nothing" {
    const gpa = testing.allocator;
    var x = try Fixture.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 }, &setup_common);
    defer x.deinit();

    // Db.open: every allocation (path copies, side-file names, the Db).
    var points: usize = 0;
    while (true) : (points += 1) {
        x.fault.arm(points, .once);
        const r = ramus.Db.open(x.env.base, .{ .allocator = x.fault.allocator() });
        const injected = x.fault.failed();
        x.fault.disarm();
        if (r) |db2| {
            try testing.expectEqual(@as(usize, 0), injected);
            try db2.close();
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    try testing.expect(points > 0);

    // A branch with pages of its own, so snapshot and fork have something to
    // share (and accounting to keep).
    const br = try x.start.branch(.{});
    defer br.close() catch unreachable;
    {
        const conn = try br.open(.{ .cache_size = 10 });
        defer sql.close(conn);
        try sql.exec(conn, "UPDATE t1 SET b = 'own' WHERE id < 200");
    }
    _ = br.stats(); // exact owned bytes in the estimate
    const ops: Ops = .{ .x = &x, .br = br };

    const n_snap = try sweepHandle(gpa, &x, br, "Db.snapshot", ops, Ops.dbSnapshot);
    const n_branch = try sweepHandle(gpa, &x, br, "Snapshot.branch", ops, Ops.snapshotBranch);
    const n_bsnap = try sweepHandle(gpa, &x, br, "Branch.snapshot", ops, Ops.branchSnapshot);
    const n_fork = try sweepHandle(gpa, &x, br, "Branch.fork", ops, Ops.branchFork);
    try testing.expect(n_snap > 0 and n_branch > 0 and n_bsnap > 0 and n_fork > n_bsnap);

    // The registry: the snapshot's or the branch's name cannot be added.
    try failRegistry(&x, br, 0, ops, Ops.dbSnapshot);
    try failRegistry(&x, br, 0, ops, Ops.snapshotBranch);
    try failRegistry(&x, br, 0, ops, Ops.branchSnapshot);
    try failRegistry(&x, br, 0, ops, Ops.branchFork); // the snapshot's name
    try failRegistry(&x, br, 1, ops, Ops.branchFork); // the child's name

    // Through the C API: RAMUS_NOMEM, *out stays NULL.
    {
        x.fault.arm(0, .once);
        var child: ?*ramus.Branch = null;
        const rc = capi.ramus_branch_fork(br, null, &child);
        x.fault.disarm();
        try testing.expectEqual(@as(c_int, 1), rc);
        try testing.expect(child == null);
        try testing.expectEqualStrings("out of memory", std.mem.span(capi.ramus_errstr(rc)));
    }
    std.debug.print("OOM handles: allocation points Db.open {d}, Db.snapshot {d}, Snapshot.branch {d}, Branch.snapshot {d}, Branch.fork {d}; registry failures 5\n", .{ points, n_snap, n_branch, n_bsnap, n_fork });
}

test "oom: SQLite running out of memory in Branch.open / Snapshot.open gives OutOfMemory and changes nothing" {
    const gpa = testing.allocator;
    var x = try Fixture.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 }, &setup_common);
    defer x.deinit();
    const br = try x.start.branch(.{});
    defer br.close() catch unreachable;

    try fault.SqliteFault.install();
    defer fault.SqliteFault.uninstall();

    var counts: [2]usize = .{ 0, 0 };
    for (0..2) |which| {
        var k: usize = 0;
        while (true) : (k += 1) {
            errdefer std.debug.print("{s}: SQLite allocation {d} failing\n", .{ if (which == 0) "Branch.open" else "Snapshot.open", k });
            const before = World.take(x.env.db, x.start, br);
            fault.SqliteFault.arm(k);
            const r = if (which == 0) br.open(.{ .cache_size = 10 }) else x.start.open();
            const injected = fault.SqliteFault.failed();
            fault.SqliteFault.disarm();
            if (r) |conn| {
                sql.close(conn);
                // SQLite tolerates some failures (benign allocations); the
                // sweep ends at the first call that saw none.
                if (injected == 0) break;
            } else |e| {
                try testing.expectEqual(error.OutOfMemory, e);
                try World.expectSame(before, World.take(x.env.db, x.start, br));
                counts[which] += 1;
            }
        }
        try testing.expect(counts[which] > 0);
    }
    // Through the C API.
    fault.SqliteFault.arm(0);
    var out: ?*c.sqlite3 = null;
    const rc = capi.ramus_snapshot_open(x.start, &out);
    fault.SqliteFault.disarm();
    try testing.expectEqual(@as(c_int, 1), rc);
    try testing.expect(out == null);
    // Both still open normally.
    const conn = try br.open(.{});
    sql.close(conn);
    std.debug.print("OOM opens: Branch.open failed with OutOfMemory at {d} SQLite allocation points, Snapshot.open at {d}\n", .{ counts[0], counts[1] });
}

// --- poisoned branch -----------------------------------------------------------------

/// The poisoned-branch contract (ramus.h): every ramus call on `br` except
/// close returns RAMUS_CORRUPT (`*out` stays NULL; stats fills in its
/// numbers), SQLite calls on its connection fail, closing both works and the
/// db's poisoned count drops back. Closes `conn` and `br`.
fn expectPoisoned(gpa: Allocator, db: *ramus.Db, br: *ramus.Branch, conn: *c.sqlite3) !void {
    const corrupt: c_int = @backingInt(ramus.Code.corrupt);
    try testing.expect(br.isPoisoned());
    try testing.expectEqual(@as(usize, 1), db.stats().poisoned_branches);
    // Zig API
    try testing.expectError(error.Corrupt, br.snapshot());
    try testing.expectError(error.Corrupt, br.fork(.{}));
    try testing.expectError(error.Corrupt, br.open(.{}));
    try testing.expectError(error.Corrupt, br.setLimit(0));
    try testing.expect(br.stats().poisoned);
    // C API
    var snap: ?*ramus.Snapshot = null;
    try testing.expectEqual(corrupt, capi.ramus_branch_snapshot(br, &snap));
    try testing.expect(snap == null);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(capi.ramus_errmsg()), "poisoned") != null);
    var child: ?*ramus.Branch = null;
    try testing.expectEqual(corrupt, capi.ramus_branch_fork(br, null, &child));
    try testing.expect(child == null);
    var conn2: ?*c.sqlite3 = null;
    try testing.expectEqual(corrupt, capi.ramus_branch_open(br, null, &conn2));
    try testing.expect(conn2 == null);
    try testing.expectEqual(corrupt, capi.ramus_branch_set_limit(br, 0));
    var usage: capi.BranchStats = undefined;
    try testing.expectEqual(corrupt, capi.ramus_branch_stats(br, &usage));
    try testing.expect(usage.poisoned != 0);
    try testing.expectEqual(br.overlay.bounds().page_count, usage.page_count);
    // SQLite calls on the connection fail.
    for ([_][:0]const u8{ "SELECT count(*) FROM t1", "INSERT INTO t1(a) VALUES (1)", "PRAGMA integrity_check", "BEGIN IMMEDIATE" }) |q| {
        var o = try dt.execute(gpa, conn, q);
        defer o.deinit(gpa);
        if (o.rc == c.SQLITE_OK) {
            std.debug.print("\"{s}\" succeeded on a poisoned branch\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    // Close works.
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_close(conn));
    try testing.expectEqual(@as(c_int, 0), capi.ramus_branch_close(br));
    try testing.expectEqual(@as(usize, 0), db.stats().poisoned_branches);
}

/// A connection on `snap` (or `br`) must equal the unix file `oracle`.
fn expectEqualTo(gpa: Allocator, conn: *c.sqlite3, oracle: [:0]const u8, what: []const u8) !void {
    const o = try sql.open(oracle, c.SQLITE_OPEN_READONLY, "unix");
    defer sql.close(o);
    if (try dt.compareState(gpa, o, conn)) |m| {
        defer gpa.free(m);
        std.debug.print("{s} differs from its oracle: {s}\n", .{ what, m });
        return error.TestUnexpectedResult;
    }
}

/// A sibling branch of the start snapshot with writes of its own, and its
/// oracle (`sib.db`).
const Sibling = struct {
    br: *ramus.Branch,
    conn: *c.sqlite3,
    oracle: [:0]u8,

    fn init(gpa: Allocator, x: *Fixture, from: *ramus.Snapshot, from_file: []const u8) !Sibling {
        const bytes = try x.env.tmp.dir.dir.readFileAlloc(testing.io, from_file, gpa, .unlimited);
        defer gpa.free(bytes);
        try x.env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "sib.db", .data = bytes });
        const oracle = try x.env.tmp.file(gpa, "sib.db");
        errdefer gpa.free(oracle);
        const write = "UPDATE t2 SET v = v + 1000000 WHERE v % 3 = 0";
        {
            const o = try sql.open(oracle, c.SQLITE_OPEN_READWRITE, "unix");
            defer sql.close(o);
            try dt.setPragmas(o, x.env.cfg.cache_size);
            try sql.exec(o, write);
        }
        const br = try from.branch(.{});
        errdefer br.close() catch unreachable;
        const conn = try br.open(.{ .cache_size = x.env.cfg.cache_size });
        try sql.exec(conn, write);
        return .{ .br = br, .conn = conn, .oracle = oracle };
    }

    fn check(s: *Sibling, gpa: Allocator) !void {
        try expectEqualTo(gpa, s.conn, s.oracle, "sibling branch");
    }

    fn deinit(s: *Sibling, gpa: Allocator) void {
        sql.close(s.conn);
        s.br.close() catch unreachable;
        gpa.free(s.oracle);
    }
};

test "oom: allocations failing while an ordinary ROLLBACK replays the journal" {
    const gpa = testing.allocator;
    var x = try Fixture.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 }, &setup_common);
    defer x.deinit();
    var sib = try Sibling.init(gpa, &x, x.start, "pre.db");
    defer sib.deinit(gpa);
    const txn = [_][:0]const u8{
        "BEGIN",
        "UPDATE t1 SET b = b || 'r' WHERE id % 2 = 0",
        "INSERT INTO t1(a, b, c) SELECT a, b, c FROM t1 WHERE id < 300",
        "DELETE FROM t2 WHERE v % 4 = 1",
    };
    var poisoned: [2]usize = .{ 0, 0 };
    var recovered: [2]usize = .{ 0, 0 };
    var rollback_allocs: usize = 0;
    for ([_]fault.Mode{ .once, .sticky }, 0..) |mode, mi| {
        var k: usize = 0;
        while (true) : (k += 1) {
            errdefer std.debug.print("ROLLBACK with allocation {d} failing ({t})\n", .{ k, mode });
            const br = try x.start.branch(.{});
            var br_open = true;
            defer if (br_open) br.close() catch unreachable;
            const conn = try br.open(.{ .cache_size = 10 });
            var conn_open = true;
            defer if (conn_open) sql.close(conn);
            for (txn) |s| try sql.exec(conn, s);
            try testing.expect(br.stats().owned_bytes > 0); // the transaction spilled

            x.fault.arm(k, mode);
            var o = try dt.execute(gpa, conn, "ROLLBACK");
            defer o.deinit(gpa);
            const injected = x.fault.failed();
            rollback_allocs = @max(rollback_allocs, x.fault.allocs.load(.monotonic));
            x.fault.disarm();
            if (injected == 0) {
                try testing.expectEqual(@as(c_int, c.SQLITE_OK), o.rc);
                try x.expectStart(conn);
                break;
            }
            if (br.isPoisoned()) {
                poisoned[mi] += 1;
                conn_open = false;
                br_open = false;
                try expectPoisoned(gpa, x.env.db, br, conn);
            } else {
                recovered[mi] += 1;
                try sql.exec(conn, "SELECT count(*) FROM sqlite_schema");
                try testing.expect(!br.rollback_window);
                try x.expectStart(conn);
                _ = try pagetable.verify(gpa, &.{ x.env.root.tree.overlay(), x.start.tree.overlay(), &br.overlay, &sib.br.overlay });
            }
            // The parent snapshot and the sibling are untouched either way.
            const ro = try x.start.open();
            defer sql.close(ro);
            try x.expectStart(ro);
            try sib.check(gpa);
        }
    }
    std.debug.print("OOM in an ordinary ROLLBACK ({d} allocations when nothing fails): one failure: {d} recovered, {d} poisoned; every allocation from the k-th on failing: {d} recovered, {d} poisoned\n", .{
        rollback_allocs, recovered[0], poisoned[0], recovered[1], poisoned[1],
    });
}

/// Which allocations a `stickySeed` run fails.
const Trigger = enum {
    /// Every allocation of every ROLLBACK and ROLLBACK TO statement (no limit).
    rollback,
    /// Every allocation from a memory-limit refusal to the end of the refused
    /// statement (random limits, as in limit_test.zig).
    refusal,
};

const StickyTotals = struct {
    /// Statements that ran with failures armed / that hit at least one.
    armed: usize = 0,
    hit: usize = 0,
    recovered: usize = 0,
    poisoned: usize = 0,
    /// Seed and statement of each poisoning (at most one per seed).
    poisoned_at: ?struct { seed: u64, stmt: usize } = null,
};

fn armOnRefusal(ctx: *anyopaque, _: *ramus.Branch) void {
    const f: *Fault = @ptrCast(@alignCast(ctx));
    f.arm(0, .sticky);
}

fn sameOutcome(want: dt.Outcome, got: dt.Outcome) bool {
    return want.rc == got.rc and std.mem.eql(u8, want.msg, got.msg) and std.mem.eql(u8, want.rows.items, got.rows.items) and
        want.changes == got.changes and want.autocommit == got.autocommit;
}

/// A `sqlgen` script on a branch of a start snapshot against a unix oracle,
/// with allocations failing as `trigger` says. A statement that hits a failure
/// must leave the branch either recovered (equal to the oracle once the
/// oracle has rolled back too) or poisoned (then the poisoned-branch contract
/// holds, the parent snapshot and a sibling still equal their oracles, and
/// the run ends).
fn stickySeed(gpa: Allocator, seed: u64, ops: usize, trigger: Trigger) !StickyTotals {
    const cfg = dt.configFor(seed);
    var x = try Fixture.init(gpa, cfg, &setup_common);
    defer x.deinit();
    var sib = try Sibling.init(gpa, &x, x.start, "pre.db");
    defer sib.deinit(gpa);
    {
        const bytes = try x.env.tmp.dir.dir.readFileAlloc(testing.io, "pre.db", gpa, .unlimited);
        defer gpa.free(bytes);
        try x.env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "b.db", .data = bytes });
    }
    const opath = try x.env.tmp.file(gpa, "b.db");
    defer gpa.free(opath);
    const oconn = try sql.open(opath, c.SQLITE_OPEN_READWRITE, "unix");
    defer sql.close(oconn);
    try dt.setPragmas(oconn, cfg.cache_size);
    const br = try x.start.branch(.{});
    var br_open = true;
    defer if (br_open) br.close() catch unreachable;
    const bconn = try br.open(.{ .cache_size = cfg.cache_size });
    var bconn_open = true;
    defer if (bconn_open) sql.close(bconn);
    const reset_table = "CREATE TEMP TABLE IF NOT EXISTS reset_changes(x)";
    const reset_changes = "DELETE FROM temp.reset_changes";
    try sql.exec(bconn, reset_table);
    try sql.exec(oconn, reset_table);

    if (trigger == .refusal) ramus.test_on_refusal = .{ .ctx = x.fault, .call = armOnRefusal };
    defer ramus.test_on_refusal = null;

    var script = try sqlgen.generate(gpa, seed ^ 0x0a11_0c00, ops, cfg.page_size);
    defer script.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var t: StickyTotals = .{};
    errdefer std.debug.print("sticky OOM seed {d} ({t}; page_size={d} auto_vacuum={t} cache_size={d})\n", .{ seed, trigger, cfg.page_size, cfg.auto_vacuum, cfg.cache_size });

    for (script.stmts, 0..) |text, i| {
        errdefer std.debug.print("at statement {d}: {s}\n", .{ i, text });
        var limit: u64 = br.limit;
        if (trigger == .refusal) {
            if (i % 20 == 0) {
                const owned = br.stats().owned_bytes;
                limit = if (rnd.uintLessThan(u8, 4) == 0) 0 else owned + rnd.uintAtMost(u64, 40) * (cfg.page_size + 16);
                try br.setLimit(limit);
            }
            if (std.mem.startsWith(u8, text, "ROLLBACK TO")) try br.setLimit(1);
        }
        const armed = trigger == .rollback and std.mem.startsWith(u8, text, "ROLLBACK");
        if (armed) x.fault.arm(0, .sticky);
        const refusals_before = br.refusals;
        const failed_before = x.fault.failed();
        var got = try dt.execute(gpa, bconn, text);
        defer got.deinit(gpa);
        // (`failed` counts since the last `arm`, which may be a refusal.)
        const injected = x.fault.failed() - (if (armed) 0 else failed_before);
        x.fault.disarm();
        if (trigger == .refusal and !br.isPoisoned()) try br.setLimit(limit);
        const refused = br.refusals != refusals_before;
        if (armed or refused) t.armed += 1;
        if (injected > 0) t.hit += 1;

        if (br.isPoisoned()) {
            t.poisoned += 1;
            t.poisoned_at = .{ .seed = seed, .stmt = i };
            bconn_open = false;
            br_open = false;
            try expectPoisoned(gpa, x.env.db, br, bconn);
            const ro = try x.start.open();
            defer sql.close(ro);
            try x.expectStart(ro);
            try sib.check(gpa);
            _ = try pagetable.verify(gpa, &.{ x.env.root.tree.overlay(), x.start.tree.overlay(), &sib.br.overlay });
            return t;
        }
        if ((injected > 0 or refused) and got.rc != c.SQLITE_OK) {
            // The branch's transaction is gone: bring the oracle to the same
            // point. (A RELEASE that fails to commit leaves an empty
            // transaction open, see L29.)
            if (injected > 0) t.recovered += 1;
            if (c.sqlite3_get_autocommit(bconn) == 0) try sql.exec(bconn, "ROLLBACK");
            if (c.sqlite3_get_autocommit(oconn) == 0) try sql.exec(oconn, "ROLLBACK");
            try dt.mirrorFailedStatement(oconn, text);
            try sql.exec(bconn, reset_changes);
            try sql.exec(oconn, reset_changes);
            try sql.exec(bconn, "SELECT count(*) FROM sqlite_schema");
            try testing.expect(!br.rollback_window);
            if (try dt.compareState(gpa, oconn, bconn)) |m| {
                defer gpa.free(m);
                std.debug.print("after a failed statement ({d} \"{s}\"): {s}\n", .{ got.rc, got.msg, m });
                return error.TestUnexpectedResult;
            }
            continue;
        }
        // No failure reached the statement's result: same outcome as the oracle.
        if (injected > 0) t.recovered += 1;
        var want = try dt.execute(gpa, oconn, text);
        defer want.deinit(gpa);
        if (!sameOutcome(want, got)) {
            std.debug.print("differs: oracle {d} \"{s}\" autocommit {d}, branch {d} \"{s}\" autocommit {d}\n", .{ want.rc, want.msg, want.autocommit, got.rc, got.msg, got.autocommit });
            return error.TestUnexpectedResult;
        }
    }
    try br.setLimit(0);
    if (c.sqlite3_get_autocommit(oconn) == 0 or c.sqlite3_get_autocommit(bconn) == 0) {
        if (try dt.compareOne(gpa, "ROLLBACK", oconn, bconn)) |m| {
            defer gpa.free(m);
            std.debug.print("final ROLLBACK: {s}\n", .{m});
            return error.TestUnexpectedResult;
        }
    }
    if (try dt.compareState(gpa, oconn, bconn)) |m| {
        defer gpa.free(m);
        std.debug.print("end of run: {s}\n", .{m});
        return error.TestUnexpectedResult;
    }
    return t;
}

/// `-Dsql-seed=N` runs only seed N.
fn stickyRun(gpa: Allocator, trigger: Trigger, all_seeds: []const u64, ops: usize) !StickyTotals {
    const one = [1]u64{test_options.sql_seed orelse 0};
    const seeds = if (test_options.sql_seed != null) &one else all_seeds;
    var total: StickyTotals = .{};
    for (seeds) |seed| {
        const t = try stickySeed(gpa, seed, ops, trigger);
        total.armed += t.armed;
        total.hit += t.hit;
        total.recovered += t.recovered;
        total.poisoned += t.poisoned;
        if (t.poisoned_at) |p| {
            total.poisoned_at = p;
            std.debug.print("sticky OOM ({t}): seed {d} poisoned at statement {d}\n", .{ trigger, p.seed, p.stmt });
        }
    }
    std.debug.print("sticky OOM ({t}): {d} seeds x {d}: {d} statements armed, {d} hit a failure: {d} recovered, {d} poisoned\n", .{
        trigger, seeds.len, ops, total.armed, total.hit, total.recovered, total.poisoned,
    });
    return total;
}

fn seedRange(comptime n: usize) [n]u64 {
    var out: [n]u64 = undefined;
    for (&out, 0..) |*s, i| s.* = i;
    return out;
}

test "oom: random SQL with every ROLLBACK running out of memory: the branch recovers or is poisoned" {
    const gpa = testing.allocator;
    const long_seeds = seedRange(40);
    const fast_seeds = [_]u64{ 0, 3, 5, 10 };
    _ = try stickyRun(gpa, .rollback, if (test_options.long) &long_seeds else &fast_seeds, if (test_options.long) 1500 else 300);
}

test "oom: random SQL running out of memory after every limit refusal: the branch recovers or is poisoned" {
    const gpa = testing.allocator;
    const long_seeds = seedRange(40);
    // Seed 15 is the one seed of 40 x 1500 whose rollback after a refusal
    // needs a new page (at statement 163): the branch is poisoned there.
    const fast_seeds = [_]u64{ 0, 15 };
    const t = try stickyRun(gpa, .refusal, if (test_options.long) &long_seeds else &fast_seeds, if (test_options.long) 1500 else 200);
    if (test_options.sql_seed == null) try testing.expect(t.poisoned > 0);
}
