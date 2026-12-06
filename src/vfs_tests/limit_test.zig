//! Per-branch memory limit (step 4) and the owner-thread check.
//!
//! A write that would add a page past the branch's limit gets SQLITE_FULL;
//! SQLite then rolls the transaction back (see ramus.h, "Memory limit"). The
//! oracle is a unix copy that never ran the refused transaction (or statement,
//! in autocommit mode): rollback leaves free pages with leftover bytes that
//! the oracle never wrote, so these tests compare the logical state (schema,
//! every table, integrity_check, page_count, freelist_count, dbstat), not the
//! bytes.
//!
//! * The differential test runs `sqlgen` scripts with a random small limit
//!   (re-chosen every 20 statements; at random, 1 byte during a ROLLBACK TO),
//!   under each `synchronous` mode. A refused statement must fail with
//!   SQLITE_FULL and leave the connection in autocommit mode; the oracle then
//!   rolls back its open transaction, and the states must agree. The rollback
//!   window must be closed after the refused statement and one read.
//! * Targeted tests: a refusal mid-transaction with a 10-page cache (spills)
//!   under synchronous OFF/NORMAL/FULL/EXTRA; autocommit; raising the limit;
//!   a fork of a branch near its limit; stats; sqlite3_close with the
//!   transaction still open; sqlite3_close_v2 with a statement still open
//!   (the statement holds pages, so SQLite replays its in-memory journal only
//!   when the zombie connection really closes: the window stays open until
//!   then).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const pagetable = @import("../pagetable.zig");
const sql = @import("sql.zig");
const sqlgen = @import("sqlgen.zig");
const dt = @import("differential_test.zig");
const test_options = @import("test_options");

const syncs = [_][:0]const u8{ "PRAGMA synchronous=OFF", "PRAGMA synchronous=NORMAL", "PRAGMA synchronous=FULL", "PRAGMA synchronous=EXTRA" };

/// Statement that writes about 1.2 MB in 4096-byte pages, the same on every
/// connection (no random functions).
const big_insert: [:0]const u8 =
    "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 3000) " ++
    "INSERT INTO t1(a, b, c) SELECT i, printf('big %d', i), zeroblob(300) FROM r";

