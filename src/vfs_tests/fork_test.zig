//! Test 4 (forks and isolation) and test 11 (leaks).
//!
//! * Random trees: branches fork at random moments from random branches; each
//!   branch has its own oracle (a unix copy of its parent's oracle file at
//!   fork time) and its own `sqlgen` script; after every statement the branch
//!   and its oracle must agree, now and then on the full state, and at the end
//!   every branch, flattened, must be byte-identical to its oracle file
//!   except for the unused bytes of freelist pages (`compareFiles`). A
//!   fork attempted while the branch is in a write transaction must give
//!   `Busy` and change nothing. Since every branch is compared with its own
//!   oracle, a write leaking into another branch (parent, child or sibling)
//!   fails the test. The db runs on `std.testing.allocator`: handles and
//!   overlay pages must all be freed (test 11).
//! * Fork-of-fork chains of depth 100.
//! * Isolation spelled out: a child's write is invisible to the parent's open
//!   connection, to a new one, and to a sibling; and the other way round.
//! * Fork in a write transaction (also BEGIN IMMEDIATE before any write):
//!   `Busy`, nothing changes. With a read statement open: works.
//! * ROLLBACK restores the content and the page count (growth and
//!   incremental_vacuum).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const pagetable = @import("../pagetable.zig");
const sql = @import("sql.zig");
const sqlgen = @import("sqlgen.zig");
const fixtures = @import("fixtures.zig");
const dt = @import("differential_test.zig");
const test_options = @import("test_options");

// --- random trees ------------------------------------------------------------------------

const Node = struct {
    id: usize,
    br: *ramus.Branch,
    conn: *c.sqlite3,
    oracle_name: [:0]u8,
    oracle: [:0]u8,
    oconn: *c.sqlite3,
    script: sqlgen.Script,
    pos: usize = 0,

    fn close(n: *Node, gpa: Allocator, env: *dt.Env) !void {
        sql.close(n.conn);
        sql.close(n.oconn);
        try n.br.close();
        n.script.deinit();
        env.tmp.dir.dir.deleteFile(testing.io, n.oracle_name) catch {};
        gpa.free(n.oracle_name);
        gpa.free(n.oracle);
    }
};

