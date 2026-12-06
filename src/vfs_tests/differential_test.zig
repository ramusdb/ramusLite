//! Test 3 (differential random SQL) and test 6 (flatten).
//!
//! Test 3: a script from `sqlgen.zig` runs on a branch of a fixture (the
//! `ramus` VFS) and on a plain copy of the fixture (the `unix` VFS, the
//! oracle) with the same pragmas: locking_mode=EXCLUSIVE, journal_mode=MEMORY,
//! temp_store=MEMORY and the same cache_size (as low as 10 pages, so that
//! transactions spill and rollbacks rewrite pages). After every statement the
//! two must agree on the result code, the error message, every row, the
//! change count and the autocommit state; every `check_every` statements and
//! at the end on the full state (schema, every table, integrity_check,
//! page_count, freelist_count, dbstat). At the end the branch's snapshot,
//! flattened, must be byte-identical to the oracle file (test 6: the flat
//! file passes integrity_check with stock SQLite and works as the base of a
//! new `Db`). Fixture page size, auto_vacuum mode and cache size follow from
//! the seed. On failure the test prints the seed and a minimized script.
//!
//! `zig build test -Dsql-seed=N [-Dsql-ops=M]` re-runs one seed. Seeds run in
//! parallel (one thread per core); `test-long` and `test-soak` print one
//! progress line per seed. Intermediate state checks are sparser for 16 and
//! 64 KiB pages (`checkEvery`); the end-of-run checks always run.
//!
//! Test 6 also covers: an unchanged snapshot flattens to the base's bytes;
//! flatten refuses the base, replaces another file atomically and leaves no
//! temporary file. And the pragma checks: a branch rejects journal_mode,
//! locking_mode and page_size changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const sql = @import("sql.zig");
const fixtures = @import("fixtures.zig");
const sqlgen = @import("sqlgen.zig");
const minimize = @import("minimize.zig").minimize;
const test_options = @import("test_options");

pub const Config = struct {
    page_size: u32,
    auto_vacuum: fixtures.AutoVacuum,
    cache_size: i64,
};

/// Every page size and auto_vacuum pair within 15 consecutive seeds; cache
/// sizes from 10 pages (spills) to SQLite's default.
pub fn configFor(seed: u64) Config {
    const sizes = [_]u32{ 512, 1024, 4096, 16384, 65536 };
    const caches = [_]i64{ 10, 100, -2000 };
    return .{
        .page_size = sizes[seed % sizes.len],
        .auto_vacuum = @fromBackingInt(@intCast(seed % 3)),
        .cache_size = caches[(seed / 3) % caches.len],
    };
}

/// One fixture with its ramus `Db` and a root snapshot to branch from.
pub const Env = struct {
    gpa: Allocator,
    cfg: Config,
    tmp: fixtures.Tmp,
    base: [:0]u8,
    oracle: [:0]u8,
    flat: [:0]u8,
    base_bytes: []u8,
    db: *ramus.Db,
    root: *ramus.Snapshot,

    pub fn init(gpa: Allocator, cfg: Config) !Env {
        return initWith(gpa, cfg, std.heap.c_allocator);
    }

    /// `db_allocator` backs the `Db` (handles and overlay pages).
    pub fn initWith(gpa: Allocator, cfg: Config, db_allocator: Allocator) !Env {
        var tmp = try fixtures.Tmp.init(gpa);
        errdefer tmp.deinit(gpa);
        const base = try tmp.file(gpa, "base.db");
        errdefer gpa.free(base);
        const oracle = try tmp.file(gpa, "oracle.db");
        errdefer gpa.free(oracle);
        const flat = try tmp.file(gpa, "flat.db");
        errdefer gpa.free(flat);
        try fixtures.create(gpa, base, .{ .page_size = cfg.page_size, .seed = 11, .auto_vacuum = cfg.auto_vacuum });
        const base_bytes = try tmp.dir.dir.readFileAlloc(testing.io, "base.db", gpa, .unlimited);
        errdefer gpa.free(base_bytes);
        const db = try ramus.Db.open(base, .{ .allocator = db_allocator });
        errdefer db.close() catch unreachable;
        const root = try db.snapshot();
        return .{ .gpa = gpa, .cfg = cfg, .tmp = tmp, .base = base, .oracle = oracle, .flat = flat, .base_bytes = base_bytes, .db = db, .root = root };
    }

    pub fn deinit(e: *Env) void {
        const gpa = e.gpa;
        e.root.release();
        // Test 11: with every handle gone, no overlay byte is left.
        const st = e.db.stats();
        if (st.overlay_bytes != 0 or st.branch_owned_bytes != 0)
            std.debug.panic("leak: {d} overlay bytes ({d} owned by branches) after all handles closed", .{ st.overlay_bytes, st.branch_owned_bytes });
        e.db.close() catch |err| std.debug.panic("db close: {t} ({s})", .{ err, ramus.lastMessage() });
        // The base must be exactly as created: nothing writes to it.
        const now = e.tmp.dir.dir.readFileAlloc(testing.io, "base.db", gpa, .unlimited) catch @panic("re-reading the base");
        defer gpa.free(now);
        if (!std.mem.eql(u8, now, e.base_bytes)) @panic("the base file changed");
        gpa.free(e.base_bytes);
        gpa.free(e.flat);
        gpa.free(e.oracle);
        gpa.free(e.base);
        e.tmp.deinit(gpa);
    }
};

