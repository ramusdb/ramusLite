//! Deterministic random SQL for the differential test (test 3). A script is a
//! pure function of the seed, the statement count and the page size; it never
//! depends on what executing it returns, so the minimizer can drop statements
//! and re-run the rest. Statements that fail (missing table, constraint, no
//! transaction to commit) are part of the test: both sides must fail alike.
//!
//! Covered: rowid and WITHOUT ROWID tables, indexes, UNIQUE / NOT NULL /
//! CHECK constraints, NULLs, overflow TEXT and BLOB values built by SQL
//! expressions (never random() or randomblob()), single- and multi-row INSERT
//! with every conflict clause, bulk INSERT ... SELECT, UPDATE and DELETE
//! (including large ones), BEGIN / COMMIT / ROLLBACK, SAVEPOINT / RELEASE /
//! ROLLBACK TO, CREATE / DROP TABLE and INDEX, VACUUM, incremental_vacuum,
//! auto_vacuum changes, ANALYZE, REINDEX and read queries. Never journal_mode,
//! locking_mode or page_size: the VFS rejects those (tested separately).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Table shapes. t1 and t2 come from the base fixture (fixtures.schema); r<n>
/// and w<n> are created and dropped by scripts.
const Kind = enum { t1, t2, r, w };

const Gen = enum {
    /// Integer primary key or key part, in a range that hits existing keys.
    int_key,
    /// Small integer, often NULL.
    int_small,
    /// Integer under a UNIQUE constraint, in a range that collides.
    int_unique,
    /// NOT NULL CHECK(n >= 0): sometimes NULL or negative, to fail.
    int_nn,
    text,
    text_key,
    blob,
    real,
};

const Col = struct { name: []const u8, gen: Gen };

fn columns(kind: Kind) []const Col {
    return switch (kind) {
        .t1 => &.{ .{ .name = "id", .gen = .int_key }, .{ .name = "a", .gen = .int_small }, .{ .name = "b", .gen = .text }, .{ .name = "c", .gen = .blob }, .{ .name = "d", .gen = .real } },
        .t2 => &.{ .{ .name = "k", .gen = .text_key }, .{ .name = "v", .gen = .int_unique }, .{ .name = "w", .gen = .blob } },
        .r => &.{ .{ .name = "id", .gen = .int_key }, .{ .name = "a", .gen = .int_small }, .{ .name = "b", .gen = .text }, .{ .name = "c", .gen = .blob }, .{ .name = "u", .gen = .int_unique }, .{ .name = "n", .gen = .int_nn } },
        .w => &.{ .{ .name = "k", .gen = .int_small }, .{ .name = "j", .gen = .text_key }, .{ .name = "v", .gen = .blob }, .{ .name = "n", .gen = .int_nn } },
    };
}

/// An integer column usable in range predicates.
fn rangeCol(kind: Kind) []const u8 {
    return switch (kind) {
        .t1, .r => "id",
        .t2 => "v",
        .w => "k",
    };
}

const pool = 4; // r0..r3, w0..w3
const index_pool = 8; // ix0..ix7

pub const Script = struct {
    arena: std.heap.ArenaAllocator,
    stmts: []const [:0]const u8,

    pub fn deinit(s: *Script) void {
        s.arena.deinit();
    }
};