const Tree = struct {
    gpa: Allocator,
    env: *dt.Env,
    nodes: std.ArrayList(Node) = .empty,
    next_id: usize = 0,
    ops: usize,
    seed: u64,
    forks: usize = 0,
    busy: usize = 0,
    /// Branches whose flattened file differs from the oracle file only in the
    /// unused bytes of freelist pages (see `compareFiles`).
    free_only: usize = 0,
    free_pages: usize = 0,

    /// Adds a node for `br` (taken over) with an oracle holding `oracle_bytes`.
    fn add(t: *Tree, br: *ramus.Branch, oracle_bytes: []const u8) !void {
        const gpa = t.gpa;
        const env = t.env;
        errdefer br.close() catch unreachable;
        const id = t.next_id;
        t.next_id += 1;
        const name = try std.fmt.allocPrintSentinel(gpa, "o{d}.db", .{id}, 0);
        errdefer gpa.free(name);
        try env.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = oracle_bytes });
        const path = try env.tmp.file(gpa, name);
        errdefer gpa.free(path);
        const conn = try br.open(.{ .cache_size = env.cfg.cache_size });
        errdefer sql.close(conn);
        const oconn = try sql.open(path, c.SQLITE_OPEN_READWRITE, "unix");
        errdefer sql.close(oconn);
        try dt.setPragmas(oconn, env.cfg.cache_size);
        var script = try sqlgen.generate(gpa, t.seed *% 1000 +% id, t.ops, env.cfg.page_size);
        errdefer script.deinit();
        try t.nodes.append(gpa, .{ .id = id, .br = br, .conn = conn, .oracle_name = name, .oracle = path, .oconn = oconn, .script = script });
    }

    fn deinit(t: *Tree) void {
        for (t.nodes.items) |*n| n.close(t.gpa, t.env) catch |e| std.debug.panic("close: {t} ({s})", .{ e, ramus.lastMessage() });
        t.nodes.deinit(t.gpa);
    }

    fn fail(t: *Tree, n: *const Node, what: []const u8, msg: []u8) error{TestUnexpectedResult} {
        defer t.gpa.free(msg);
        std.debug.print("fork tree seed {d}, branch {d} (statement {d}): {s}: {s}\n", .{ t.seed, n.id, n.pos, what, msg });
        return error.TestUnexpectedResult;
    }

    fn step(t: *Tree, n: *Node) !void {
        const text = n.script.stmts[n.pos % n.script.stmts.len];
        n.pos += 1;
        if (try dt.compareOne(t.gpa, text, n.oconn, n.conn)) |m| return t.fail(n, text, m);
    }

    fn checkState(t: *Tree, n: *Node) !void {
        if (try dt.compareState(t.gpa, n.oconn, n.conn)) |m| return t.fail(n, "state", m);
    }

    fn fork(t: *Tree, i: usize) !void {
        const n = &t.nodes.items[i];
        const ts = c.sqlite3_txn_state(n.conn, "main");
        try testing.expectEqual(c.sqlite3_txn_state(n.oconn, "main"), ts);
        const db = t.env.db;
        if (ts == c.SQLITE_TXN_WRITE) {
            const before = db.stats();
            try testing.expectError(error.Busy, n.br.fork(.{}));
            try testing.expect(std.mem.indexOf(u8, ramus.lastMessage(), "write transaction") != null);
            const after = db.stats();
            try testing.expectEqual(before.live_branches, after.live_branches);
            try testing.expectEqual(before.live_snapshots, after.live_snapshots);
            try testing.expectEqual(before.overlay_bytes, after.overlay_bytes);
            t.busy += 1;
            return;
        }
        // Between write transactions the oracle file holds the committed state.
        const bytes = try t.env.tmp.dir.dir.readFileAlloc(testing.io, n.oracle_name, t.gpa, .unlimited);
        defer t.gpa.free(bytes);
        const child = try n.br.fork(.{});
        try t.add(child, bytes);
        t.forks += 1;
    }

    fn verify(t: *Tree) !void {
        var list: std.ArrayList(*const pagetable.Overlay) = .empty;
        defer list.deinit(t.gpa);
        try list.append(t.gpa, t.env.root.tree.overlay());
        for (t.nodes.items) |*n| try list.append(t.gpa, &n.br.overlay);
        _ = try pagetable.verify(t.gpa, list.items);
    }

    /// End of run: every branch equals its oracle, logically and byte for byte
    /// except for freelist leftovers (`compareFiles`).
    fn finish(t: *Tree) !void {
        const gpa = t.gpa;
        for (t.nodes.items) |*n| {
            if (c.sqlite3_get_autocommit(n.conn) == 0 or c.sqlite3_get_autocommit(n.oconn) == 0)
                if (try dt.compareOne(gpa, "ROLLBACK", n.oconn, n.conn)) |m| return t.fail(n, "final ROLLBACK", m);
            try t.checkState(n);
        }
        try t.verify();
        const flat = try t.env.tmp.file(gpa, "flat.db");
        defer gpa.free(flat);
        for (t.nodes.items) |*n| {
            const snap = try n.br.snapshot();
            defer snap.release();
            try snap.flatten(flat);
            // The oracle connection may still cache pages; its file is final
            // after the last commit.
            const want = try t.env.tmp.dir.dir.readFileAlloc(testing.io, n.oracle_name, gpa, .unlimited);
            defer gpa.free(want);
            const got = try t.env.tmp.dir.dir.readFileAlloc(testing.io, "flat.db", gpa, .unlimited);
            defer gpa.free(got);
            if (try compareFiles(gpa, want, got)) |r| switch (r) {
                .differs => |at| return t.fail(n, "flatten", try std.fmt.allocPrint(gpa, "differs from the oracle file at byte {d} (sizes {d} / {d})", .{ at, want.len, got.len })),
                .free_only => |count| {
                    t.free_only += 1;
                    t.free_pages += count;
                },
            };
        }
    }
};

