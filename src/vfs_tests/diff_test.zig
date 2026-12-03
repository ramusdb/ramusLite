//! Test 5: diff.
//!
//! * `diff.pages` (ramus_diff) equals a brute-force comparison of the two
//!   snapshots' flattened files: every page number up to the longer file
//!   that is past the shorter file's end or whose bytes differ. Snapshots
//!   are taken along random SQL runs (auto_vacuum fixtures truncate the
//!   file) and from a branch truncated and regrown directly through the VFS
//!   entry points (holes: pages above base_limit read as zeros). Every pair
//!   is compared, in both directions.
//! * `diff.tables` (ramus_diff_tables) reports every table whose rows differ
//!   between the two snapshots (the oracle: `SELECT *` on read-only
//!   connections to both); tables reported although their rows are equal
//!   are allowed (pages moved by the freelist or VACUUM), counted and
//!   printed.
//! * The row-diff recipe: ATTACH both snapshots read-only into one
//!   connection and `EXCEPT` both ways; the rows equal the same queries on
//!   unix copies (the oracle).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const sql = @import("sql.zig");
const sqlgen = @import("sqlgen.zig");
const dt = @import("differential_test.zig");
const test_options = @import("test_options");

/// Snapshots of one db, each with its flattened bytes.
const Shots = struct {
    gpa: Allocator,
    env: *dt.Env,
    list: std.ArrayList(*ramus.Snapshot) = .empty,
    files: std.ArrayList([]u8) = .empty,

    fn add(s: *Shots, snap: *ramus.Snapshot) !void {
        errdefer snap.release();
        try snap.flatten(s.env.flat);
        const bytes = try s.env.tmp.dir.dir.readFileAlloc(testing.io, "flat.db", s.gpa, .unlimited);
        errdefer s.gpa.free(bytes);
        try s.files.append(s.gpa, bytes);
        errdefer _ = s.files.pop();
        try s.list.append(s.gpa, snap);
    }

    fn deinit(s: *Shots) void {
        for (s.list.items) |x| x.release();
        for (s.files.items) |f| s.gpa.free(f);
        s.list.deinit(s.gpa);
        s.files.deinit(s.gpa);
    }
};

fn bruteForce(gpa: Allocator, a: []const u8, b: []const u8, ps: usize) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    const pages = @max(a.len, b.len) / ps;
    const common = @min(a.len, b.len) / ps;
    for (0..pages) |k| {
        if (k >= common or !std.mem.eql(u8, a[k * ps ..][0..ps], b[k * ps ..][0..ps]))
            try out.append(gpa, @intCast(k + 1));
    }
    return out.toOwnedSlice(gpa);
}

const Collect = struct {
    gpa: Allocator,
    list: std.ArrayList(u32) = .empty,
    failed: bool = false,
    fn on(self: *Collect, pgno: u32) void {
        self.list.append(self.gpa, pgno) catch {
            self.failed = true;
        };
    }
};

fn diffPages(gpa: Allocator, a: *ramus.Snapshot, b: *ramus.Snapshot) !struct { pages: []u32, bounds: ramus.diff.Bounds } {
    var col: Collect = .{ .gpa = gpa };
    errdefer col.list.deinit(gpa);
    const bounds = try ramus.diff.pages(a, b, &col, Collect.on);
    if (col.failed) return error.OutOfMemory;
    return .{ .pages = try col.list.toOwnedSlice(gpa), .bounds = bounds };
}

fn checkAllPairs(gpa: Allocator, shots: *Shots, ps: usize) !usize {
    var compared: usize = 0;
    for (shots.list.items, shots.files.items, 0..) |a, fa, i| {
        for (shots.list.items, shots.files.items, 0..) |b, fb, j| {
            const want = try bruteForce(gpa, fa, fb, ps);
            defer gpa.free(want);
            const got = try diffPages(gpa, a, b);
            defer gpa.free(got.pages);
            try testing.expectEqual(fa.len / ps, got.bounds.a.page_count);
            try testing.expectEqual(fb.len / ps, got.bounds.b.page_count);
            testing.expectEqualSlices(u32, want, got.pages) catch |e| {
                std.debug.print("diff of snapshots {d} and {d}: {d} pages expected, {d} reported\n", .{ i, j, want.len, got.pages.len });
                return e;
            };
            compared += 1;
        }
    }
    return compared;
}

