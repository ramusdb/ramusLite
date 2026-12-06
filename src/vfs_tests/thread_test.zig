//! Test 8 (multithreading); every test here also runs under ThreadSanitizer
//! (`zig build test-tsan`, names start with "threads:"). Under TSan the db
//! allocates with libc malloc: std.testing.allocator's mutex would add
//! happens-before edges and hide ordering bugs (LIMITATIONS L2).
//!
//! * 8 writer threads each fork a branch from one shared snapshot, open a
//!   connection and run a `sqlgen` script against their own unix oracle,
//!   statement by statement, with full state checks along the way. Every few
//!   statements (between write transactions) a writer publishes a snapshot
//!   of its branch. At the same time other threads: fork and release
//!   snapshots and branches (of the db, the shared snapshot and the
//!   published snapshots); open read-only connections on them and check
//!   integrity_check; ATTACH snapshots by name into an in-memory connection
//!   and DETACH them; read `ramus_db_stats`.
//! * `ramus_errmsg` is per thread: two threads failing differently at the
//!   same moment each read their own message.
//! * `ramus_db_close` racing with the release of the last handle (a
//!   snapshot, a branch, or a read-only connection holding the last snapshot
//!   reference) on another thread: OK or RAMUS_BUSY, never a crash or a leak.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const capi = @import("../c_api.zig");
const registry = @import("../registry.zig");
const sql = @import("sql.zig");
const sqlgen = @import("sqlgen.zig");
const fixtures = @import("fixtures.zig");
const dt = @import("differential_test.zig");
const test_options = @import("test_options");

fn dbAllocator() Allocator {
    return if (test_options.tsan) std.heap.c_allocator else testing.allocator;
}

const n_writers = 8;

fn lock(m: *std.c.pthread_mutex_t) void {
    std.debug.assert(std.c.pthread_mutex_lock(m) == .SUCCESS);
}

fn unlock(m: *std.c.pthread_mutex_t) void {
    std.debug.assert(std.c.pthread_mutex_unlock(m) == .SUCCESS);
}

const Shared = struct {
    gpa: Allocator,
    env: *dt.Env,
    ops: usize,
    failures: std.atomic.Value(u32) = .init(0),
    writers_left: std.atomic.Value(u32) = .init(n_writers),
    /// One published snapshot per writer (guarded by `mutex`).
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    published: [n_writers]?*ramus.Snapshot = @splat(null),
    published_count: std.atomic.Value(u32) = .init(0),
    /// Work done by the other threads.
    churns: std.atomic.Value(u32) = .init(0),
    attaches: std.atomic.Value(u32) = .init(0),
    stats_reads: std.atomic.Value(u32) = .init(0),

    fn failed(s: *Shared, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("thread failure: " ++ fmt ++ " ({s})\n", args ++ .{ramus.lastMessage()});
        _ = s.failures.fetchAdd(1, .monotonic);
    }

    fn running(s: *Shared) bool {
        return s.writers_left.load(.acquire) > 0 and s.failures.load(.monotonic) == 0;
    }

    /// A reference to a random published snapshot, or null.
    fn takePublished(s: *Shared, rnd: std.Random) ?*ramus.Snapshot {
        lock(&s.mutex);
        defer unlock(&s.mutex);
        const i = rnd.uintLessThan(usize, n_writers);
        const snap = s.published[i] orelse return null;
        snap.retain();
        return snap;
    }

    fn publish(s: *Shared, i: usize, snap: *ramus.Snapshot) void {
        lock(&s.mutex);
        const old = s.published[i];
        s.published[i] = snap;
        unlock(&s.mutex);
        if (old) |o| o.release();
        _ = s.published_count.fetchAdd(1, .monotonic);
    }
};

fn writer(s: *Shared, i: usize, oracle: [:0]const u8) void {
    defer _ = s.writers_left.fetchSub(1, .release);
    writerRun(s, i, oracle) catch |e| s.failed("writer {d}: {t}", .{ i, e });
}