/// A divergence: where (statement index, or null for an end-of-run check)
/// and what. `msg` is owned.
const Failure = struct {
    at: ?usize,
    msg: []u8,
};

/// What one statement did on one connection.
pub const Outcome = struct {
    rc: c_int,
    msg: []u8,
    rows: std.ArrayList(u8),
    changes: i64,
    autocommit: c_int,

    pub fn deinit(o: *Outcome, gpa: Allocator) void {
        gpa.free(o.msg);
        o.rows.deinit(gpa);
    }
};

pub fn execute(gpa: Allocator, db: *c.sqlite3, text: [:0]const u8) !Outcome {
    var out: Outcome = .{ .rc = c.SQLITE_OK, .msg = &.{}, .rows = .empty, .changes = 0, .autocommit = 0 };
    errdefer out.rows.deinit(gpa);
    var st: ?*c.sqlite3_stmt = null;
    var rc = c.sqlite3_prepare_v2(db, text, -1, &st, null);
    if (rc == c.SQLITE_OK) if (st) |s| {
        defer _ = c.sqlite3_finalize(s);
        while (true) {
            rc = c.sqlite3_step(s);
            if (rc != c.SQLITE_ROW) break;
            const n = c.sqlite3_column_count(s);
            var i: c_int = 0;
            while (i < n) : (i += 1) {
                const ty = c.sqlite3_column_type(s, i);
                try out.rows.append(gpa, "?ifTbN"[@intCast(ty)]);
                switch (ty) {
                    c.SQLITE_INTEGER => try out.rows.print(gpa, "{d}", .{c.sqlite3_column_int64(s, i)}),
                    c.SQLITE_FLOAT => try out.rows.print(gpa, "{x}", .{@as(u64, @bitCast(c.sqlite3_column_double(s, i)))}),
                    c.SQLITE_TEXT, c.SQLITE_BLOB => {
                        const p: ?[*]const u8 = if (ty == c.SQLITE_TEXT) c.sqlite3_column_text(s, i) else @ptrCast(c.sqlite3_column_blob(s, i));
                        const len: usize = @intCast(c.sqlite3_column_bytes(s, i));
                        try out.rows.print(gpa, "{d}:", .{len});
                        if (p) |bytes| try out.rows.appendSlice(gpa, bytes[0..len]);
                    },
                    else => {},
                }
                try out.rows.append(gpa, '|');
            }
            try out.rows.append(gpa, '\n');
        }
        if (rc == c.SQLITE_DONE) rc = c.SQLITE_OK;
    };
    out.rc = if (rc == c.SQLITE_OK) rc else c.sqlite3_extended_errcode(db);
    out.msg = try gpa.dupe(u8, if (rc == c.SQLITE_OK) "" else std.mem.span(c.sqlite3_errmsg(db)));
    out.changes = c.sqlite3_changes64(db);
    out.autocommit = c.sqlite3_get_autocommit(db);
    return out;
}

/// Runs `text` on both connections; a description of the difference, if any.
pub fn compareOne(gpa: Allocator, text: [:0]const u8, oracle: *c.sqlite3, branch: *c.sqlite3) !?[]u8 {
    return compareOutcome(gpa, text, oracle, branch, true);
}