/// Snapshots taken along a random SQL run on one branch (between write
/// transactions), plus the root.
fn sqlShots(gpa: Allocator, env: *dt.Env, seed: u64, ops: usize, every: usize, shots: *Shots) !void {
    env.root.retain();
    try shots.add(env.root);
    const br = try env.root.branch(.{});
    defer br.close() catch unreachable;
    const conn = try br.open(.{ .cache_size = env.cfg.cache_size });
    defer sql.close(conn);
    var script = try sqlgen.generate(gpa, seed ^ 0xd1ff, ops, env.cfg.page_size);
    defer script.deinit();
    for (script.stmts, 0..) |text, i| {
        var o = try dt.execute(gpa, conn, text);
        o.deinit(gpa);
        if ((i + 1) % every == 0 and c.sqlite3_txn_state(conn, "main") != c.SQLITE_TXN_WRITE)
            try shots.add(try br.snapshot());
    }
    if (c.sqlite3_get_autocommit(conn) == 0) try sql.exec(conn, "ROLLBACK");
    try shots.add(try br.snapshot());
}

test "diff: ramus_diff equals a brute-force comparison of the flattened files (SQL runs, auto_vacuum truncation)" {
    const gpa = testing.allocator;
    const seeds: u64 = if (test_options.long) 15 else 6;
    const ops: usize = if (test_options.long) 1200 else 240;
    var pairs: usize = 0;
    for (0..seeds) |seed| {
        var cfg = dt.configFor(seed);
        if (!test_options.long and cfg.page_size > 4096) cfg.page_size = 1024;
        var env = try dt.Env.init(gpa, cfg);
        defer env.deinit();
        var shots: Shots = .{ .gpa = gpa, .env = &env };
        defer shots.deinit();
        try sqlShots(gpa, &env, seed, ops, ops / 5, &shots);
        pairs += try checkAllPairs(gpa, &shots, cfg.page_size);
    }
    if (test_options.long) std.debug.print("diff pages: {d} snapshot pairs equal to the brute-force comparison\n", .{pairs});
}

test "diff: ramus_diff with holes and truncation through the VFS entry points" {
    const gpa = testing.allocator;
    const ps = 1024;
    var env = try dt.Env.init(gpa, .{ .page_size = ps, .auto_vacuum = .none, .cache_size = -2000 });
    defer env.deinit();
    var shots: Shots = .{ .gpa = gpa, .env = &env };
    defer shots.deinit();
    env.root.retain();
    try shots.add(env.root);
    const base_pages: u32 = @intCast(env.base_bytes.len / ps);

    var page: [ps]u8 = undefined;
    const br = try env.root.branch(.{});
    defer br.close() catch unreachable;
    // Same bytes as the base: held by the branch, but no difference.
    @memcpy(&page, env.base_bytes[2 * ps ..][0..ps]);
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsWrite(3, &page));
    // A different page.
    @memset(&page, 0x5a);
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsWrite(5, &page));
    try shots.add(try br.snapshot());
    // Shrink to half, then grow past the old end: pages in between are holes
    // (zeros), one page written beyond them.
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsTruncate(base_pages / 2));
    try shots.add(try br.snapshot());
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsTruncate(base_pages + 7));
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsWrite(base_pages + 3, &page));
    try shots.add(try br.snapshot());
    // A hole page written with zeros: equal to the hole.
    @memset(&page, 0);
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), br.vfsWrite(base_pages / 2 + 2, &page));
    // A base page that happens to be all zeros stays equal to a hole? Only by
    // content: covered by the brute force.
    try shots.add(try br.snapshot());
    // A fork of the truncated branch, shrunk further.
    const other = try br.fork(.{});
    defer other.close() catch unreachable;
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), other.vfsTruncate(3));
    try shots.add(try other.snapshot());
    _ = try checkAllPairs(gpa, &shots, ps);

    // Snapshots of two databases cannot be compared.
    const db2 = try ramus.Db.open(env.base, .{});
    defer db2.close() catch unreachable;
    const s2 = try db2.snapshot();
    defer s2.release();
    var col: Collect = .{ .gpa = gpa };
    defer col.list.deinit(gpa);
    try testing.expectError(error.Misuse, ramus.diff.pages(env.root, s2, &col, Collect.on));
}

// --- diff_tables ---------------------------------------------------------------------------