fn writerRun(s: *Shared, i: usize, oracle: [:0]const u8) !void {
    const gpa = s.gpa;
    const cfg = s.env.cfg;
    const br = try s.env.root.branch(.{});
    defer br.close() catch |e| s.failed("writer {d}: close {t}", .{ i, e });
    const conn = try br.open(.{ .cache_size = cfg.cache_size });
    defer sql.close(conn);
    const oconn = try sql.open(oracle, c.SQLITE_OPEN_READWRITE, "unix");
    defer sql.close(oconn);
    try dt.setPragmas(oconn, cfg.cache_size);
    var script = try sqlgen.generate(gpa, 0x7_000 + i, s.ops, cfg.page_size);
    defer script.deinit();
    for (script.stmts, 0..) |text, k| {
        if (try dt.compareOne(gpa, text, oconn, conn)) |m| {
            defer gpa.free(m);
            s.failed("writer {d}, statement {d} \"{s}\": {s}", .{ i, k, text[0..@min(text.len, 120)], m });
            return;
        }
        if (k % 25 == 24) {
            if (try dt.compareState(gpa, oconn, conn)) |m| {
                defer gpa.free(m);
                s.failed("writer {d}, state after statement {d}: {s}", .{ i, k, m });
                return;
            }
            if (c.sqlite3_txn_state(conn, "main") != c.SQLITE_TXN_WRITE) s.publish(i, try br.snapshot());
        }
    }
    if (c.sqlite3_get_autocommit(conn) == 0 or c.sqlite3_get_autocommit(oconn) == 0) {
        if (try dt.compareOne(gpa, "ROLLBACK", oconn, conn)) |m| {
            defer gpa.free(m);
            s.failed("writer {d}: final ROLLBACK: {s}", .{ i, m });
            return;
        }
    }
    if (try dt.compareState(gpa, oconn, conn)) |m| {
        defer gpa.free(m);
        s.failed("writer {d}, end state: {s}", .{ i, m });
    }
}

/// Forks and releases snapshots and branches; opens read-only connections.
fn churner(s: *Shared, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    while (s.running()) {
        churnOnce(s, rnd) catch |e| return s.failed("churner: {t}", .{e});
        _ = s.churns.fetchAdd(1, .monotonic);
    }
}

fn churnOnce(s: *Shared, rnd: std.Random) !void {
    const gpa = s.gpa;
    const own = try s.env.db.snapshot();
    defer own.release();
    const target = s.takePublished(rnd) orelse blk: {
        s.env.root.retain();
        break :blk s.env.root;
    };
    defer target.release();
    switch (rnd.uintLessThan(u8, 3)) {
        0 => {
            const conn = try target.open();
            defer sql.close(conn);
            const ok = try sql.scalar(gpa, conn, "PRAGMA quick_check");
            defer gpa.free(ok);
            if (!std.mem.eql(u8, ok, "ok")) return error.QuickCheck;
        },
        1 => {
            // A branch of a published snapshot, with its own connection and
            // a write that nobody else sees.
            const br = try target.branch(.{});
            defer br.close() catch |e| s.failed("churner: branch close {t}", .{e});
            const conn = try br.open(.{ .cache_size = 20 });
            defer sql.close(conn);
            try sql.exec(conn, "CREATE TABLE IF NOT EXISTS churn(x); INSERT INTO churn VALUES (1)");
            const child = try br.fork(.{});
            child.close() catch |e| s.failed("churner: child close {t}", .{e});
        },
        else => {
            const conn = try own.open();
            sql.close(conn);
        },
    }
}

/// ATTACHes snapshots by name into an in-memory connection and DETACHes them.
fn attacher(s: *Shared, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const mem = sql.open(":memory:", c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, "unix") catch |e| return s.failed("attacher: open {t}", .{e});
    defer sql.close(mem);
    while (s.running()) {
        attachOnce(s, rnd, mem) catch |e| return s.failed("attacher: {t}", .{e});
        _ = s.attaches.fetchAdd(1, .monotonic);
    }
}