const Gen_ = struct {
    a: Allocator,
    rnd: std.Random,
    page_size: u32,
    /// What the generator believes exists; it never sees execution results,
    /// so this may be wrong after a failed CREATE or a rollback (harmless).
    r_exists: [pool]bool = @splat(false),
    w_exists: [pool]bool = @splat(false),
    in_txn: bool = false,
    /// The transaction was started by a SAVEPOINT (released with s0).
    sp_txn: bool = false,
    sp_depth: u32 = 0,

    fn print(g: *Gen_, comptime fmt: []const u8, args: anytype) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(g.a, fmt, args, 0);
    }

    fn pick(g: *Gen_, n: usize) usize {
        return g.rnd.uintLessThan(usize, n);
    }

    fn chance(g: *Gen_, percent: u8) bool {
        return g.rnd.uintLessThan(u8, 100) < percent;
    }

    /// A table to work on: t1, t2 or one believed to exist.
    fn table(g: *Gen_, name_buf: *[8]u8) struct { kind: Kind, name: []const u8 } {
        var choices: [2 + 2 * pool]struct { Kind, u8 } = undefined;
        var n: usize = 0;
        choices[n] = .{ .t1, 0 };
        n += 1;
        choices[n] = .{ .t2, 0 };
        n += 1;
        for (0..pool) |i| {
            if (g.r_exists[i]) {
                choices[n] = .{ .r, @intCast(i) };
                n += 1;
            }
            if (g.w_exists[i]) {
                choices[n] = .{ .w, @intCast(i) };
                n += 1;
            }
        }
        // Now and then a table that may not exist: both sides must fail alike.
        if (g.chance(3)) {
            const i: u8 = @intCast(g.pick(pool));
            choices[0] = if (g.chance(50)) .{ .r, i } else .{ .w, i };
            n = 1;
        }
        const ch = choices[g.pick(n)];
        const name = switch (ch[0]) {
            .t1 => "t1",
            .t2 => "t2",
            .r => std.fmt.bufPrint(name_buf, "r{d}", .{ch[1]}) catch unreachable,
            .w => std.fmt.bufPrint(name_buf, "w{d}", .{ch[1]}) catch unreachable,
        };
        return .{ .kind = ch[0], .name = name };
    }

    /// An overflow length: from a quarter page to about three pages of text.
    fn bigLen(g: *Gen_) u32 {
        return g.rnd.intRangeAtMost(u32, g.page_size / 8, g.page_size * 3 / 2);
    }

    /// A literal or constant expression for one column.
    fn value(g: *Gen_, gen: Gen) ![]const u8 {
        return switch (gen) {
            .int_key => if (g.chance(3)) "NULL" else g.print("{d}", .{g.rnd.uintLessThan(u32, 2400)}),
            .int_small => if (g.chance(15)) "NULL" else g.print("{d}", .{g.rnd.uintLessThan(u32, 1000)}),
            .int_unique => if (g.chance(5)) "NULL" else g.print("{d}", .{g.rnd.uintLessThan(u32, 2200)}),
            .int_nn => if (g.chance(4)) "NULL" else if (g.chance(4)) "-1" else g.print("{d}", .{g.rnd.uintLessThan(u32, 100)}),
            .text => if (g.chance(8))
                "NULL"
            else if (g.chance(20))
                g.print("(printf('%x', {d}) || hex(zeroblob({d})))", .{ g.rnd.int(u32), g.bigLen() })
            else
                g.print("'s{x}'", .{g.rnd.int(u32) >> @intCast(g.pick(32))}),
            .text_key => if (g.chance(2)) "NULL" else g.print("'k{x}-{d}'", .{ g.rnd.uintLessThan(u32, 16), g.rnd.uintLessThan(u32, 400) }),
            .blob => if (g.chance(10))
                "NULL"
            else if (g.chance(20))
                g.print("cast(printf('%x', {d}) || hex(zeroblob({d})) AS BLOB)", .{ g.rnd.int(u32), g.bigLen() })
            else blob: {
                var bytes: [16]u8 = undefined;
                const n = g.pick(17);
                g.rnd.bytes(bytes[0..n]);
                break :blob g.print("x'{x}'", .{bytes[0..n]});
            },
            .real => if (g.chance(10)) "NULL" else g.print("({d} / 8.0)", .{g.rnd.int(u16)}),
        };
    }

    /// An expression of the counter `i` of a recursive CTE, for bulk inserts.
    fn seriesValue(g: *Gen_, gen: Gen) ![]const u8 {
        const k = g.rnd.intRangeAtMost(u32, 1, 13);
        const off = g.rnd.uintLessThan(u32, 2000);
        return switch (gen) {
            .int_key => g.print("(i * {d} + {d})", .{ k, off }),
            .int_small => g.print("CASE WHEN i % 9 = 0 THEN NULL ELSE (i * {d} + {d}) % 1000 END", .{ k, off }),
            .int_unique => g.print("(i * {d} + {d})", .{ k, off }),
            .int_nn => g.print("(i % {d})", .{k + 1}),
            .text => g.print("CASE WHEN i % {d} = 0 THEN printf('%x', i) || hex(zeroblob({d})) ELSE 'b' || (i * {d}) END", .{ k + 3, g.bigLen(), off }),
            .text_key => g.print("printf('k{x}-%d', i * {d})", .{ off % 16, k }),
            .blob => g.print("CASE WHEN i % {d} = 0 THEN zeroblob({d}) ELSE cast(i * {d} AS BLOB) END", .{ k + 4, g.bigLen(), off }),
            .real => g.print("(i / {d}.0)", .{k}),
        };
    }

    fn colList(g: *Gen_, cols: []const Col) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (cols, 0..) |col, i| {
            if (i > 0) try out.appendSlice(g.a, ", ");
            try out.appendSlice(g.a, col.name);
        }
        return out.items;
    }

    fn conflict(g: *Gen_) []const u8 {
        return switch (g.pick(12)) {
            0 => " OR REPLACE",
            1 => " OR IGNORE",
            2 => " OR FAIL",
            3 => " OR ABORT",
            4 => " OR ROLLBACK",
            else => "",
        };
    }

    fn where(g: *Gen_, kind: Kind) ![]const u8 {
        const cols = columns(kind);
        const rc = rangeCol(kind);
        const x = g.rnd.uintLessThan(u32, 2400);
        return switch (g.pick(7)) {
            0, 1 => g.print("{s} BETWEEN {d} AND {d}", .{ rc, x, x + g.rnd.uintLessThan(u32, 60) }),
            2 => g.print("{s} % {d} = {d}", .{ rc, g.rnd.intRangeAtMost(u32, 2, 9), x % 2 }),
            3 => g.print("{s} IS NULL", .{cols[g.pick(cols.len)].name}),
            4 => g.print("{s} = {d}", .{ rc, x }),
            5 => g.print("length({s}) > {d}", .{ cols[g.pick(cols.len)].name, g.page_size / 4 }),
            else => g.print("{s} > {d}", .{ rc, x }),
        };
    }

    fn insert(g: *Gen_) ![:0]const u8 {
        var nb: [8]u8 = undefined;
        const t = g.table(&nb);
        var cols = columns(t.kind);
        // Sometimes leave out the rowid alias, so SQLite picks the rowid.
        if ((t.kind == .t1 or t.kind == .r) and g.chance(30)) cols = cols[1..];
        var out: std.ArrayList(u8) = .empty;
        const upsert = g.chance(8);
        try out.print(g.a, "INSERT{s} INTO {s}({s}) VALUES ", .{ if (upsert) "" else g.conflict(), t.name, try g.colList(cols) });
        const rows = if (g.chance(30)) g.rnd.intRangeAtMost(usize, 2, 20) else 1;
        for (0..rows) |r| {
            if (r > 0) try out.appendSlice(g.a, ", ");
            try out.append(g.a, '(');
            for (cols, 0..) |col, i| {
                if (i > 0) try out.appendSlice(g.a, ", ");
                try out.appendSlice(g.a, try g.value(col.gen));
            }
            try out.append(g.a, ')');
        }
        if (upsert) try out.appendSlice(g.a, " ON CONFLICT DO NOTHING");
        return out.toOwnedSliceSentinel(g.a, 0);
    }

    fn bulkInsert(g: *Gen_) ![:0]const u8 {
        var nb: [8]u8 = undefined;
        const t = g.table(&nb);
        const cols = columns(t.kind);
        var out: std.ArrayList(u8) = .empty;
        const n = g.rnd.intRangeAtMost(u32, 20, 400);
        // Mostly a clause that lets the bulk insert complete; else any.
        const bulk_conflict = switch (g.pick(10)) {
            0, 1, 2, 3 => " OR IGNORE",
            4, 5 => " OR REPLACE",
            else => g.conflict(),
        };
        try out.print(g.a, "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < {d}) INSERT{s} INTO {s}({s}) SELECT ", .{ n, bulk_conflict, t.name, try g.colList(cols) });
        for (cols, 0..) |col, i| {
            if (i > 0) try out.appendSlice(g.a, ", ");
            try out.appendSlice(g.a, try g.seriesValue(col.gen));
        }
        try out.appendSlice(g.a, " FROM s");
        return out.toOwnedSliceSentinel(g.a, 0);
    }

    fn update(g: *Gen_) ![:0]const u8 {
        var nb: [8]u8 = undefined;
        const t = g.table(&nb);
        const cols = columns(t.kind);
        var out: std.ArrayList(u8) = .empty;
        try out.print(g.a, "UPDATE{s} {s} SET ", .{ g.conflict(), t.name });
        const n = g.rnd.intRangeAtMost(usize, 1, 2);
        for (0..n) |i| {
            if (i > 0) try out.appendSlice(g.a, ", ");
            const col = cols[g.pick(cols.len)];
            const expr: []const u8 = switch (col.gen) {
                .int_key, .int_unique => if (g.chance(50)) try g.print("{s} + {d}", .{ col.name, g.rnd.intRangeAtMost(u32, 1, 5) }) else try g.value(col.gen),
                .text => switch (g.pick(4)) {
                    0 => try g.print("{s} || hex(zeroblob({d}))", .{ col.name, g.bigLen() }),
                    1 => try g.print("substr({s}, 1, {d})", .{ col.name, g.pick(40) }),
                    else => try g.value(col.gen),
                },
                .blob => switch (g.pick(4)) {
                    0 => try g.print("zeroblob({d})", .{g.bigLen()}),
                    1 => try g.print("substr({s}, 1, {d})", .{ col.name, g.pick(40) }),
                    else => try g.value(col.gen),
                },
                else => try g.value(col.gen),
            };
            try out.print(g.a, "{s} = {s}", .{ col.name, expr });
        }
        try out.print(g.a, " WHERE {s}", .{try g.where(t.kind)});
        return out.toOwnedSliceSentinel(g.a, 0);
    }

    fn delete(g: *Gen_) ![:0]const u8 {
        var nb: [8]u8 = undefined;
        const t = g.table(&nb);
        if (g.chance(4)) return g.print("DELETE FROM {s}", .{t.name});
        if (g.chance(15)) return g.print("DELETE FROM {s} WHERE {s} % {d} != 0", .{ t.name, rangeCol(t.kind), g.rnd.intRangeAtMost(u32, 2, 5) });
        return g.print("DELETE FROM {s} WHERE {s}", .{ t.name, try g.where(t.kind) });
    }

    fn select(g: *Gen_) ![:0]const u8 {
        var nb: [8]u8 = undefined;
        const t = g.table(&nb);
        const cols = columns(t.kind);
        const col = cols[g.pick(cols.len)].name;
        return switch (g.pick(6)) {
            0 => g.print("SELECT * FROM {s} WHERE {s}", .{ t.name, try g.where(t.kind) }),
            1 => g.print("SELECT count(*), count({s}), sum(length({s})) FROM {s}", .{ col, col, t.name }),
            2 => g.print("SELECT {s}, typeof({s}) FROM {s} ORDER BY {s} LIMIT {d}", .{ col, col, t.name, col, g.rnd.intRangeAtMost(u32, 1, 50) }),
            3 => g.print("SELECT {s}, hex(substr({s}, {d}, 16)) FROM {s} WHERE {s}", .{ rangeCol(t.kind), col, g.pick(3 * g.page_size), t.name, try g.where(t.kind) }),
            4 => g.print("SELECT max({s}), min({s}) FROM {s}", .{ col, col, t.name }),
            else => g.print("SELECT count(*) FROM {s} AS x JOIN t1 ON t1.a = x.{s}", .{ t.name, rangeCol(t.kind) }),
        };
    }

    fn txn(g: *Gen_) ![:0]const u8 {
        const x = g.pick(100);
        if (g.in_txn) {
            if (x < 20) return "BEGIN"; // fails: already in a transaction
            g.in_txn = false;
            g.sp_txn = false;
            g.sp_depth = 0;
            if (x < 55) return "COMMIT";
            if (x < 65) return "END";
            return "ROLLBACK";
        }
        if (x < 15) return "COMMIT"; // fails: no transaction
        if (x < 20) return "ROLLBACK"; // fails: no transaction
        g.in_txn = true;
        if (x < 75) return "BEGIN";
        if (x < 90) return "BEGIN IMMEDIATE";
        return "BEGIN EXCLUSIVE";
    }

    /// Savepoints s0, s1, ... as a stack. One outside a transaction starts
    /// one, which the release of s0 commits.
    fn savepoint(g: *Gen_) ![:0]const u8 {
        if (g.chance(5)) return g.print("{s} s{d}", .{ if (g.chance(50)) "RELEASE" else "ROLLBACK TO", 7 }); // fails: no such savepoint
        if (g.sp_depth == 0 or (g.sp_depth < 6 and g.chance(40))) {
            if (!g.in_txn) {
                g.in_txn = true;
                g.sp_txn = true;
            }
            g.sp_depth += 1;
            return g.print("SAVEPOINT s{d}", .{g.sp_depth - 1});
        }
        const k = g.pick(g.sp_depth);
        if (g.chance(40)) {
            g.sp_depth = @intCast(k);
            if (k == 0 and g.sp_txn) {
                g.in_txn = false;
                g.sp_txn = false;
            }
            return g.print("RELEASE s{d}", .{k});
        }
        g.sp_depth = @intCast(k + 1);
        return g.print("ROLLBACK TO s{d}", .{k});
    }

    fn ddl(g: *Gen_) ![:0]const u8 {
        const i = g.pick(pool);
        switch (g.pick(8)) {
            0, 1 => {
                g.r_exists[i] = true;
                return g.print("CREATE TABLE{s} r{d}(id INTEGER PRIMARY KEY, a INTEGER, b TEXT, c BLOB, u INTEGER UNIQUE, n INTEGER NOT NULL DEFAULT 0 CHECK (n >= 0))", .{ if (g.chance(30)) " IF NOT EXISTS" else "", i });
            },
            2, 3 => {
                g.w_exists[i] = true;
                return g.print("CREATE TABLE{s} w{d}(k INTEGER, j TEXT, v BLOB, n INTEGER NOT NULL DEFAULT 0 CHECK (n >= 0), PRIMARY KEY (k, j)) WITHOUT ROWID", .{ if (g.chance(30)) " IF NOT EXISTS" else "", i });
            },
            4 => {
                const r = g.chance(50);
                if (r) g.r_exists[i] = false else g.w_exists[i] = false;
                return g.print("DROP TABLE{s} {s}{d}", .{ if (g.chance(50)) " IF EXISTS" else "", if (r) "r" else "w", i });
            },
            5, 6 => {
                var nb: [8]u8 = undefined;
                const t = g.table(&nb);
                const cols = columns(t.kind);
                const col = cols[g.pick(cols.len)].name;
                const unique = g.chance(15);
                return g.print("CREATE {s}INDEX IF NOT EXISTS ix{d} ON {s}({s}{s})", .{ if (unique) "UNIQUE " else "", g.pick(index_pool), t.name, col, if (g.chance(30)) " DESC" else "" });
            },
            else => return g.print("DROP INDEX IF EXISTS ix{d}", .{g.pick(index_pool)}),
        }
    }

    fn maintenance(g: *Gen_) ![:0]const u8 {
        return switch (g.pick(10)) {
            0, 1 => "VACUUM",
            2, 3, 4 => g.print("PRAGMA incremental_vacuum({d})", .{g.pick(40)}),
            5 => switch (g.pick(3)) {
                0 => "PRAGMA auto_vacuum=NONE",
                1 => "PRAGMA auto_vacuum=FULL",
                else => "PRAGMA auto_vacuum=INCREMENTAL",
            },
            6 => "ANALYZE",
            7 => "REINDEX",
            8 => "PRAGMA quick_check",
            else => "PRAGMA freelist_count",
        };
    }

    fn statement(g: *Gen_) ![:0]const u8 {
        const x = g.pick(100);
        if (x < 20) return g.insert();
        if (x < 26) return g.bulkInsert();
        if (x < 40) return g.update();
        if (x < 49) return g.delete();
        if (x < 63) return g.select();
        if (x < 75) return g.txn();
        if (x < 81) return g.savepoint();
        if (x < 89) return g.ddl();
        if (x < 93) return g.maintenance();
        return g.insert();
    }
};