/// One fixture, a branch with its connection, and a unix oracle with the
/// same pragmas.
const Pair = struct {
    gpa: Allocator,
    env: dt.Env,
    br: *ramus.Branch,
    bconn: ?*c.sqlite3,
    oconn: *c.sqlite3,
    cache_size: i64,
    /// Other branches sharing pages with `br` (for `verify`).
    others: [4]*const pagetable.Overlay = undefined,
    n_others: usize = 0,

    fn init(gpa: Allocator, cfg: dt.Config, options: ramus.BranchOptions, sync: ?[:0]const u8) !Pair {
        var env = try dt.Env.init(gpa, cfg);
        errdefer env.deinit();
        try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "oracle.db", .data = env.base_bytes });
        const br = try env.root.branch(options);
        errdefer br.close() catch unreachable;
        const bconn = try br.open(.{ .cache_size = cfg.cache_size });
        errdefer sql.close(bconn);
        const oconn = try sql.open(env.oracle, c.SQLITE_OPEN_READWRITE, "unix");
        errdefer sql.close(oconn);
        try dt.setPragmas(oconn, cfg.cache_size);
        if (sync) |s| {
            try sql.exec(bconn, s);
            try sql.exec(oconn, s);
        }
        try sql.exec(bconn, reset_table);
        try sql.exec(oconn, reset_table);
        return .{ .gpa = gpa, .env = env, .br = br, .bconn = bconn, .oconn = oconn, .cache_size = cfg.cache_size };
    }

    fn deinit(p: *Pair) void {
        if (p.bconn) |d| sql.close(d);
        sql.close(p.oconn);
        p.br.close() catch |e| std.debug.panic("branch close: {t} ({s})", .{ e, ramus.lastMessage() });
        p.env.deinit();
    }

    /// Runs `text` on both and expects the same outcome.
    fn both(p: *Pair, text: [:0]const u8) !void {
        if (try dt.compareOne(p.gpa, text, p.oconn, p.bconn.?)) |m| {
            defer p.gpa.free(m);
            std.debug.print("\"{s}\": {s}\n", .{ text, m });
            return error.TestUnexpectedResult;
        }
    }

    fn expectSameState(p: *Pair) !void {
        if (try dt.compareState(p.gpa, p.oconn, p.bconn.?)) |m| {
            defer p.gpa.free(m);
            std.debug.print("{s}\n", .{m});
            return error.TestUnexpectedResult;
        }
        var all: [5]*const pagetable.Overlay = undefined;
        all[0] = &p.br.overlay;
        for (p.others[0..p.n_others], 1..) |o, i| all[i] = o;
        _ = try pagetable.verify(p.gpa, all[0 .. 1 + p.n_others]);
    }

    /// Runs `text` on the branch only, expecting a refusal: SQLITE_FULL and
    /// autocommit mode. The oracle rolls back its open transaction.
    fn refused(p: *Pair, text: [:0]const u8) !void {
        const before = p.br.refusals;
        var got = try dt.execute(p.gpa, p.bconn.?, text);
        defer got.deinit(p.gpa);
        if (got.rc & 0xff != c.SQLITE_FULL or p.br.refusals == before) {
            std.debug.print("\"{s}\": expected a refusal (SQLITE_FULL), got {d} \"{s}\", refusals {d} -> {d}\n", .{ text, got.rc, got.msg, before, p.br.refusals });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(c_int, 1), got.autocommit);
        if (c.sqlite3_get_autocommit(p.oconn) == 0) try sql.exec(p.oconn, "ROLLBACK");
        try dt.mirrorFailedStatement(p.oconn, text);
        try p.resetChanges();
    }

    fn reopen(p: *Pair) !void {
        std.debug.assert(p.bconn == null);
        p.bconn = try p.br.open(.{ .cache_size = p.cache_size });
        try sql.exec(p.bconn.?, reset_table);
        try p.resetChanges();
    }

    /// sqlite3_changes keeps the count of the latest INSERT/UPDATE/DELETE: a
    /// statement only one side ran leaves them different.
    fn resetChanges(p: *Pair) !void {
        try sql.exec(p.bconn.?, reset_changes);
        try sql.exec(p.oconn, reset_changes);
    }
};

const reset_table = "CREATE TEMP TABLE IF NOT EXISTS reset_changes(x)";
const reset_changes = "DELETE FROM temp.reset_changes";

fn pageCost(page_size: u32) u64 {
    return page_size + 16;
}

/// The window must be closed after the refused statement and one read.
fn expectWindowClosedAfterRead(br: *ramus.Branch, conn: *c.sqlite3) !bool {
    const closed_at_once = !br.rollback_window;
    try sql.exec(conn, "SELECT count(*) FROM sqlite_schema");
    try testing.expect(!br.rollback_window);
    try testing.expect(!br.isPoisoned());
    return closed_at_once;
}

// --- differential --------------------------------------------------------------------

const Totals = struct {
    refusals: usize = 0,
    /// Refused ROLLBACK TO statements (escalated to a full rollback).
    rollback_to: usize = 0,
    /// Refused ROLLBACK / COMMIT statements.
    rollback: usize = 0,
    commit: usize = 0,
    /// Refused RELEASE (commit) that left the connection in a transaction.
    release_left_open: usize = 0,
    /// Windows closed by the end of the refused statement / only after a read.
    closed_at_once: usize = 0,
    closed_after_read: usize = 0,
    /// Largest excess of owned bytes over the limit after a refusal, and
    /// without one.
    overshoot_after_refusal: u64 = 0,
    overshoot_plain: u64 = 0,

    fn add(t: *Totals, o: Totals) void {
        t.refusals += o.refusals;
        t.rollback_to += o.rollback_to;
        t.rollback += o.rollback;
        t.commit += o.commit;
        t.release_left_open += o.release_left_open;
        t.closed_at_once += o.closed_at_once;
        t.closed_after_read += o.closed_after_read;
        t.overshoot_after_refusal = @max(t.overshoot_after_refusal, o.overshoot_after_refusal);
        t.overshoot_plain = @max(t.overshoot_plain, o.overshoot_plain);
    }
};