fn attachOnce(s: *Shared, rnd: std.Random, mem: *c.sqlite3) !void {
    const gpa = s.gpa;
    const snap = s.takePublished(rnd) orelse blk: {
        s.env.root.retain();
        break :blk s.env.root;
    };
    var buf: [128]u8 = undefined;
    const uri = try snap.uri(&buf);
    var stmt: [256]u8 = undefined;
    try sql.exec(mem, try std.fmt.bufPrintSentinel(&stmt, "ATTACH '{s}' AS s", .{uri}, 0));
    // The connection holds its own reference: the snapshot stays readable
    // after the caller's reference is gone (maybe its last one).
    snap.release();
    const n = try sql.scalar(gpa, mem, "SELECT count(*) FROM s.t2");
    gpa.free(n);
    try sql.exec(mem, "DETACH s");
}

fn statsReader(s: *Shared) void {
    while (s.running()) {
        const st = s.env.db.stats();
        var out: capi.Stats = undefined;
        if (capi.ramus_db_stats(s.env.db, &out) != 0) return s.failed("ramus_db_stats", .{});
        if (st.live_snapshots == 0) return s.failed("stats: no live snapshot while the root is alive", .{});
        _ = s.stats_reads.fetchAdd(1, .monotonic);
        _ = c.sqlite3_sleep(1);
    }
}

test "threads: 8 writers on forks of one snapshot match their oracles while others fork, open, attach and read stats" {
    const gpa = testing.allocator;
    var env = try dt.Env.initWith(gpa, .{ .page_size = 4096, .auto_vacuum = .incremental, .cache_size = 50 }, dbAllocator());
    defer env.deinit();
    var oracles: [n_writers][:0]u8 = undefined;
    for (&oracles, 0..) |*o, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "w{d}.db", .{i});
        try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = env.base_bytes });
        o.* = try env.tmp.file(gpa, name);
    }
    defer for (oracles) |o| gpa.free(o);

    const names_before = registry.count();
    var shared: Shared = .{
        .gpa = gpa,
        .env = &env,
        .ops = if (test_options.tsan) 120 else if (test_options.long) 800 else 200,
    };
    var threads: [n_writers + 5]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    for (0..n_writers) |i| {
        threads[started] = try std.Thread.spawn(.{}, writer, .{ &shared, i, oracles[i] });
        started += 1;
    }
    for (0..2) |i| {
        threads[started] = try std.Thread.spawn(.{}, churner, .{ &shared, 100 + i });
        started += 1;
    }
    for (0..2) |i| {
        threads[started] = try std.Thread.spawn(.{}, attacher, .{ &shared, 200 + i });
        started += 1;
    }
    threads[started] = try std.Thread.spawn(.{}, statsReader, .{&shared});
    started += 1;
    for (threads[0..started]) |t| t.join();
    started = 0;
    for (&shared.published) |*p| if (p.*) |snap| {
        snap.release();
        p.* = null;
    };
    try testing.expectEqual(@as(u32, 0), shared.failures.load(.monotonic));
    const st = env.db.stats();
    try testing.expectEqual(@as(usize, 1), st.live_snapshots); // the root
    try testing.expectEqual(@as(usize, 0), st.live_branches);
    try testing.expectEqual(names_before, registry.count());
    std.debug.print("threads: {d} writers x {d} statements, {d} snapshots published; concurrently {d} churn rounds, {d} attach/detach, {d} stats reads\n", .{
        n_writers, shared.ops, shared.published_count.load(.monotonic), shared.churns.load(.monotonic), shared.attaches.load(.monotonic), shared.stats_reads.load(.monotonic),
    });
}

// --- per-thread error messages ----------------------------------------------------------

/// A spin barrier for two threads, reusable round after round.
const Barrier = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn wait(b: *Barrier, round: u32) void {
        _ = b.count.fetchAdd(1, .acq_rel);
        while (b.count.load(.acquire) < 2 * (round + 1)) std.atomic.spinLoopHint();
    }
};

const ErrCtx = struct {
    snap: *ramus.Snapshot,
    barrier: Barrier = .{},
    rounds: u32,
    mismatches: std.atomic.Value(u32) = .init(0),
};