/// `check_changes`: compare sqlite3_changes too (it keeps the count of the
/// connection's latest INSERT/UPDATE/DELETE, so it means nothing after a query).
fn compareOutcome(gpa: Allocator, text: [:0]const u8, oracle: *c.sqlite3, branch: *c.sqlite3, check_changes: bool) !?[]u8 {
    var want = try execute(gpa, oracle, text);
    defer want.deinit(gpa);
    var got = try execute(gpa, branch, text);
    defer got.deinit(gpa);
    if (want.rc != got.rc or !std.mem.eql(u8, want.msg, got.msg))
        return try std.fmt.allocPrint(gpa, "result: oracle {d} \"{s}\", branch {d} \"{s}\"", .{ want.rc, want.msg, got.rc, got.msg });
    if (!std.mem.eql(u8, want.rows.items, got.rows.items)) {
        const w = want.rows.items;
        const g = got.rows.items;
        const at = std.mem.indexOfDiff(u8, w, g).?;
        const from = at -| 40;
        return try std.fmt.allocPrint(gpa, "rows differ at byte {d} (oracle {d} bytes, branch {d} bytes)\n  oracle: ...{s}\n  branch: ...{s}", .{
            at, w.len, g.len, w[from..@min(w.len, at + 40)], g[from..@min(g.len, at + 40)],
        });
    }
    if (check_changes and want.changes != got.changes) return try std.fmt.allocPrint(gpa, "changes: oracle {d}, branch {d}", .{ want.changes, got.changes });
    if (want.autocommit != got.autocommit) return try std.fmt.allocPrint(gpa, "autocommit: oracle {d}, branch {d}", .{ want.autocommit, got.autocommit });
    return null;
}