const FileDiff = union(enum) {
    /// A difference outside freelist leftovers, at this byte offset.
    differs: usize,
    /// Only the unused bytes of this many freelist pages differ.
    free_only: usize,
};

/// Compares two database files byte for byte, except for bytes whose content
/// SQLite leaves undefined: the body of a freelist leaf page and the unused
/// tail of a freelist trunk page. Both files must have the same freelist
/// (page 1 header, trunk chain and leaf lists are compared exactly). Null
/// when the files are identical.
///
/// Why this is needed: after a ROLLBACK of a transaction that spilled pages,
/// pages the transaction had taken from the freelist go back to it with
/// whatever the spill wrote into them; which pages spilled depends on the
/// connection's cache history. Two plain unix connections running the same
/// statements on copies of the same file can end with different freelist
/// leftovers (seen at fork-tree seed 3, LIMITATIONS L29).
fn compareFiles(gpa: Allocator, a: []const u8, b: []const u8) !?FileDiff {
    const first = std.mem.indexOfDiff(u8, a, b) orelse return null;
    if (a.len != b.len or a.len < 100) return .{ .differs = first };
    const ps: usize = switch (std.mem.readInt(u16, a[16..18], .big)) {
        1 => 65536,
        else => |v| v,
    };
    if (ps < 512 or a.len % ps != 0) return .{ .differs = first };
    const pages = a.len / ps;
    // used[p] = bytes of page p+1 that carry content (ps for a used page).
    const used_a = try freeLayout(gpa, a, ps, pages);
    defer gpa.free(used_a);
    const used_b = try freeLayout(gpa, b, ps, pages);
    defer gpa.free(used_b);
    var count: usize = 0;
    for (0..pages) |i| {
        const pa = a[i * ps ..][0..ps];
        const pb = b[i * ps ..][0..ps];
        if (used_a[i] != used_b[i]) return .{ .differs = i * ps };
        if (std.mem.indexOfDiff(u8, pa[0..used_a[i]], pb[0..used_b[i]])) |at| return .{ .differs = i * ps + at };
        if (!std.mem.eql(u8, pa, pb)) count += 1;
    }
    return .{ .free_only = count };
}

/// Per page, the number of leading bytes that carry content: the whole page,
/// 8 + 4n for a freelist trunk with n leaves, 0 for a freelist leaf.
fn freeLayout(gpa: Allocator, f: []const u8, ps: usize, pages: usize) ![]usize {
    const used = try gpa.alloc(usize, pages);
    @memset(used, ps);
    var trunk: usize = std.mem.readInt(u32, f[32..36], .big);
    var guard: usize = 0;
    while (trunk != 0) : (guard += 1) {
        if (trunk > pages or guard > pages) break; // corrupt: the exact compare decides
        const t = f[(trunk - 1) * ps ..][0..ps];
        const n: usize = std.mem.readInt(u32, t[4..8], .big);
        if (8 + 4 * n > ps) break;
        used[trunk - 1] = 8 + 4 * n;
        for (0..n) |k| {
            const leaf: usize = std.mem.readInt(u32, t[8 + 4 * k ..][0..4], .big);
            if (leaf >= 1 and leaf <= pages) used[leaf - 1] = 0;
        }
        trunk = std.mem.readInt(u32, t[0..4], .big);
    }
    return used;
}