/// Tree nodes copied by one write are counted after it (ramus.h): a few
/// hundred bytes; allow a page.
const node_slack = 4096;

fn limitSeed(gpa: Allocator, seed: u64, ops: usize) !Totals {
    const cfg = dt.configFor(seed);
    const sync = syncs[seed % syncs.len];
    var p = try Pair.init(gpa, cfg, .{}, sync);
    defer p.deinit();
    var script = try sqlgen.generate(gpa, seed ^ 0x1141_7000, ops, cfg.page_size);
    defer script.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const br = p.br;
    var t: Totals = .{};
    var refused_in_period = false;
    var checked_in_period = false;

    errdefer std.debug.print("limit seed {d} (page_size={d} auto_vacuum={t} cache_size={d} {s})\n", .{ seed, cfg.page_size, cfg.auto_vacuum, cfg.cache_size, sync });
    for (script.stmts, 0..) |text, i| {
        errdefer std.debug.print("at statement {d}: {s}\n", .{ i, text });
        if (i % 20 == 0) {
            const owned = br.stats().owned_bytes;
            const limit: u64 = if (rnd.uintLessThan(u8, 4) == 0) 0 else owned + rnd.uintAtMost(u64, 40) * pageCost(cfg.page_size);
            try br.setLimit(limit);
            refused_in_period = false;
            checked_in_period = false;
        }
        const limit = br.limit;
        const rollback_to = std.mem.startsWith(u8, text, "ROLLBACK TO");
        if (rollback_to) try br.setLimit(1);
        const before = br.refusals;
        var got = try dt.execute(gpa, p.bconn.?, text);
        defer got.deinit(gpa);
        try br.setLimit(limit);

        if (br.refusals != before) {
            t.refusals += 1;
            refused_in_period = true;
            if (got.rc & 0xff != c.SQLITE_FULL) {
                std.debug.print("refused write, but the statement gave {d} \"{s}\"\n", .{ got.rc, got.msg });
                return error.TestUnexpectedResult;
            }
            if (got.autocommit != 1) {
                // A RELEASE that commits and fails leaves an (empty, rolled
                // back) transaction open: SQLite's OP_Savepoint restores
                // autocommit=0 after the failed commit. Only RELEASE does.
                if (!std.mem.startsWith(u8, text, "RELEASE")) {
                    std.debug.print("refused write, but the transaction is still open\n", .{});
                    return error.TestUnexpectedResult;
                }
                t.release_left_open += 1;
                try sql.exec(p.bconn.?, "ROLLBACK");
            }
            if (rollback_to) {
                t.rollback_to += 1;
                if (test_options.long) std.debug.print("limit seed {d}: ROLLBACK TO escalated at statement {d}\n", .{ seed, i });
            }
            if (std.mem.eql(u8, text, "ROLLBACK")) t.rollback += 1;
            if (std.mem.eql(u8, text, "COMMIT")) t.commit += 1;
            if (c.sqlite3_get_autocommit(p.oconn) == 0) try sql.exec(p.oconn, "ROLLBACK");
            try dt.mirrorFailedStatement(p.oconn, text);
            try p.resetChanges();
            if (try expectWindowClosedAfterRead(br, p.bconn.?)) t.closed_at_once += 1 else t.closed_after_read += 1;
            if (!checked_in_period or test_options.sql_seed != null) {
                checked_in_period = true;
                try p.expectSameState();
            }
        } else {
            var want = try dt.execute(gpa, p.oconn, text);
            defer want.deinit(gpa);
            if (want.rc != got.rc or !std.mem.eql(u8, want.msg, got.msg) or !std.mem.eql(u8, want.rows.items, got.rows.items) or
                want.changes != got.changes or want.autocommit != got.autocommit)
            {
                std.debug.print("differs: oracle {d} \"{s}\" autocommit {d}, branch {d} \"{s}\" autocommit {d}\n", .{
                    want.rc, want.msg, want.autocommit, got.rc, got.msg, got.autocommit,
                });
                return error.TestUnexpectedResult;
            }
        }
        if (limit != 0 and !br.rollback_window) {
            const owned = br.stats().owned_bytes;
            if (owned > limit) {
                const over = owned - limit;
                if (refused_in_period) {
                    t.overshoot_after_refusal = @max(t.overshoot_after_refusal, over);
                } else {
                    t.overshoot_plain = @max(t.overshoot_plain, over);
                    if (over > node_slack) {
                        std.debug.print("owned {d} bytes, limit {d}, no refusal yet\n", .{ owned, limit });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
    }
    try br.setLimit(0);
    if (c.sqlite3_get_autocommit(p.oconn) == 0 or c.sqlite3_get_autocommit(p.bconn.?) == 0) try p.both("ROLLBACK");
    try p.expectSameState();
    try testing.expectEqual(@as(usize, 0), p.env.db.stats().poisoned_branches);
    return t;
}

test "limit: random SQL under a small memory limit matches the oracle, every synchronous mode" {
    const gpa = testing.allocator;
    const seeds: u64 = if (test_options.long) 40 else 8;
    const ops: usize = if (test_options.long) 1500 else 300;
    var total: Totals = .{};
    // -Dsql-seed=N runs one seed and checks the full state after every refusal.
    if (test_options.sql_seed) |one| {
        total.add(try limitSeed(gpa, one, ops));
    } else {
        for (0..seeds) |seed| total.add(try limitSeed(gpa, seed, ops));
        // Seed 13 reaches a ROLLBACK TO that needs a new page at statement 139
        // (test-long also hits seeds 12 and 30).
        if (!test_options.long) total.add(try limitSeed(gpa, 13, ops));
    }
    const n_seeds: u64 = if (test_options.sql_seed != null) 1 else if (test_options.long) seeds else seeds + 1;
    std.debug.print(
        "limit differential: {d} seeds x {d}: {d} refused statements ({d} ROLLBACK TO escalated, {d} ROLLBACK, {d} COMMIT, {d} RELEASE left a transaction open); " ++
            "window closed at statement end {d}, after the next read {d}; max overshoot {d} bytes after a refusal, {d} without\n",
        .{ n_seeds, ops, total.refusals, total.rollback_to, total.rollback, total.commit, total.release_left_open, total.closed_at_once, total.closed_after_read, total.overshoot_after_refusal, total.overshoot_plain },
    );
    try testing.expect(total.refusals > 0);
    try testing.expect(total.rollback_to > 0);
}

// --- targeted ------------------------------------------------------------------------

const small: dt.Config = .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 };

test "limit: refused mid-transaction with spills; the branch equals its oracle and stays usable (synchronous OFF/NORMAL/FULL/EXTRA)" {
    const gpa = testing.allocator;
    for (syncs) |sync| {
        errdefer std.debug.print("with {s}\n", .{sync});
        var p = try Pair.init(gpa, small, .{}, sync);
        defer p.deinit();
        try p.both("UPDATE t1 SET a = a + 1 WHERE id % 7 = 0");
        try p.br.setLimit(p.br.stats().owned_bytes + 8 * pageCost(4096));
        try p.both("BEGIN");
        try p.both("UPDATE t1 SET a = a + 1 WHERE id = 5");
        try p.refused(big_insert);
        try p.both("ROLLBACK"); // "cannot rollback - no transaction is active" on both
        _ = try expectWindowClosedAfterRead(p.br, p.bconn.?);
        try p.expectSameState();
        // still usable
        try p.br.setLimit(0);
        try p.both(big_insert);
        try p.both("DELETE FROM t1 WHERE id % 3 = 0");
        try p.expectSameState();
    }
}

test "limit: refused in autocommit mode; raising the limit lets the statement through" {
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, small, .{ .memory_limit = 16 * pageCost(4096) }, null);
    defer p.deinit();
    try p.both("UPDATE t1 SET b = 'x' WHERE id = 1");
    try p.refused(big_insert);
    _ = try expectWindowClosedAfterRead(p.br, p.bconn.?);
    try p.expectSameState();
    const st = p.br.stats();
    try testing.expectEqual(@as(u64, 16 * pageCost(4096)), st.memory_limit);
    try testing.expect(st.refusals >= 1);
    try testing.expect(!st.poisoned);

    try p.br.setLimit(st.owned_bytes + 2000 * pageCost(4096));
    try p.both(big_insert);
    try p.expectSameState();
    const after = p.br.stats();
    try testing.expect(after.owned_bytes > st.owned_bytes);
    try testing.expect(after.owned_bytes <= after.memory_limit);
    try testing.expectEqual(st.refusals, after.refusals);
}

test "limit: a fork of a branch near its limit starts with its own accounting" {
    const gpa = testing.allocator;
    const limit = 64 * pageCost(4096);
    var p = try Pair.init(gpa, small, .{ .memory_limit = limit }, null);
    defer p.deinit();
    // Fill the parent up to its limit.
    try p.refused(big_insert);
    try p.both("UPDATE t1 SET b = b || 'p' WHERE id < 50");
    const parent_before = p.br.stats().owned_bytes;
    try testing.expect(parent_before > limit / 2);

    const child = try p.br.fork(.{ .memory_limit = limit });
    defer child.close() catch unreachable;
    p.others[0] = &child.overlay;
    p.n_others = 1;
    // Everything is shared now: neither side owns anything.
    try testing.expectEqual(@as(u64, 0), p.br.stats().owned_bytes);
    try testing.expectEqual(@as(u64, 0), child.stats().owned_bytes);
    try testing.expectEqual(@as(u64, 0), p.env.db.stats().branch_owned_bytes);

    const cconn = try child.open(.{ .cache_size = 10 });
    defer sql.close(cconn);
    try sql.exec(cconn, "UPDATE t1 SET b = b || 'c' WHERE id < 200");
    const cs = child.stats();
    try testing.expect(cs.owned_bytes > 0 and cs.owned_bytes <= limit);
    try testing.expectEqual(@as(u64, 0), cs.refusals);
    // The parent can again allocate up to its own limit.
    try p.both("UPDATE t1 SET b = b || 'q' WHERE id < 200");
    const ps = p.br.stats();
    try testing.expect(ps.owned_bytes > 0 and ps.owned_bytes <= limit);
    try testing.expectEqual(ps.owned_bytes + cs.owned_bytes, p.env.db.stats().branch_owned_bytes);
    try p.expectSameState();
    // The child refuses past its own limit.
    var got = try dt.execute(gpa, cconn, big_insert);
    defer got.deinit(gpa);
    try testing.expectEqual(@as(c_int, c.SQLITE_FULL), got.rc & 0xff);
    try testing.expect(child.stats().refusals >= 1);
}

test "limit: sqlite3_close with a transaction open, with and without a refusal; reopen equals the oracle" {
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, small, .{}, null);
    defer p.deinit();
    try p.both("UPDATE t1 SET a = -a WHERE id % 5 = 0");

    // A transaction left open, no refusal: close rolls it back.
    try p.both("BEGIN");
    try p.both(big_insert);
    try sql.exec(p.oconn, "ROLLBACK");
    sql.close(p.bconn.?);
    p.bconn = null;
    try p.reopen();
    try p.expectSameState();

    // A refusal while spilling. SQLite rolls back when the statement ends
    // (no other statement holds pages; the close_v2 test covers the replay
    // at close); closing right away must leave the committed state.
    try p.both("BEGIN");
    try p.both("DELETE FROM t1 WHERE id % 2 = 0");
    try p.br.setLimit(p.br.stats().owned_bytes + 4 * pageCost(4096));
    try p.refused(big_insert);
    sql.close(p.bconn.?);
    p.bconn = null;
    try testing.expect(!p.br.rollback_window);
    try testing.expect(!p.br.isPoisoned());
    try p.br.setLimit(0);
    try p.reopen();
    try p.expectSameState();
}

test "limit: sqlite3_close_v2 with a statement open defers the close; the branch reopens equal to the oracle" {
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, small, .{}, null);
    defer p.deinit();
    try p.br.setLimit(p.br.stats().owned_bytes + 4 * pageCost(4096));
    const reader = try @import("fixtures.zig").prepare(p.bconn.?, "SELECT id FROM t1");
    try testing.expectEqual(@as(c_int, c.SQLITE_ROW), c.sqlite3_step(reader));
    try p.refused(big_insert);
    // The reader still holds pages, so the pager could not roll back yet:
    // the in-memory journal is replayed when the connection really closes.
    try testing.expect(p.br.rollback_window);

    try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_close_v2(p.bconn.?));
    p.bconn = null;
    try testing.expect(p.br.isOpen()); // a zombie until the statement goes
    try testing.expectError(error.Busy, p.br.close());
    try testing.expect(p.br.rollback_window);
    _ = c.sqlite3_finalize(reader);
    try testing.expect(!p.br.isOpen());
    try testing.expect(!p.br.rollback_window);
    try p.br.setLimit(0);
    try p.reopen();
    try p.expectSameState();
}