/// Compares the whole database state of the two connections.
pub fn compareState(gpa: Allocator, oracle: *c.sqlite3, other: *c.sqlite3) !?[]u8 {
    const fixed = [_][:0]const u8{
        "SELECT type, name, tbl_name, rootpage, sql FROM sqlite_schema",
        "PRAGMA integrity_check",
        "PRAGMA page_count",
        "PRAGMA freelist_count",
        "PRAGMA auto_vacuum",
        "SELECT name, path, pageno, pagetype, ncell, payload, unused, mx_payload FROM dbstat",
    };
    for (fixed) |q| if (try compareOutcome(gpa, q, oracle, other, false)) |m| return try prefixed(gpa, q, m);
    const ok = try sql.scalar(gpa, oracle, "PRAGMA integrity_check");
    defer gpa.free(ok);
    if (!std.mem.eql(u8, ok, "ok")) return try std.fmt.allocPrint(gpa, "the oracle fails integrity_check: {s}", .{ok});
    const tables = try sql.rows(gpa, oracle, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name");
    defer sql.freeRows(gpa, tables);
    for (tables) |name| {
        // sqlite_stat1 is compared as a set: ANALYZE inserts its rows in the
        // order of the connection's in-memory schema hash, which depends on
        // when the connection last loaded the schema (an error path that
        // rolls back can reload it), not on the database.
        const order = if (std.mem.eql(u8, name, "sqlite_stat1")) " ORDER BY 1, 2, 3" else "";
        const q = try std.fmt.allocPrintSentinel(gpa, "SELECT * FROM \"{s}\"{s}", .{ name, order }, 0);
        defer gpa.free(q);
        if (try compareOutcome(gpa, q, oracle, other, false)) |m| return try prefixed(gpa, q, m);
    }
    return null;
}

pub fn prefixed(gpa: Allocator, query: []const u8, msg: []u8) ![]u8 {
    defer gpa.free(msg);
    return std.fmt.allocPrint(gpa, "state check \"{s}\": {s}", .{ query, msg });
}

/// After a statement failed on a branch (a limit refusal or an injected
/// allocation failure) and the oracle skipped it: gives the oracle the
/// connection state the failed statement left behind. Only
/// `PRAGMA auto_vacuum=X` has such state: SQLite records the pending mode
/// (`db->nextAutovac`, applied by the next VACUUM) when the statement is
/// prepared, and a rollback does not undo it (LIMITATIONS L29). The oracle
/// runs it in a transaction that it rolls back. The oracle must be in
/// autocommit mode.
pub fn mirrorFailedStatement(oracle: *c.sqlite3, text: [:0]const u8) !void {
    if (!std.ascii.startsWithIgnoreCase(text, "PRAGMA auto_vacuum")) return;
    try sql.exec(oracle, "BEGIN");
    var o = try execute(std.heap.c_allocator, oracle, text);
    o.deinit(std.heap.c_allocator);
    try sql.exec(oracle, "ROLLBACK");
}

pub fn setPragmas(db: *c.sqlite3, cache_size: i64) !void {
    try sql.exec(db, "PRAGMA locking_mode=EXCLUSIVE");
    try sql.exec(db, "PRAGMA journal_mode=MEMORY");
    try sql.exec(db, "PRAGMA temp_store=MEMORY");
    var buf: [48]u8 = undefined;
    try sql.exec(db, try std.fmt.bufPrintSentinel(&buf, "PRAGMA cache_size={d}", .{cache_size}, 0));
}

/// Runs `stmts` on a fresh branch and a fresh oracle copy and compares them
/// (see the file comment). Errors are infrastructure failures; a divergence
/// is returned as a `Failure`.
fn run(env: *Env, stmts: []const [:0]const u8, check_every: usize) !?Failure {
    const gpa = env.gpa;
    try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "oracle.db", .data = env.base_bytes });

    const branch = try env.root.branch(.{});
    var branch_open = true;
    defer if (branch_open) branch.close() catch |e| std.debug.panic("branch close: {t} ({s})", .{ e, ramus.lastMessage() });
    var bconn: ?*c.sqlite3 = try branch.open(.{ .cache_size = env.cfg.cache_size });
    defer if (bconn) |d| sql.close(d);
    var oconn: ?*c.sqlite3 = try sql.open(env.oracle, c.SQLITE_OPEN_READWRITE, "unix");
    defer if (oconn) |d| sql.close(d);
    try setPragmas(oconn.?, env.cfg.cache_size);

    for (stmts, 0..) |text, i| {
        if (try compareOne(gpa, text, oconn.?, bconn.?)) |m| return .{ .at = i, .msg = m };
        if (check_every > 0 and (i + 1) % check_every == 0)
            if (try compareState(gpa, oconn.?, bconn.?)) |m| return .{ .at = i, .msg = m };
    }
    if (c.sqlite3_get_autocommit(oconn.?) == 0 or c.sqlite3_get_autocommit(bconn.?) == 0)
        if (try compareOne(gpa, "ROLLBACK", oconn.?, bconn.?)) |m| return .{ .at = null, .msg = try prefixed(gpa, "final ROLLBACK", m) };
    if (try compareState(gpa, oconn.?, bconn.?)) |m| return .{ .at = null, .msg = m };

    // Byte-level check: the branch's committed state, flattened, against the
    // oracle file.
    const snap = try branch.snapshot();
    defer snap.release();
    sql.close(bconn.?);
    bconn = null;
    try branch.close();
    branch_open = false;
    sql.close(oconn.?);
    oconn = null;
    try snap.flatten(env.flat);
    {
        const want = try env.tmp.dir.dir.readFileAlloc(testing.io, "oracle.db", gpa, .unlimited);
        defer gpa.free(want);
        const got = try env.tmp.dir.dir.readFileAlloc(testing.io, "flat.db", gpa, .unlimited);
        defer gpa.free(got);
        if (std.mem.indexOfDiff(u8, want, got)) |at| {
            const ps = env.cfg.page_size;
            return .{ .at = null, .msg = try std.fmt.allocPrint(gpa, "flattened file differs from the oracle file at byte {d} (page {d}, offset {d}); sizes: oracle {d}, flat {d}", .{
                at, at / ps + 1, at % ps, want.len, got.len,
            }) };
        }
    }

    // Test 6: the flat file is a regular database and a valid base.
    {
        const flat = try sql.open(env.flat, c.SQLITE_OPEN_READONLY, "unix");
        defer sql.close(flat);
        const ok = try sql.scalar(gpa, flat, "PRAGMA integrity_check");
        defer gpa.free(ok);
        if (!std.mem.eql(u8, ok, "ok")) return .{ .at = null, .msg = try std.fmt.allocPrint(gpa, "flat file: integrity_check gave {s}", .{ok}) };
    }
    const db2 = try ramus.Db.open(env.flat, .{});
    defer db2.close() catch |e| std.debug.panic("db close: {t} ({s})", .{ e, ramus.lastMessage() });
    const s2 = try db2.snapshot();
    defer s2.release();
    const conn2 = try s2.open();
    defer sql.close(conn2);
    const ro = try sql.open(env.oracle, c.SQLITE_OPEN_READONLY, "unix");
    defer sql.close(ro);
    if (try compareState(gpa, ro, conn2)) |m| return .{ .at = null, .msg = try prefixed(gpa, "flat file as a new base", m) };
    return null;
}