test "forks: compareFiles ignores only freelist leftovers" {
    const gpa = testing.allocator;
    const ps = 512;
    var a: [ps * 4]u8 = @splat(0);
    std.mem.writeInt(u16, a[16..18], ps, .big);
    std.mem.writeInt(u32, a[32..36], 2, .big); // trunk = page 2
    std.mem.writeInt(u32, a[ps + 4 ..][0..4], 1, .big); // one leaf
    std.mem.writeInt(u32, a[ps + 8 ..][0..4], 3, .big); // leaf = page 3
    var b = a;
    try testing.expectEqual(@as(?FileDiff, null), try compareFiles(gpa, &a, &b));
    b[2 * ps + 7] = 1; // leaf body
    b[ps + 100] = 1; // trunk tail
    try testing.expectEqual(@as(?FileDiff, .{ .free_only = 2 }), try compareFiles(gpa, &a, &b));
    b[ps + 8 + 3] = 4; // the trunk's leaf list: page 4 instead of 3
    try testing.expect((try compareFiles(gpa, &a, &b)).? == .differs);
    b = a;
    b[3 * ps + 1] = 1; // page 4 is not free
    try testing.expectEqual(@as(?FileDiff, .{ .differs = 3 * ps + 1 }), try compareFiles(gpa, &a, &b));
}

fn treeSeed(gpa: Allocator, seed: u64, actions: usize, max_nodes: usize) !void {
    var cfg = dt.configFor(seed);
    if (cfg.page_size > 16384) cfg.page_size = 4096; // many branches x large pages is slow in Debug
    var env = try dt.Env.initWith(gpa, cfg, gpa);
    defer env.deinit();
    var t: Tree = .{ .gpa = gpa, .env = &env, .ops = 400, .seed = seed };
    defer t.deinit();
    try t.add(try env.root.branch(.{}), env.base_bytes);

    var prng = std.Random.DefaultPrng.init(seed ^ 0xf0f0);
    const rnd = prng.random();
    for (0..actions) |_| {
        const i = rnd.uintLessThan(usize, t.nodes.items.len);
        const x = rnd.uintLessThan(u8, 100);
        if (x < 70) {
            try t.step(&t.nodes.items[i]);
        } else if (x < 82) {
            if (t.nodes.items.len < max_nodes) try t.fork(i);
        } else if (x < 90) {
            try t.checkState(&t.nodes.items[i]);
        } else if (x < 94) {
            if (t.nodes.items.len > 1) {
                try t.checkState(&t.nodes.items[i]);
                var n = t.nodes.swapRemove(i);
                try n.close(gpa, &env);
            }
        } else if (x < 96) {
            try t.verify();
        } else {
            // A fork attempt right inside a write transaction.
            const n = &t.nodes.items[i];
            if (c.sqlite3_get_autocommit(n.conn) == 1) {
                if (try dt.compareOne(gpa, "BEGIN IMMEDIATE", n.oconn, n.conn)) |m| return t.fail(n, "BEGIN IMMEDIATE", m);
                try t.fork(i);
                if (try dt.compareOne(gpa, "COMMIT", n.oconn, n.conn)) |m| return t.fail(n, "COMMIT", m);
            }
        }
    }
    try t.finish();
    if (test_options.long)
        std.debug.print("fork tree seed {d}: page_size={d} auto_vacuum={t} cache_size={d}: {d} forks, {d} refused in a write transaction, {d} branches at the end, {d} of them differ from the oracle file only in {d} freelist pages\n", .{
            seed, cfg.page_size, cfg.auto_vacuum, cfg.cache_size, t.forks, t.busy, t.nodes.items.len, t.free_only, t.free_pages,
        });
}

test "forks: random trees of branches, each against its own oracle; no leaks" {
    const gpa = testing.allocator;
    const seeds: u64 = if (test_options.long) 20 else 3;
    const actions: usize = if (test_options.long) 3000 else 400;
    const max_nodes: usize = if (test_options.long) 24 else 10;
    if (test_options.sql_seed) |one| return treeSeed(gpa, one, actions, max_nodes);
    for (0..seeds) |seed| try treeSeed(gpa, seed, actions, max_nodes);
}

// --- chains ----------------------------------------------------------------------------