/// `ops` statements for `seed`, sized for `page_size`. Free with `deinit`.
pub fn generate(gpa: Allocator, seed: u64, ops: usize, page_size: u32) !Script {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5eed_5c1e_0000_0000);
    var g: Gen_ = .{ .a = arena.allocator(), .rnd = prng.random(), .page_size = page_size };
    const stmts = try g.a.alloc([:0]const u8, ops);
    for (stmts) |*s| s.* = try g.statement();
    return .{ .arena = arena, .stmts = stmts };
}

test "sqlgen: deterministic per seed" {
    const gpa = std.testing.allocator;
    var a = try generate(gpa, 7, 300, 1024);
    defer a.deinit();
    var b = try generate(gpa, 7, 300, 1024);
    defer b.deinit();
    var c = try generate(gpa, 8, 300, 1024);
    defer c.deinit();
    var differ = false;
    for (a.stmts, b.stmts, c.stmts) |x, y, z| {
        try std.testing.expectEqualStrings(x, y);
        if (!std.mem.eql(u8, x, z)) differ = true;
    }
    try std.testing.expect(differ);
    for (a.stmts) |s| {
        try std.testing.expect(std.mem.indexOf(u8, s, "random") == null);
        try std.testing.expect(std.mem.indexOf(u8, s, "journal_mode") == null);
        try std.testing.expect(std.mem.indexOf(u8, s, "page_size") == null);
    }
}