const Repro = struct {
    env: *Env,
    stmts: []const [:0]const u8,
    buf: [][:0]const u8,
    check_every: usize,

    pub fn fails(r: *Repro, idx: []const usize) !bool {
        for (idx, 0..) |i, j| r.buf[j] = r.stmts[i];
        if (try run(r.env, r.buf[0..idx.len], r.check_every)) |f| {
            r.env.gpa.free(f.msg);
            return true;
        }
        return false;
    }
};

/// Statements between intermediate full-state checks: fewer checks for large
/// pages, where one check (every table, dbstat) dominates the run time. The
/// end-of-run checks (full state, byte-level flatten) always run.
fn checkEvery(page_size: u32) usize {
    return if (page_size >= 65536) 400 else if (page_size >= 16384) 100 else 50;
}

fn runSeed(gpa: Allocator, seed: u64, ops: usize, pool: ?*SeedPool) !void {
    const cfg = configFor(seed);
    var env = try Env.init(gpa, cfg);
    defer env.deinit();
    var script = try sqlgen.generate(gpa, seed, ops, cfg.page_size);
    defer script.deinit();
    const t0 = Io.Timestamp.now(testing.io, .awake).toNanoseconds();
    const failure = (try run(&env, script.stmts, checkEvery(cfg.page_size))) orelse {
        if (test_options.long) {
            const ms = @divTrunc(Io.Timestamp.now(testing.io, .awake).toNanoseconds() - t0, std.time.ns_per_ms);
            std.debug.print("sql seed {d}/{d}: page_size={d} auto_vacuum={t} cache_size={d} ops={d} ok in {d} ms\n", .{ seed, test_options.sql_seeds, cfg.page_size, cfg.auto_vacuum, cfg.cache_size, ops, ms });
        }
        return;
    };
    defer gpa.free(failure.msg);
    // In a parallel run only the first failing seed prints its report.
    if (pool) |p| if (p.failed_seed.cmpxchgStrong(std.math.maxInt(u64), seed, .acq_rel, .acquire) != null) return error.TestUnexpectedResult;

    var at_buf: [32]u8 = undefined;
    const at = if (failure.at) |i| try std.fmt.bufPrint(&at_buf, "statement {d}", .{i}) else "end of run";
    std.debug.print(
        \\
        \\=== SQL differential test FAILED: seed {d} ({d} statements) ===
        \\config: page_size={d} auto_vacuum={t} cache_size={d}
        \\at: {s}
        \\{s}
        \\reproduce: zig build test -Dsql-seed={d} -Dsql-ops={d}
        \\
    , .{ seed, ops, cfg.page_size, cfg.auto_vacuum, cfg.cache_size, at, failure.msg, seed, ops });
    if (failure.at) |i| std.debug.print("statement {d}: {s}\n", .{ i, script.stmts[i] });
    std.debug.print("minimizing...\n", .{});

    // Shrink the failing prefix (state checks off, so that only the script
    // decides; the end-of-run checks still apply).
    const prefix = if (failure.at) |i| script.stmts[0 .. i + 1] else script.stmts;
    var repro: Repro = .{ .env = &env, .stmts = prefix, .buf = try gpa.alloc([:0]const u8, prefix.len), .check_every = 0 };
    defer gpa.free(repro.buf);
    const all = try gpa.alloc(usize, prefix.len);
    defer gpa.free(all);
    for (all, 0..) |*x, i| x.* = i;
    const kept = if (try repro.fails(all)) try minimize(gpa, prefix.len, &repro, 3000) else null;
    if (kept) |k| {
        defer gpa.free(k);
        for (k, 0..) |i, j| repro.buf[j] = prefix[i];
        const again = try run(&env, repro.buf[0..k.len], 0);
        std.debug.print("minimized to {d} statements: {s}\n-- script --\n", .{ k.len, if (again) |f| f.msg else "(no longer fails?)" });
        if (again) |f| gpa.free(f.msg);
        for (k) |i| std.debug.print("{s};\n", .{prefix[i]});
        std.debug.print("-- end --\n", .{});
    } else {
        std.debug.print("the prefix alone does not fail without state checks; full script:\n", .{});
        for (prefix) |s| std.debug.print("{s};\n", .{s});
    }
    return error.TestUnexpectedResult;
}