test "forks: fork-of-fork chain of depth 100" {
    const gpa = testing.allocator;
    var env = try dt.Env.initWith(gpa, .{ .page_size = 1024, .auto_vacuum = .none, .cache_size = -2000 }, gpa);
    defer env.deinit();
    const depth = 100;
    var chain: [depth + 1]*ramus.Branch = undefined;
    var made: usize = 0;
    defer for (chain[0..made]) |b| b.close() catch unreachable;

    chain[0] = try env.root.branch(.{});
    made = 1;
    {
        const conn = try chain[0].open(.{});
        defer sql.close(conn);
        try sql.exec(conn, "CREATE TABLE chain(level INTEGER, pad BLOB); INSERT INTO chain VALUES (0, zeroblob(300))");
    }
    for (1..depth + 1) |i| {
        chain[i] = try chain[i - 1].fork(.{});
        made = i + 1;
        const conn = try chain[i].open(.{});
        defer sql.close(conn);
        var buf: [96]u8 = undefined;
        try sql.exec(conn, try std.fmt.bufPrintSentinel(&buf, "INSERT INTO chain VALUES ({d}, zeroblob(300)); UPDATE t1 SET a = {d} WHERE id = 1", .{ i, i }, 0));
    }
    const a0 = blk: {
        const ro = try env.root.open();
        defer sql.close(ro);
        break :blk try sql.scalar(gpa, ro, "SELECT a FROM t1 WHERE id = 1");
    };
    defer gpa.free(a0);
    // Every level sees exactly its ancestors' rows and its own.
    for (chain, 0..) |b, i| {
        const conn = try b.open(.{});
        defer sql.close(conn);
        const got = try sql.scalar(gpa, conn, "SELECT count(*) || ',' || max(level) || ',' || (SELECT a FROM t1 WHERE id = 1) FROM chain");
        defer gpa.free(got);
        var buf: [96]u8 = undefined;
        const want = if (i == 0)
            try std.fmt.bufPrint(&buf, "1,0,{s}", .{a0})
        else
            try std.fmt.bufPrint(&buf, "{d},{d},{d}", .{ i + 1, i, i });
        try testing.expectEqualStrings(want, got);
        const ok = try sql.scalar(gpa, conn, "PRAGMA integrity_check");
        defer gpa.free(ok);
        try testing.expectEqualStrings("ok", ok);
    }
    var list: [depth + 2]*const pagetable.Overlay = undefined;
    list[0] = env.root.tree.overlay();
    for (chain, 1..) |b, i| list[i] = &b.overlay;
    _ = try pagetable.verify(gpa, &list);
}

// --- isolation, busy, rollback --------------------------------------------------------------

fn rowsOf(gpa: Allocator, conn: *c.sqlite3) ![]u8 {
    return sql.scalar(gpa, conn, "SELECT group_concat(x, ',') FROM (SELECT x FROM iso ORDER BY x)");
}