const Reported = struct {
    gpa: Allocator,
    names: std.ArrayList([]u8) = .empty,
    kinds: std.ArrayList([]u8) = .empty,
    failed: bool = false,

    fn on(r: *Reported, name: [:0]const u8, kind: [:0]const u8, pages: u32) void {
        _ = pages;
        const n = r.gpa.dupe(u8, name) catch return r.fail();
        r.names.append(r.gpa, n) catch return r.fail();
        const k = r.gpa.dupe(u8, kind) catch return r.fail();
        r.kinds.append(r.gpa, k) catch return r.fail();
    }
    fn fail(r: *Reported) void {
        r.failed = true;
    }
    fn has(r: *const Reported, name: []const u8) bool {
        for (r.names.items, r.kinds.items) |n, k| {
            if (std.mem.eql(u8, n, name) and (std.mem.eql(u8, k, "table") or std.mem.eql(u8, k, "overflow"))) return true;
        }
        return false;
    }
    fn deinit(r: *Reported) void {
        for (r.names.items) |n| r.gpa.free(n);
        for (r.kinds.items) |k| r.gpa.free(k);
        r.names.deinit(r.gpa);
        r.kinds.deinit(r.gpa);
    }
};

/// The rows of `name` on `conn` (encoded), or null if there is no such table.
fn tableRows(gpa: Allocator, conn: *c.sqlite3, name: []const u8) !?[]u8 {
    const q = try std.fmt.allocPrintSentinel(gpa, "SELECT * FROM \"{s}\"", .{name}, 0);
    defer gpa.free(q);
    var o = try dt.execute(gpa, conn, q);
    defer o.deinit(gpa);
    if (o.rc != c.SQLITE_OK) return null;
    return try o.rows.toOwnedSlice(gpa);
}

fn tableNames(gpa: Allocator, conn: *c.sqlite3, into: *std.StringArrayHashMapUnmanaged(void)) !void {
    const names = try sql.rows(gpa, conn, "SELECT name FROM sqlite_schema WHERE type = 'table' UNION SELECT 'sqlite_schema'");
    defer sql.freeRows(gpa, names);
    for (names) |n| {
        if (into.contains(n)) continue;
        try into.put(gpa, try gpa.dupe(u8, n), {});
    }
}

const TablesResult = struct { changed: usize = 0, extra: usize = 0 };

fn checkTables(gpa: Allocator, a: *ramus.Snapshot, b: *ramus.Snapshot) !TablesResult {
    var rep: Reported = .{ .gpa = gpa };
    defer rep.deinit();
    try ramus.diff.tables(a, b, &rep, Reported.on);
    if (rep.failed) return error.OutOfMemory;

    const ca = try a.open();
    defer sql.close(ca);
    const cb = try b.open();
    defer sql.close(cb);
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer {
        for (names.keys()) |k| gpa.free(k);
        names.deinit(gpa);
    }
    try tableNames(gpa, ca, &names);
    try tableNames(gpa, cb, &names);

    var r: TablesResult = .{};
    for (names.keys()) |name| {
        const ra = try tableRows(gpa, ca, name);
        defer if (ra) |x| gpa.free(x);
        const rb = try tableRows(gpa, cb, name);
        defer if (rb) |x| gpa.free(x);
        const same = if (ra != null and rb != null) std.mem.eql(u8, ra.?, rb.?) else ra == null and rb == null;
        if (!same) {
            r.changed += 1;
            if (!rep.has(name)) {
                std.debug.print("diff_tables: table {s} changed but was not reported; reported:", .{name});
                for (rep.names.items, rep.kinds.items) |n, k| std.debug.print(" {s}({s})", .{ n, k });
                std.debug.print("\n", .{});
                return error.TestUnexpectedResult;
            }
        } else if (rep.has(name)) {
            r.extra += 1;
        }
    }
    return r;
}

test "diff: diff_tables reports every table whose rows changed" {
    const gpa = testing.allocator;
    const seeds: u64 = if (test_options.long) 15 else 5;
    const ops: usize = if (test_options.long) 1200 else 240;
    var total: TablesResult = .{};
    var pairs: usize = 0;
    for (0..seeds) |seed| {
        var cfg = dt.configFor(seed + 100);
        if (!test_options.long and cfg.page_size > 4096) cfg.page_size = 4096;
        var env = try dt.Env.init(gpa, cfg);
        defer env.deinit();
        var shots: Shots = .{ .gpa = gpa, .env = &env };
        defer shots.deinit();
        try sqlShots(gpa, &env, seed + 100, ops, ops / 4, &shots);
        for (shots.list.items, 0..) |a, i| {
            for (shots.list.items[i + 1 ..]) |b| {
                const r = try checkTables(gpa, a, b);
                total.changed += r.changed;
                total.extra += r.extra;
                pairs += 1;
            }
        }
    }
    std.debug.print("diff_tables: {d} snapshot pairs, {d} changed tables all reported, {d} extra reports (rows equal, pages differ)\n", .{ pairs, total.changed, total.extra });
}