test "differential: random SQL on a branch matches a unix copy, byte for byte" {
    const gpa = testing.allocator;
    if (test_options.sql_seed) |seed| return runSeed(gpa, seed, test_options.sql_ops, null);
    const seeds = test_options.sql_seeds;
    if (seeds == 0) return;
    // Seeds are independent (each has its own fixture, db, branch and
    // oracle), so they run on one thread per core.
    const n_threads: usize = @intCast(@min(seeds, std.Thread.getCpuCount() catch 1));
    var pool: SeedPool = .{ .seeds = seeds, .ops = test_options.sql_ops };
    const threads = try gpa.alloc(std.Thread, n_threads);
    defer gpa.free(threads);
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    for (threads) |*t| {
        t.* = try std.Thread.spawn(.{}, SeedPool.worker, .{ &pool, gpa });
        started += 1;
    }
    for (threads[0..started]) |t| t.join();
    started = 0;
    if (pool.first_error) |e| {
        std.debug.print("SQL differential test: seed {d} failed ({t})\n", .{ pool.failed_seed.load(.acquire), e });
        return e;
    }
}

const SeedPool = struct {
    seeds: u64,
    ops: usize,
    next: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    failed_seed: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    first_error: ?anyerror = null,

    fn worker(p: *SeedPool, gpa: Allocator) void {
        while (!p.stop.load(.acquire)) {
            const seed = p.next.fetchAdd(1, .monotonic);
            if (seed >= p.seeds) return;
            runSeed(gpa, seed, p.ops, p) catch |e| {
                // A failure claims failed_seed in runSeed; an infrastructure
                // error may not have: claim it here.
                _ = p.failed_seed.cmpxchgStrong(std.math.maxInt(u64), seed, .acq_rel, .acquire);
                if (p.failed_seed.load(.acquire) == seed) p.first_error = e;
                p.stop.store(true, .release);
                return;
            };
        }
    }
};

// --- test 6: flatten -------------------------------------------------------------------

test "flatten: an unchanged snapshot flattens to the base's bytes" {
    const gpa = testing.allocator;
    for ([_]u32{ 512, 4096, 65536 }) |ps| {
        var env = try Env.init(gpa, .{ .page_size = ps, .auto_vacuum = .none, .cache_size = -2000 });
        defer env.deinit();
        try env.root.flatten(env.flat);
        const got = try env.tmp.dir.dir.readFileAlloc(testing.io, "flat.db", gpa, .unlimited);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, env.base_bytes, got);
    }
}

test "flatten: refuses the base, replaces another file, leaves no temporary file" {
    const gpa = testing.allocator;
    var env = try Env.init(gpa, .{ .page_size = 1024, .auto_vacuum = .none, .cache_size = -2000 });
    defer env.deinit();

    try testing.expectError(error.Misuse, env.root.flatten(env.base));
    try testing.expect(std.mem.indexOf(u8, ramus.lastMessage(), "base") != null);

    // A branch with changes, flattened over an existing unrelated file.
    try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "flat.db", .data = "not a database" });
    const branch = try env.root.branch(.{});
    defer branch.close() catch unreachable;
    {
        const conn = try branch.open(.{});
        defer sql.close(conn);
        try sql.exec(conn, "DELETE FROM t1 WHERE id % 2 = 0; CREATE TABLE z(x); INSERT INTO z VALUES (1)");
    }
    const snap = try branch.snapshot();
    defer snap.release();
    try snap.flatten(env.flat);
    const flat = try sql.open(env.flat, c.SQLITE_OPEN_READONLY, "unix");
    defer sql.close(flat);
    const n = try sql.scalar(gpa, flat, "SELECT count(*) FROM z");
    defer gpa.free(n);
    try testing.expectEqualStrings("1", n);

    // A missing directory is an I/O error.
    const bad = try env.tmp.file(gpa, "no-such-dir/x.db");
    defer gpa.free(bad);
    try testing.expectError(error.Io, snap.flatten(bad));

    var it = env.tmp.dir.dir.iterate();
    while (try it.next(testing.io)) |entry|
        try testing.expect(std.mem.indexOf(u8, entry.name, ".ramus-tmp-") == null);
}

// --- pragma enforcement ----------------------------------------------------------------

