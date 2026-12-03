//! Test fixtures: databases built with the stock `unix` VFS in a temporary or
//! cache directory (never a BIRD original), and the query sets the read tests
//! compare. Content is a pure function of the seed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const sql = @import("sql.zig");

/// A temporary directory with its absolute path, for SQLite file names.
pub const Tmp = struct {
    dir: testing.TmpDir,
    path: [:0]u8,

    pub fn init(gpa: Allocator) !Tmp {
        var dir = testing.tmpDir(.{});
        errdefer dir.cleanup();
        const path = try dir.dir.realPathFileAlloc(testing.io, ".", gpa);
        return .{ .dir = dir, .path = path };
    }

    pub fn deinit(t: *Tmp, gpa: Allocator) void {
        gpa.free(t.path);
        t.dir.cleanup();
    }

    /// `<tmp>/<file>`, owned by the caller.
    pub fn file(t: *const Tmp, gpa: Allocator, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ t.path, name }, 0);
    }
};

pub const schema =
    \\CREATE TABLE t1(id INTEGER PRIMARY KEY, a INTEGER, b TEXT, c BLOB, d REAL);
    \\CREATE INDEX t1_a ON t1(a);
    \\CREATE INDEX t1_b ON t1(b);
    \\CREATE TABLE t2(k TEXT PRIMARY KEY, v INTEGER, w BLOB) WITHOUT ROWID;
    \\CREATE UNIQUE INDEX t2_v ON t2(v);
;

pub const Spec = struct {
    page_size: u32,
    seed: u64,
    t1_rows: u32 = 600,
    t2_rows: u32 = 300,
    /// Rows deleted at the end, so the file has free pages.
    deletes: u32 = 60,
    auto_vacuum: AutoVacuum = .none,
};

pub const AutoVacuum = enum { none, full, incremental };

/// Creates `path` (must not exist) with `spec`, through the `unix` VFS.
pub fn create(gpa: Allocator, path: [:0]const u8, spec: Spec) !void {
    const db = try sql.open(path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, "unix");
    defer sql.close(db);
    var buf: [64]u8 = undefined;
    try sql.exec(db, try std.fmt.bufPrintSentinel(&buf, "PRAGMA page_size={d}", .{spec.page_size}, 0));
    try sql.exec(db, "PRAGMA journal_mode=DELETE");
    try sql.exec(db, switch (spec.auto_vacuum) {
        .none => "PRAGMA auto_vacuum=NONE",
        .full => "PRAGMA auto_vacuum=FULL",
        .incremental => "PRAGMA auto_vacuum=INCREMENTAL",
    });
    try sql.exec(db, "BEGIN");
    try sql.exec(db, schema);

    var prng = std.Random.DefaultPrng.init(spec.seed);
    const rnd = prng.random();
    const scratch = try gpa.alloc(u8, 3 * spec.page_size + 1000);
    defer gpa.free(scratch);

    {
        const st = try prepare(db, "INSERT INTO t1(id, a, b, c, d) VALUES (?, ?, ?, ?, ?)");
        defer _ = c.sqlite3_finalize(st);
        for (0..spec.t1_rows) |i| {
            _ = c.sqlite3_bind_int64(st, 1, @intCast(i * 3 + 1));
            if (rnd.uintLessThan(u8, 10) == 0) _ = c.sqlite3_bind_null(st, 2) else _ = c.sqlite3_bind_int64(st, 2, rnd.uintLessThan(u32, 1000));
            const text = randomText(rnd, scratch, spec.page_size);
            _ = c.sqlite3_bind_text(st, 3, text.ptr, @intCast(text.len), null);
            if (rnd.uintLessThan(u8, 8) == 0) {
                _ = c.sqlite3_bind_null(st, 4);
            } else {
                const blob = randomBlob(rnd, scratch[text.len..], spec.page_size);
                _ = c.sqlite3_bind_blob(st, 4, blob.ptr, @intCast(blob.len), null);
            }
            _ = c.sqlite3_bind_double(st, 5, @as(f64, @floatFromInt(rnd.int(u16))) / 7.0);
            try stepDone(db, st);
        }
    }
    {
        const st = try prepare(db, "INSERT INTO t2(k, v, w) VALUES (?, ?, ?)");
        defer _ = c.sqlite3_finalize(st);
        for (0..spec.t2_rows) |i| {
            var kbuf: [32]u8 = undefined;
            const k = try std.fmt.bufPrint(&kbuf, "k{x}-{d}", .{ rnd.int(u32), i });
            _ = c.sqlite3_bind_text(st, 1, k.ptr, @intCast(k.len), null);
            _ = c.sqlite3_bind_int64(st, 2, @intCast(i * 7));
            const blob = randomBlob(rnd, scratch, spec.page_size);
            _ = c.sqlite3_bind_blob(st, 3, blob.ptr, @intCast(blob.len), null);
            try stepDone(db, st);
        }
    }
    {
        const st = try prepare(db, "DELETE FROM t1 WHERE id = ?");
        defer _ = c.sqlite3_finalize(st);
        for (0..spec.deletes) |_| {
            _ = c.sqlite3_bind_int64(st, 1, @intCast(rnd.uintLessThan(u32, spec.t1_rows) * 3 + 1));
            try stepDone(db, st);
        }
    }
    try sql.exec(db, "COMMIT");
}