// --- the row-diff recipe --------------------------------------------------------------------

/// The recipe from the docs: one connection, both snapshots attached read-only.
fn rowDiff(gpa: Allocator, conn: *c.sqlite3, table: []const u8) ![2][]u8 {
    var out: [2][]u8 = undefined;
    const queries = [_][]const u8{
        "SELECT * FROM a.{s} EXCEPT SELECT * FROM b.{s} ORDER BY 1", // rows only in a (deleted or old versions)
        "SELECT * FROM b.{s} EXCEPT SELECT * FROM a.{s} ORDER BY 1", // rows only in b (inserted or new versions)
    };
    inline for (queries, 0..) |fmt, k| {
        const q = try std.fmt.allocPrintSentinel(gpa, fmt, .{ table, table }, 0);
        defer gpa.free(q);
        var o = try dt.execute(gpa, conn, q);
        defer o.deinit(gpa);
        if (o.rc != c.SQLITE_OK) {
            std.debug.print("{s}: {s}\n", .{ q, o.msg });
            return error.TestUnexpectedResult;
        }
        out[k] = try o.rows.toOwnedSlice(gpa);
    }
    return out;
}

fn attach(gpa: Allocator, conn: *c.sqlite3, uri: []const u8, as: []const u8) !void {
    const q = try std.fmt.allocPrintSentinel(gpa, "ATTACH '{s}' AS {s}", .{ uri, as }, 0);
    defer gpa.free(q);
    try sql.exec(conn, q);
}

test "diff: the row-diff recipe (ATTACH both snapshots, EXCEPT both ways) matches the oracle" {
    const gpa = testing.allocator;
    var env = try dt.Env.init(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = -2000 });
    defer env.deinit();
    try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "oracle.db", .data = env.base_bytes });
    try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "before.db", .data = env.base_bytes });
    const before_path = try env.tmp.file(gpa, "before.db");
    defer gpa.free(before_path);

    const br = try env.root.branch(.{});
    defer br.close() catch unreachable;
    {
        const conn = try br.open(.{});
        defer sql.close(conn);
        const oconn = try sql.open(env.oracle, c.SQLITE_OPEN_READWRITE, "unix");
        defer sql.close(oconn);
        const edits = [_][:0]const u8{
            "UPDATE t1 SET b = 'edited ' || id WHERE id % 11 = 0",
            "DELETE FROM t1 WHERE id % 13 = 0",
            "INSERT INTO t1(a, b, c) VALUES (1, 'new one', x'0102'), (2, 'new two', zeroblob(5000))",
            "UPDATE t2 SET v = v + 100000 WHERE v % 7 = 0",
            "DELETE FROM t2 WHERE v % 5 = 0",
            "INSERT INTO t2(k, v, w) VALUES ('zz-new', -1, NULL)",
        };
        for (edits) |e| {
            try sql.exec(conn, e);
            try sql.exec(oconn, e);
        }
    }
    const after = try br.snapshot();
    defer after.release();

    // ramus: an in-memory connection with both snapshots attached by URI.
    const conn = try sql.open(":memory:", c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, null);
    defer sql.close(conn);
    var buf_a: [256]u8 = undefined;
    var buf_b: [256]u8 = undefined;
    try attach(gpa, conn, try env.root.uri(&buf_a), "a");
    try attach(gpa, conn, try after.uri(&buf_b), "b");
    // The oracle: the same recipe on unix copies.
    const oconn = try sql.open(":memory:", c.SQLITE_OPEN_READWRITE, null);
    defer sql.close(oconn);
    try attach(gpa, oconn, before_path, "a");
    try attach(gpa, oconn, env.oracle, "b");

    for ([_][]const u8{ "t1", "t2" }) |table| {
        const got = try rowDiff(gpa, conn, table);
        defer for (got) |x| gpa.free(x);
        const want = try rowDiff(gpa, oconn, table);
        defer for (want) |x| gpa.free(x);
        try testing.expect(want[0].len > 0 and want[1].len > 0);
        try testing.expectEqualStrings(want[0], got[0]);
        try testing.expectEqualStrings(want[1], got[1]);
    }
}
