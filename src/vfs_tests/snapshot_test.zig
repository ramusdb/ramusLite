//! Test 7 (read-only snapshots), plus handle lifetimes:
//! * writes through a snapshot connection fail with SQLITE_READONLY;
//! * connections and ATTACHes hold their own snapshot reference;
//! * ATTACH by the snapshot's URI works read-only; a branch cannot be attached;
//! * a second writable open, closing a branch with an open connection and
//!   closing a db with live handles are refused (`Busy`);
//! * `threads:` many threads open connections on one snapshot and read it at
//!   once, with identical results, while other threads fork branches, take
//!   snapshots and release them (registry stress). Also in `test-tsan`.

const std = @import("std");
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const registry = @import("../registry.zig");
const sql = @import("sql.zig");
const fixtures = @import("fixtures.zig");
const test_options = @import("test_options");

const Fixture = struct {
    tmp: fixtures.Tmp,
    path: [:0]u8,
    db: *ramus.Db,

    fn init(gpa: std.mem.Allocator, db_allocator: std.mem.Allocator, page_size: u32) !Fixture {
        var tmp = try fixtures.Tmp.init(gpa);
        errdefer tmp.deinit(gpa);
        const path = try tmp.file(gpa, "base.db");
        errdefer gpa.free(path);
        try fixtures.create(gpa, path, .{ .page_size = page_size, .seed = 42 });
        const db = try ramus.Db.open(path, .{ .allocator = db_allocator });
        return .{ .tmp = tmp, .path = path, .db = db };
    }

    fn deinit(f: *Fixture, gpa: std.mem.Allocator) void {
        f.db.close() catch |e| std.debug.panic("db close: {t} ({s})", .{ e, ramus.lastMessage() });
        gpa.free(f.path);
        f.tmp.deinit(gpa);
    }
};

test "snapshot: writes through a snapshot connection fail with SQLITE_READONLY" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, gpa, 4096);
    defer fx.deinit(gpa);
    const snap = try fx.db.snapshot();
    defer snap.release();
    const conn = try snap.open();
    defer sql.close(conn);
    for ([_][:0]const u8{
        "INSERT INTO t1(a) VALUES (1)",
        "UPDATE t2 SET v = v + 1",
        "DELETE FROM t1",
        "CREATE TABLE z(x)",
    }) |stmt| {
        try testing.expectEqual(c.SQLITE_READONLY, c.sqlite3_exec(conn, stmt, null, null, null));
    }
    try testing.expectEqual(@as(c_int, 1), c.sqlite3_db_readonly(conn, "main"));
    const n = try sql.scalar(gpa, conn, "SELECT count(*) > 0 FROM t1");
    defer gpa.free(n);
    try testing.expectEqualStrings("1", n);
}

test "snapshot: connections hold their own reference" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, gpa, 1024);
    defer fx.deinit(gpa);
    const names_before = registry.count();
    const snap = try fx.db.snapshot();
    const conn = try snap.open();
    snap.release(); // the caller's reference; the connection keeps its own
    try testing.expectEqual(@as(usize, 1), fx.db.stats().live_snapshots);
    try testing.expectError(error.Busy, fx.db.close());
    const n = try sql.scalar(gpa, conn, "SELECT count(*) FROM t2");
    defer gpa.free(n);
    try testing.expectEqualStrings("300", n);
    sql.close(conn);
    try testing.expectEqual(@as(usize, 0), fx.db.stats().live_snapshots);
    try testing.expectEqual(names_before, registry.count());
}

test "snapshot: ATTACH by URI is read-only; a branch cannot be attached; busy cases" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, gpa, 4096);
    defer fx.deinit(gpa);
    const snap = try fx.db.snapshot();
    defer snap.release();

    var small: [8]u8 = undefined;
    try testing.expectError(error.Misuse, snap.uri(&small));
    var buf: [128]u8 = undefined;
    const uri = try snap.uri(&buf);
    try testing.expect(std.mem.startsWith(u8, uri, "file:/ramus/"));
    try testing.expect(std.mem.endsWith(u8, uri, "?vfs=ramus&mode=ro"));

    const mem = try sql.open(":memory:", c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, "unix");
    defer sql.close(mem);
    var stmt_buf: [256]u8 = undefined;
    try sql.exec(mem, try std.fmt.bufPrintSentinel(&stmt_buf, "ATTACH '{s}' AS s", .{uri}, 0));
    {
        const unix_conn = try sql.open(fx.path, c.SQLITE_OPEN_READONLY, "unix");
        defer sql.close(unix_conn);
        const want = try sql.scalar(gpa, unix_conn, "SELECT sum(a) FROM t1");
        defer gpa.free(want);
        const got = try sql.scalar(gpa, mem, "SELECT sum(a) FROM s.t1");
        defer gpa.free(got);
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqual(c.SQLITE_READONLY, c.sqlite3_exec(mem, "INSERT INTO s.t1(a) VALUES (1)", null, null, null));

    // A branch: not attachable, whether or not its own connection is open.
    const br = try snap.branch(.{});
    defer br.close() catch unreachable;
    const branch_uri = try std.fmt.bufPrintSentinel(&stmt_buf, "ATTACH 'file:{s}?vfs=ramus' AS b", .{br.name}, 0);
    try testing.expect(c.sqlite3_exec(mem, branch_uri, null, null, null) != c.SQLITE_OK);
    const conn = try br.open(.{});
    try testing.expect(c.sqlite3_exec(mem, branch_uri, null, null, null) != c.SQLITE_OK);
    try testing.expectError(error.Busy, br.open(.{}));
    try testing.expectError(error.Busy, br.close());
    try testing.expectError(error.Busy, fx.db.close());
    sql.close(conn);
    try sql.exec(mem, "DETACH s");
}