/// Mostly short strings; one in ten spans one to three pages (overflow chains).
fn randomText(rnd: std.Random, scratch: []u8, page_size: u32) []u8 {
    const len = if (rnd.uintLessThan(u8, 10) == 0)
        rnd.intRangeAtMost(usize, page_size / 2, @min(scratch.len / 2, 3 * page_size))
    else
        rnd.uintLessThan(usize, 120);
    const out = scratch[0..len];
    for (out) |*ch| ch.* = 'a' + rnd.uintLessThan(u8, 26);
    return out;
}

fn randomBlob(rnd: std.Random, scratch: []u8, page_size: u32) []u8 {
    const len = if (rnd.uintLessThan(u8, 8) == 0)
        rnd.intRangeAtMost(usize, page_size / 2, @min(scratch.len, 2 * page_size))
    else
        rnd.uintLessThan(usize, 64);
    const out = scratch[0..len];
    rnd.bytes(out);
    return out;
}

pub fn prepare(db: *c.sqlite3, text: [:0]const u8) !*c.sqlite3_stmt {
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, text, -1, &st, null) != c.SQLITE_OK) {
        std.debug.print("prepare \"{s}\": {s}\n", .{ text, c.sqlite3_errmsg(db) });
        return error.Sqlite;
    }
    return st.?;
}

fn stepDone(db: *c.sqlite3, st: *c.sqlite3_stmt) !void {
    if (c.sqlite3_step(st) != c.SQLITE_DONE) {
        std.debug.print("step: {s}\n", .{c.sqlite3_errmsg(db)});
        return error.Sqlite;
    }
    _ = c.sqlite3_reset(st);
}

/// Queries whose results must be identical on every view of a fixture.
pub const fixed_queries = [_][:0]const u8{
    "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY name",
    "SELECT id, a, b, hex(c), d FROM t1 ORDER BY id",
    "SELECT k, v, hex(w) FROM t2 ORDER BY k",
    "SELECT count(*), sum(a), sum(length(b)), sum(length(c)) FROM t1",
    "SELECT a, count(*) FROM t1 INDEXED BY t1_a WHERE a IS NOT NULL GROUP BY a ORDER BY a",
    "SELECT b FROM t1 INDEXED BY t1_b ORDER BY b, id",
    "SELECT v FROM t2 INDEXED BY t2_v ORDER BY v",
    "PRAGMA page_count",
    "PRAGMA freelist_count",
    "PRAGMA page_size",
    "SELECT name, count(*), sum(pgsize), sum(unused) FROM dbstat GROUP BY name ORDER BY name",
    "PRAGMA integrity_check",
};