test "limit: sqlite3_db_cacheflush refused at the limit rolls the transaction back" {
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = -2000 }, .{}, null);
    defer p.deinit();
    try p.both("UPDATE t1 SET a = 1 WHERE id % 9 = 0");
    try p.br.setLimit(p.br.stats().owned_bytes + 4 * pageCost(4096));
    try p.both("BEGIN");
    try p.both(big_insert); // fits in the 2000 KiB cache: nothing written yet
    const before = p.br.refusals;
    const rc = c.sqlite3_db_cacheflush(p.bconn.?);
    try testing.expectEqual(@as(c_int, c.SQLITE_FULL), rc & 0xff);
    try testing.expect(p.br.refusals > before);
    // The pager is in its error state: the next statement rolls back.
    var o = try dt.execute(gpa, p.bconn.?, "SELECT count(*) FROM t1");
    defer o.deinit(gpa);
    try testing.expectEqual(@as(c_int, 1), c.sqlite3_get_autocommit(p.bconn.?));
    try sql.exec(p.oconn, "ROLLBACK");
    try p.resetChanges();
    try testing.expect(!p.br.rollback_window);
    try p.expectSameState();
}

test "limit: stats report owned bytes against the limit; everything returns to zero" {
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, small, .{ .memory_limit = 32 * pageCost(4096) }, null);
    defer p.deinit();
    const db = p.env.db;
    try testing.expectEqual(@as(u64, 0), p.br.stats().owned_bytes);
    try p.both("UPDATE t1 SET b = 'y' WHERE id < 20");
    const st = p.br.stats();
    try testing.expect(st.owned_bytes > 0 and st.owned_bytes <= st.memory_limit);
    try testing.expectEqual(st.owned_bytes, db.stats().branch_owned_bytes);
    try testing.expectEqual(@as(u32, @intCast(try scalarInt(gpa, p.bconn.?, "PRAGMA page_count"))), st.page_count);
    try p.refused(big_insert);
    const after = p.br.stats();
    try testing.expect(after.owned_bytes <= after.memory_limit + node_slack);
    try testing.expectEqual(after.owned_bytes, db.stats().branch_owned_bytes);
    try testing.expectEqual(@as(usize, 0), db.stats().poisoned_branches);
}

fn scalarInt(gpa: Allocator, conn: *c.sqlite3, q: [:0]const u8) !i64 {
    const v = try sql.scalar(gpa, conn, q);
    defer gpa.free(v);
    return std.fmt.parseInt(i64, v, 10);
}

test "owner thread: a call from another thread while the connection is open is reported" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    const gpa = testing.allocator;
    var p = try Pair.init(gpa, small, .{}, null);
    defer p.deinit();
    var count: std.atomic.Value(u32) = .init(0);
    ramus.test_owner_violations = &count;
    defer ramus.test_owner_violations = null;
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(br: *ramus.Branch) void {
            _ = br.stats();
            br.setLimit(0) catch unreachable;
        }
    }.run, .{p.br});
    worker.join();
    try testing.expectEqual(@as(u32, 2), count.load(.monotonic));
    // After the connection closes, the branch can move to another thread.
    sql.close(p.bconn.?);
    p.bconn = null;
    const mover = try std.Thread.spawn(.{}, struct {
        fn run(br: *ramus.Branch) void {
            _ = br.stats();
        }
    }.run, .{p.br});
    mover.join();
    try testing.expectEqual(@as(u32, 2), count.load(.monotonic));
    try p.reopen();
}