test "pragmas: a branch rejects journal_mode, locking_mode and page_size changes" {
    const gpa = testing.allocator;
    var env = try Env.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = -2000 });
    defer env.deinit();
    const branch = try env.root.branch(.{});
    defer branch.close() catch unreachable;
    const conn = try branch.open(.{});
    defer sql.close(conn);
    for ([_][:0]const u8{
        "PRAGMA journal_mode=WAL",
        "PRAGMA journal_mode=DELETE",
        "PRAGMA journal_mode=OFF",
        "PRAGMA journal_mode=TRUNCATE",
        "PRAGMA journal_mode=PERSIST",
        "PRAGMA main.journal_mode=WAL",
        "PRAGMA locking_mode=NORMAL",
        "PRAGMA page_size=8192",
        "PRAGMA page_size=1024",
    }) |p| {
        var msg: [*c]u8 = null;
        const rc = c.sqlite3_exec(conn, p, null, null, &msg);
        defer c.sqlite3_free(msg);
        if (rc != c.SQLITE_ERROR or msg == null or !std.mem.startsWith(u8, std.mem.span(msg), "ramus: ")) {
            std.debug.print("\"{s}\": rc {d}, message {?s}\n", .{ p, rc, if (msg == null) null else std.mem.span(msg) });
            return error.TestUnexpectedResult;
        }
    }
    // Allowed: the values the branch already has, and queries.
    try sql.exec(conn, "PRAGMA journal_mode=MEMORY; PRAGMA locking_mode=EXCLUSIVE; PRAGMA page_size=4096");
    for ([_][2][:0]const u8{
        .{ "PRAGMA journal_mode", "memory" },
        .{ "PRAGMA locking_mode", "exclusive" },
        .{ "PRAGMA page_size", "4096" },
    }) |q| {
        const v = try sql.scalar(gpa, conn, q[0]);
        defer gpa.free(v);
        try testing.expectEqualStrings(q[1], v);
    }
    // VACUUM after a rejected page_size change keeps the page size and works.
    try testing.expectEqual(c.SQLITE_ERROR, c.sqlite3_exec(conn, "PRAGMA page_size=1024", null, null, null));
    try sql.exec(conn, "DELETE FROM t1 WHERE id % 3 = 0; VACUUM");
    const ps = try sql.scalar(gpa, conn, "PRAGMA page_size");
    defer gpa.free(ps);
    try testing.expectEqualStrings("4096", ps);
    const ok = try sql.scalar(gpa, conn, "PRAGMA integrity_check");
    defer gpa.free(ok);
    try testing.expectEqualStrings("ok", ok);
}

test "flatten: error paths remove the temporary file and leave the target as it was" {
    const gpa = testing.allocator;
    var env = try Env.init(gpa, .{ .page_size = 1024, .auto_vacuum = .none, .cache_size = -2000 });
    defer env.deinit();
    const dir = env.tmp.dir.dir;

    // 1. A write failure in the middle of the file.
    try dir.writeFile(testing.io, .{ .sub_path = "flat.db", .data = "previous contents" });
    ramus.test_flatten_fail_at = 3 * 1024;
    try testing.expectError(error.Io, env.root.flatten(env.flat));
    try testing.expect(ramus.test_flatten_fail_at == null); // the hook fired
    try testing.expect(std.mem.indexOf(u8, ramus.lastMessage(), "injected") != null);
    {
        const now = try dir.readFileAlloc(testing.io, "flat.db", gpa, .unlimited);
        defer gpa.free(now);
        try testing.expectEqualStrings("previous contents", now);
    }
    try expectNoTempFiles(dir);

    // 2. The rename fails: the target is a directory.
    try dir.createDir(testing.io, "flatdir", .default_dir);
    const target = try env.tmp.file(gpa, "flatdir");
    defer gpa.free(target);
    try testing.expectError(error.Io, env.root.flatten(target));
    try testing.expect(std.mem.indexOf(u8, ramus.lastMessage(), "rename") != null);
    try expectNoTempFiles(dir);

    // 3. A changed base is refused before anything is written (no temp file).
    // (The base is restored afterwards: Env.deinit checks its bytes.)
    try testing.expectEqual(@as(usize, 0), env.db.stats().live_branches);
    try dir.writeFile(testing.io, .{ .sub_path = "base.db", .data = env.base_bytes });
    try testing.expectError(error.Format, env.root.flatten(env.flat));
    try expectNoTempFiles(dir);
}

fn expectNoTempFiles(dir: std.Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, ".ramus-tmp-") != null) {
            std.debug.print("temporary file left behind: {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
}