fn expectRows(gpa: Allocator, conn: *c.sqlite3, want: []const u8) !void {
    const got = try rowsOf(gpa, conn);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

fn countOf(gpa: Allocator, conn: *c.sqlite3, q: [:0]const u8) !i64 {
    const v = try sql.scalar(gpa, conn, q);
    defer gpa.free(v);
    return std.fmt.parseInt(i64, v, 10);
}

/// Closes `conn.*` and opens a new connection on `br`.
fn reopen(br: *ramus.Branch, conn: **c.sqlite3) !void {
    sql.close(conn.*);
    conn.* = try br.open(.{});
}

test "forks: writes are invisible to the parent (open and new connections) and to siblings, both ways" {
    const gpa = testing.allocator;
    var env = try dt.Env.initWith(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = -2000 }, gpa);
    defer env.deinit();
    const p = try env.root.branch(.{});
    defer p.close() catch unreachable;
    var pconn = try p.open(.{});
    defer sql.close(pconn);
    try sql.exec(pconn, "CREATE TABLE iso(x TEXT); INSERT INTO iso VALUES ('base')");

    const c1 = try p.fork(.{});
    defer c1.close() catch unreachable;
    const c2 = try p.fork(.{});
    defer c2.close() catch unreachable;
    var conn1 = try c1.open(.{});
    defer sql.close(conn1);
    var conn2 = try c2.open(.{});
    defer sql.close(conn2);
    try expectRows(gpa, conn1, "base");
    try expectRows(gpa, conn2, "base");

    // child -> parent, sibling
    try sql.exec(conn1, "INSERT INTO iso VALUES ('c1'); UPDATE t1 SET b = 'c1' WHERE id < 100");
    try expectRows(gpa, conn1, "base,c1");
    try expectRows(gpa, pconn, "base");
    try expectRows(gpa, conn2, "base");
    try reopen(p, &pconn);
    try reopen(c2, &conn2);
    try expectRows(gpa, pconn, "base");
    try expectRows(gpa, conn2, "base");
    {
        const ps = try p.snapshot();
        defer ps.release();
        const ro = try ps.open();
        defer sql.close(ro);
        try expectRows(gpa, ro, "base");
    }

    // parent -> children
    try sql.exec(pconn, "INSERT INTO iso VALUES ('p'); DELETE FROM t1 WHERE id < 50");
    try expectRows(gpa, pconn, "base,p");
    try expectRows(gpa, conn1, "base,c1");
    try expectRows(gpa, conn2, "base");
    try reopen(c1, &conn1);
    try reopen(c2, &conn2);
    try expectRows(gpa, conn1, "base,c1");
    try expectRows(gpa, conn2, "base");

    // sibling -> sibling
    try sql.exec(conn2, "INSERT INTO iso VALUES ('c2')");
    try expectRows(gpa, conn1, "base,c1");
    try expectRows(gpa, pconn, "base,p");
    try reopen(c1, &conn1);
    try reopen(p, &pconn);
    try expectRows(gpa, conn1, "base,c1");
    try expectRows(gpa, pconn, "base,p");

    const n_all = try countOf(gpa, conn2, "SELECT count(*) FROM t1");
    const n_lt50 = try countOf(gpa, conn2, "SELECT count(*) FROM t1 WHERE id < 50");
    const n_lt100 = try countOf(gpa, conn2, "SELECT count(*) FROM t1 WHERE id < 100");
    try testing.expectEqual(n_all - n_lt50, try countOf(gpa, pconn, "SELECT count(*) FROM t1"));
    try testing.expectEqual(n_all, try countOf(gpa, conn1, "SELECT count(*) FROM t1"));
    try testing.expectEqual(n_lt100, try countOf(gpa, conn1, "SELECT count(*) FROM t1 WHERE b = 'c1'"));
    try testing.expectEqual(0, try countOf(gpa, pconn, "SELECT count(*) FROM t1 WHERE b = 'c1'"));
    try testing.expectEqual(0, try countOf(gpa, conn2, "SELECT count(*) FROM t1 WHERE b = 'c1'"));
    _ = try pagetable.verify(gpa, &.{ env.root.tree.overlay(), &p.overlay, &c1.overlay, &c2.overlay });
}