// --- threads ------------------------------------------------------------------------

const Shared = struct {
    gpa: std.mem.Allocator,
    db: *ramus.Db,
    snap: *ramus.Snapshot,
    queries: []const [:0]const u8,
    expected: u64,
    rounds: usize,
    failures: std.atomic.Value(u32) = .init(0),

    fn failed(s: *Shared, comptime what: []const u8, err: anyerror) void {
        std.debug.print("thread failure in {s}: {t} ({s})\n", .{ what, err, ramus.lastMessage() });
        _ = s.failures.fetchAdd(1, .monotonic);
    }
};

fn reader(s: *Shared) void {
    for (0..s.rounds) |_| {
        const conn = s.snap.open() catch |e| return s.failed("open", e);
        defer sql.close(conn);
        const d = fixtures.digest(s.gpa, conn, s.queries) catch |e| return s.failed("digest", e);
        if (d != s.expected) return s.failed("digest", error.DigestMismatch);
    }
}

fn churner(s: *Shared) void {
    for (0..s.rounds * 4) |i| {
        // A short-lived snapshot of the base, a branch of the shared snapshot
        // with a connection, and a second connection on the shared snapshot.
        const other = s.db.snapshot() catch |e| return s.failed("db.snapshot", e);
        defer other.release();
        const br = s.snap.branch(.{}) catch |e| return s.failed("branch", e);
        defer br.close() catch |e| s.failed("branch.close", e);
        if (i % 2 == 0) {
            const conn = br.open(.{}) catch |e| return s.failed("branch.open", e);
            defer sql.close(conn);
            const n = sql.scalar(s.gpa, conn, "SELECT count(*) FROM t2") catch |e| return s.failed("branch query", e);
            s.gpa.free(n);
        } else {
            const conn = other.open() catch |e| return s.failed("other.open", e);
            sql.close(conn);
        }
    }
}

test "threads: many threads read one snapshot while others fork and release" {
    const gpa = testing.allocator;
    // Under TSan, libc malloc: std.testing.allocator's mutex would add
    // happens-before edges and hide ordering bugs (LIMITATIONS.md L2).
    const db_allocator = if (test_options.tsan) std.heap.c_allocator else gpa;
    var fx = try Fixture.init(gpa, db_allocator, 4096);
    defer fx.deinit(gpa);

    var queries: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (queries.items[fixtures.fixed_queries.len..]) |q| gpa.free(q);
        queries.deinit(gpa);
    }
    try queries.appendSlice(gpa, &fixtures.fixed_queries);
    var prng = std.Random.DefaultPrng.init(77);
    var qbuf: [512]u8 = undefined;
    for (0..20) |_| try queries.append(gpa, try gpa.dupeSentinel(u8, try fixtures.randomQuery(prng.random(), &qbuf), 0));

    const expected = blk: {
        const unix_conn = try sql.open(fx.path, c.SQLITE_OPEN_READONLY, "unix");
        defer sql.close(unix_conn);
        break :blk try fixtures.digest(gpa, unix_conn, queries.items);
    };

    const snap = try fx.db.snapshot();
    var shared: Shared = .{
        .gpa = gpa,
        .db = fx.db,
        .snap = snap,
        .queries = queries.items,
        .expected = expected,
        .rounds = if (test_options.long) 20 else 3,
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = if (i < 6)
            try std.Thread.spawn(.{}, reader, .{&shared})
        else
            try std.Thread.spawn(.{}, churner, .{&shared});
    }
    for (threads) |t| t.join();
    snap.release();
    try testing.expectEqual(@as(u32, 0), shared.failures.load(.monotonic));
    const st = fx.db.stats();
    try testing.expectEqual(@as(usize, 0), st.live_snapshots + st.live_branches);
}