fn errThread(ctx: *ErrCtx, which: u8) void {
    var round: u32 = 0;
    while (round < ctx.rounds) : (round += 2) {
        // Both threads fail at once, differently ...
        var small: [4]u8 = undefined;
        var out: ?*ramus.Db = null;
        const rc = if (which == 0)
            capi.ramus_snapshot_name(ctx.snap, &small, small.len)
        else
            capi.ramus_db_open("/nonexistent-ramus-dir/x.db", null, &out);
        ctx.barrier.wait(round);
        // ... and each reads its own message after the other has failed.
        const msg = std.mem.span(capi.ramus_errmsg());
        const ok = if (which == 0)
            rc == @backingInt(ramus.Code.misuse) and std.mem.indexOf(u8, msg, "too small") != null
        else
            rc == @backingInt(ramus.Code.ioerr) and std.mem.indexOf(u8, msg, "nonexistent-ramus-dir") != null;
        if (!ok) _ = ctx.mismatches.fetchAdd(1, .monotonic);
        ctx.barrier.wait(round + 1);
    }
}

test "threads: ramus_errmsg is per thread" {
    const gpa = testing.allocator;
    var env = try dt.Env.initWith(gpa, .{ .page_size = 1024, .auto_vacuum = .none, .cache_size = 10 }, dbAllocator());
    defer env.deinit();
    var ctx: ErrCtx = .{ .snap = env.root, .rounds = if (test_options.tsan) 200 else 2000 };
    const a = try std.Thread.spawn(.{}, errThread, .{ &ctx, 0 });
    const b = try std.Thread.spawn(.{}, errThread, .{ &ctx, 1 });
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, 0), ctx.mismatches.load(.monotonic));
}

// --- db close racing with the last release ---------------------------------------------------

const Last = enum { snapshot, branch, connection };

const CloseRace = struct {
    go: std.atomic.Value(bool) = .init(false),
    snap: *ramus.Snapshot,
    br: *ramus.Branch,
    conn: *c.sqlite3,
    last: Last,
};

fn releaser(r: *CloseRace) void {
    while (!r.go.load(.acquire)) std.atomic.spinLoopHint();
    // Release everything; `last` decides which handle goes last.
    switch (r.last) {
        .snapshot => {
            sql.close(r.conn);
            r.br.close() catch unreachable;
            r.snap.release();
        },
        .branch => {
            sql.close(r.conn);
            r.snap.release();
            r.br.close() catch unreachable;
        },
        .connection => {
            // The read-only connection holds the snapshot's last reference.
            r.br.close() catch unreachable;
            r.snap.release();
            sql.close(r.conn);
        },
    }
}

test "threads: ramus_db_close racing with the release of the last handle gives OK or RAMUS_BUSY" {
    const gpa = testing.allocator;
    var tmp = try fixtures.Tmp.init(gpa);
    defer tmp.deinit(gpa);
    const path = try tmp.file(gpa, "base.db");
    defer gpa.free(path);
    try fixtures.create(gpa, path, .{ .page_size = 1024, .seed = 3, .t1_rows = 50, .t2_rows = 20, .deletes = 5 });

    const rounds: usize = if (test_options.tsan) 60 else if (test_options.long) 3000 else 300;
    var busy: usize = 0;
    for (0..rounds) |round| {
        const db = try ramus.Db.open(path, .{ .allocator = dbAllocator() });
        const snap = try db.snapshot();
        const br = try snap.branch(.{});
        {
            // The branch writes, so its close frees pages.
            const bconn = try br.open(.{});
            defer sql.close(bconn);
            try sql.exec(bconn, "UPDATE t1 SET a = 1");
        }
        const conn = try snap.open();
        var race: CloseRace = .{ .snap = snap, .br = br, .conn = conn, .last = @enumFromInt(round % 3) };
        const t = try std.Thread.spawn(.{}, releaser, .{&race});
        race.go.store(true, .release);
        var closed = false;
        while (!closed) {
            switch (capi.ramus_db_close(db)) {
                0 => closed = true,
                @backingInt(ramus.Code.busy) => busy += 1,
                else => |rc| {
                    t.join();
                    std.debug.print("ramus_db_close gave {d} ({s})\n", .{ rc, capi.ramus_errmsg() });
                    return error.TestUnexpectedResult;
                },
            }
        }
        t.join();
    }
    std.debug.print("threads: {d} close races ({d} RAMUS_BUSY answers before the close)\n", .{ rounds, busy });
}