/// A random SELECT over the fixture schema, written into `buf`.
pub fn randomQuery(rnd: std.Random, buf: []u8) ![:0]u8 {
    const x = rnd.uintLessThan(u32, 2000);
    const y = x + rnd.uintLessThan(u32, 300);
    return switch (rnd.uintLessThan(u8, 8)) {
        0 => std.fmt.bufPrintSentinel(buf, "SELECT id, a, length(b), hex(substr(c, 1, 8)) FROM t1 WHERE a BETWEEN {d} AND {d} ORDER BY id", .{ x % 1000, y % 1000 + 1 }, 0),
        1 => std.fmt.bufPrintSentinel(buf, "SELECT count(*), sum(a), max(length(b)), sum(length(c)) FROM t1 WHERE id % {d} = {d}", .{ x % 17 + 2, x % 2 }, 0),
        2 => std.fmt.bufPrintSentinel(buf, "SELECT k, v, length(w) FROM t2 WHERE k >= 'k{x}' ORDER BY k LIMIT {d}", .{ x % 16, y % 40 + 1 }, 0),
        3 => std.fmt.bufPrintSentinel(buf, "SELECT t1.id, t2.k FROM t1 JOIN t2 ON t2.v = t1.a WHERE t1.id < {d} ORDER BY 1, 2", .{y}, 0),
        4 => std.fmt.bufPrintSentinel(buf, "SELECT id, substr(b, {d}, 50), hex(substr(c, {d}, 20)) FROM t1 WHERE id BETWEEN {d} AND {d} ORDER BY id", .{ x + 1, y % 5000 + 1, x, x + 30 }, 0),
        5 => std.fmt.bufPrintSentinel(buf, "SELECT id FROM t1 WHERE b LIKE '{c}{c}%' ORDER BY id", .{ @as(u8, @intCast('a' + x % 26)), @as(u8, @intCast('a' + y % 26)) }, 0),
        6 => std.fmt.bufPrintSentinel(buf, "SELECT max(id), min(d), avg(a) FROM t1 WHERE d > {d}", .{x * 3}, 0),
        else => std.fmt.bufPrintSentinel(buf, "SELECT v, k FROM t2 WHERE v BETWEEN {d} AND {d} ORDER BY v DESC", .{ x, y }, 0),
    };
}

/// Fails if the two connections give different rows for `query`.
pub fn expectSameRows(gpa: Allocator, query: [:0]const u8, expected_db: *c.sqlite3, actual_db: *c.sqlite3) !void {
    const expected = try sql.rows(gpa, expected_db, query);
    defer sql.freeRows(gpa, expected);
    const actual = try sql.rows(gpa, actual_db, query);
    defer sql.freeRows(gpa, actual);
    if (expected.len != actual.len) {
        std.debug.print("\"{s}\": {d} rows expected, {d} rows got\n", .{ query, expected.len, actual.len });
        return error.TestUnexpectedResult;
    }
    for (expected, actual, 0..) |e, a, i| {
        if (!std.mem.eql(u8, e, a)) {
            std.debug.print("\"{s}\": row {d} differs\n  expected: {s}\n  actual:   {s}\n", .{ query, i, e[0..@min(e.len, 200)], a[0..@min(a.len, 200)] });
            return error.TestUnexpectedResult;
        }
    }
}

/// A digest of every row of every query in `queries` (thread test).
pub fn digest(gpa: Allocator, db: *c.sqlite3, queries: []const [:0]const u8) !u64 {
    var h = std.hash.Wyhash.init(0);
    for (queries) |q| {
        const r = try sql.rows(gpa, db, q);
        defer sql.freeRows(gpa, r);
        for (r) |line| {
            h.update(line);
            h.update("\n");
        }
        h.update("\x00");
    }
    return h.final();
}