test "forks: Busy inside a write transaction (nothing changes); allowed with a read statement open" {
    const gpa = testing.allocator;
    var env = try dt.Env.initWith(gpa, .{ .page_size = 4096, .auto_vacuum = .none, .cache_size = 10 }, gpa);
    defer env.deinit();
    const db = env.db;
    const p = try env.root.branch(.{});
    defer p.close() catch unreachable;
    const conn = try p.open(.{ .cache_size = 10 });
    defer sql.close(conn);
    try sql.exec(conn, "UPDATE t1 SET a = 7 WHERE id = (SELECT min(id) FROM t1)");

    for ([_][:0]const u8{ "BEGIN; INSERT INTO t1(a) SELECT a FROM t1", "BEGIN IMMEDIATE" }) |begin| {
        try sql.exec(conn, begin);
        const before = db.stats();
        try testing.expectError(error.Busy, p.fork(.{}));
        try testing.expectError(error.Busy, p.snapshot());
        const after = db.stats();
        try testing.expectEqual(before.live_branches, after.live_branches);
        try testing.expectEqual(before.live_snapshots, after.live_snapshots);
        try testing.expectEqual(before.overlay_bytes, after.overlay_bytes);
        try sql.exec(conn, "ROLLBACK");
    }
    const count = try sql.scalar(gpa, conn, "SELECT count(*) FROM t1");
    defer gpa.free(count);

    // A read statement in progress (and a read transaction) does not block.
    const reader = try fixtures.prepare(conn, "SELECT id FROM t1 ORDER BY id");
    defer _ = c.sqlite3_finalize(reader);
    try testing.expectEqual(@as(c_int, c.SQLITE_ROW), c.sqlite3_step(reader));
    try testing.expectEqual(@as(c_int, c.SQLITE_TXN_READ), c.sqlite3_txn_state(conn, "main"));
    const child = try p.fork(.{});
    defer child.close() catch unreachable;
    try testing.expectEqual(@as(c_int, c.SQLITE_ROW), c.sqlite3_step(reader));
    const cconn = try child.open(.{});
    defer sql.close(cconn);
    const got = try sql.scalar(gpa, cconn, "SELECT count(*) FROM t1");
    defer gpa.free(got);
    try testing.expectEqualStrings(count, got);
    const a = try sql.scalar(gpa, cconn, "SELECT a FROM t1 WHERE id = (SELECT min(id) FROM t1)");
    defer gpa.free(a);
    try testing.expectEqualStrings("7", a);
}

test "forks: ROLLBACK restores the content and the page count" {
    const gpa = testing.allocator;
    for ([_]@import("fixtures.zig").AutoVacuum{ .none, .incremental }) |av| {
        var env = try dt.Env.initWith(gpa, .{ .page_size = 4096, .auto_vacuum = av, .cache_size = 10 }, gpa);
        defer env.deinit();
        const p = try env.root.branch(.{});
        defer p.close() catch unreachable;
        const conn = try p.open(.{ .cache_size = 10 });
        defer sql.close(conn);
        try sql.exec(conn, "UPDATE t1 SET a = a * 2 WHERE id % 4 = 0");
        const before = try p.snapshot();
        defer before.release();
        const ro = try before.open();
        defer sql.close(ro);
        const pc0 = p.overlay.bounds().page_count;

        // Growth, with spills: the file grows inside the transaction.
        try sql.exec(conn, "BEGIN; WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 2000) " ++
            "INSERT INTO t1(a, b, c) SELECT i, printf('g%d', i), zeroblob(500) FROM r");
        try testing.expect(p.overlay.bounds().page_count > pc0);
        try sql.exec(conn, "ROLLBACK");
        try testing.expectEqual(pc0, p.overlay.bounds().page_count);
        if (try dt.compareState(gpa, ro, conn)) |m| {
            defer gpa.free(m);
            std.debug.print("after the growth ROLLBACK: {s}\n", .{m});
            return error.TestUnexpectedResult;
        }

        // Shrinking: DELETE (and incremental_vacuum) inside the transaction.
        try sql.exec(conn, "BEGIN; DELETE FROM t1 WHERE id > 50");
        if (av == .incremental) try sql.exec(conn, "PRAGMA incremental_vacuum");
        const pc_in = try sql.scalar(gpa, conn, "PRAGMA page_count");
        defer gpa.free(pc_in);
        try sql.exec(conn, "ROLLBACK");
        try testing.expectEqual(pc0, p.overlay.bounds().page_count);
        const pc_after = try sql.scalar(gpa, conn, "PRAGMA page_count");
        defer gpa.free(pc_after);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{pc0}), pc_after);
        if (av == .incremental) try testing.expect(!std.mem.eql(u8, pc_in, pc_after));
        if (try dt.compareState(gpa, ro, conn)) |m| {
            defer gpa.free(m);
            std.debug.print("after the shrink ROLLBACK: {s}\n", .{m});
            return error.TestUnexpectedResult;
        }
    }
}
