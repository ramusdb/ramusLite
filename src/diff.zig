//! `ramus_diff` and `ramus_diff_tables`: which pages, and which schema objects,
//! differ between two snapshots of the same db.
//!
//! `pages` reports exactly the pages whose bytes differ between the two
//! flattened files: every pgno in 1..max(page_count) that is past one side's
//! end, or whose contents differ. Candidates are the pages the page table's
//! `diff` lists (pages held by at least one side with different views) plus
//! the ranges where the bounds alone make the views differ (one side reads
//! the base, the other zeros, after a truncation; past one side's end). Each
//! candidate inside both files is compared by content, so a page written back
//! with its original bytes is not reported.
//!
//! `tables` maps those pages to schema objects with `dbstat` on a read-only
//! connection to each snapshot, because a page can belong to different objects
//! on the two sides (freed in one, reused in the other). On each side a page is
//! classified as: a b-tree page of a table or index (its name and type), an
//! overflow page (its owner's name, type "overflow"), a freelist trunk or leaf
//! (found by walking the freelist), a pointer-map page (by position, in
//! auto_vacuum databases), or "other" (the lock-byte page, a page nothing
//! claims, or page 1 when only its 100-byte header differs: every commit bumps
//! the change counter there). A page counts once for every distinct object it belongs to on
//! either side. `dbstat` reads every page of both snapshots: the cost is
//! measured in step 4's report (test 5).

const std = @import("std");
const Allocator = std.mem.Allocator;
const pagetable = @import("pagetable.zig");
const ramus = @import("ramus.zig");
const vfs = @import("vfs.zig");
const c = @import("sqlite.zig").c;

const Snapshot = ramus.Snapshot;
const Error = ramus.Error;
const fail = ramus.fail;

pub const Bounds = struct {
    a: pagetable.Bounds,
    b: pagetable.Bounds,
};

/// Calls `onPage(context, pgno)` in ascending order for every page whose bytes
/// differ between `a` and `b` (see the module documentation). Thread-safe.
pub fn pages(a: *Snapshot, b: *Snapshot, context: anytype, comptime onPage: fn (@TypeOf(context), u32) void) Error!Bounds {
    try a.db.checkProcess();
    try b.db.checkProcess();
    const gpa = a.db.backing;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    const bounds = try collect(gpa, a, b, &list);
    for (list.items) |pgno| onPage(context, pgno);
    return bounds;
}

/// Calls `onObject(context, name, type, pages)` for every object (see the
/// module documentation) that at least one differing page belongs to, sorted
/// by type, then name. For "freelist", "ptrmap" and "other" the name is "".
/// Thread-safe.
pub fn tables(
    a: *Snapshot,
    b: *Snapshot,
    context: anytype,
    comptime onObject: fn (@TypeOf(context), name: [:0]const u8, kind: [:0]const u8, pages: u32) void,
) Error!void {
    try a.db.checkProcess();
    try b.db.checkProcess();
    var arena_state: std.heap.ArenaAllocator = .init(a.db.backing);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var list: std.ArrayList(u32) = .empty;
    _ = try collect(arena, a, b, &list);
    const differing = list.items;
    if (differing.len == 0) return;

    var objects: Objects = .{ .arena = arena };
    const owner_a = try arena.alloc(Pair, differing.len);
    const owner_b = try arena.alloc(Pair, differing.len);
    try classify(arena, a, differing, owner_a, &objects);
    try classify(arena, b, differing, owner_b, &objects);
    if (differing[0] == 1 and try headerOnly(arena, a, b)) {
        // Every commit bumps the change counter in the header: that alone is
        // not a change of sqlite_schema.
        const other = try objects.intern("", kind_other);
        owner_a[0] = .{ .first = other };
        owner_b[0] = .{ .first = other };
    }

    const counts = try arena.alloc(u32, objects.list.items.len);
    @memset(counts, 0);
    for (owner_a, owner_b) |pa, pb| {
        // Distinct objects of this page on both sides (at most four ids).
        var seen: [4]u32 = undefined;
        var n: usize = 0;
        for ([_]u32{ pa.first, pa.second, pb.first, pb.second }) |id| {
            if (id == none) continue;
            if (std.mem.indexOfScalar(u32, seen[0..n], id) != null) continue;
            seen[n] = id;
            n += 1;
            counts[id] += 1;
        }
    }

    const order = try arena.alloc(u32, objects.list.items.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, &objects, Objects.lessThan);
    for (order) |id| {
        if (counts[id] == 0) continue;
        const obj = objects.list.items[id];
        onObject(context, obj.name, obj.kind, counts[id]);
    }
}

// --- page diff ---------------------------------------------------------------------

/// Appends to `out`, ascending, every page whose bytes differ.
fn collect(gpa: Allocator, a: *Snapshot, b: *Snapshot, out: *std.ArrayList(u32)) Error!Bounds {
    if (a.db != b.db) return fail(error.Misuse, "diff of snapshots of two different databases", .{});
    const db = a.db;
    const oa = a.tree.overlay();
    const ob = b.tree.overlay();

    var cand: std.ArrayList(u32) = .empty;
    defer cand.deinit(gpa);
    const Ctx = struct {
        gpa: Allocator,
        list: *std.ArrayList(u32),
        fn on(ctx: *@This(), e: pagetable.DiffEntry) anyerror!void {
            try ctx.list.append(ctx.gpa, e.pgno);
        }
    };
    var ctx: Ctx = .{ .gpa = gpa, .list = &cand };
    const summary = pagetable.Overlay.diff(oa, ob, &ctx, Ctx.on) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        unreachable; // the callback fails only with OutOfMemory
    };
    const ba = summary.a;
    const bb = summary.b;

    const min_pc: u64 = @min(ba.page_count, bb.page_count);
    const max_pc: u64 = @max(ba.page_count, bb.page_count);
    // Pages one side reads from the base and the other as zeros (unless held).
    const r1_end: u64 = @min(@max(ba.base_limit, bb.base_limit), min_pc);
    var r1: u64 = @as(u64, @min(ba.base_limit, bb.base_limit)) + 1;
    // Pages past the shorter side's end: always different.
    var r2: u64 = min_pc + 1;

    const buf = try gpa.alloc(u8, 2 * @as(usize, db.page_size));
    defer gpa.free(buf);
    const buf_a = buf[0..db.page_size];
    const buf_b = buf[db.page_size..];

    var i: usize = 0;
    while (true) {
        var next: u64 = std.math.maxInt(u64);
        if (i < cand.items.len) next = cand.items[i];
        if (r1 <= r1_end) next = @min(next, r1);
        if (r2 <= max_pc) next = @min(next, r2);
        if (next == std.math.maxInt(u64)) break;
        if (i < cand.items.len and cand.items[i] == next) i += 1;
        if (r1 <= r1_end and r1 == next) r1 += 1;
        if (r2 <= max_pc and r2 == next) r2 += 1;

        const pgno: u32 = @intCast(next);
        const differs = next > min_pc or !try sameBytes(db, oa.get(pgno), ob.get(pgno), pgno, buf_a, buf_b);
        if (differs) try out.append(gpa, pgno);
    }
    return .{ .a = ba, .b = bb };
}

fn sameBytes(db: *const ramus.Db, la: pagetable.Lookup, lb: pagetable.Lookup, pgno: u32, buf_a: []u8, buf_b: []u8) Error!bool {
    if (la == .eof or lb == .eof) return la == .eof and lb == .eof;
    if (la.eql(lb) and la != .page) return true; // base/base or zero/zero
    const x = try bytesOf(db, la, pgno, buf_a);
    const y = try bytesOf(db, lb, pgno, buf_b);
    return std.mem.eql(u8, x, y);
}

fn bytesOf(db: *const ramus.Db, l: pagetable.Lookup, pgno: u32, buf: []u8) Error![]const u8 {
    return switch (l) {
        .page => |p| p,
        .zero => blk: {
            @memset(buf, 0);
            break :blk buf;
        },
        .base => blk: {
            db.readBase(buf, @as(u64, pgno - 1) * db.page_size) catch
                return fail(error.Io, "diff: reading base page {d} of {s} failed", .{ pgno, db.path });
            break :blk buf;
        },
        .eof => unreachable,
    };
}

// --- table mapping -------------------------------------------------------------------

const none = std.math.maxInt(u32);

/// A page's object ids on one side: a b-tree or overflow page has one; a page
/// listed twice (never in a sound file) keeps the first two.
const Pair = struct {
    first: u32 = none,
    second: u32 = none,

    fn add(p: *Pair, id: u32) void {
        if (p.first == none) p.first = id else if (p.first != id and p.second == none) p.second = id;
    }
    fn isEmpty(p: Pair) bool {
        return p.first == none;
    }
};

const Object = struct { name: [:0]const u8, kind: [:0]const u8 };

const Objects = struct {
    arena: Allocator,
    list: std.ArrayList(Object) = .empty,

    fn intern(o: *Objects, name: []const u8, kind: [:0]const u8) Error!u32 {
        for (o.list.items, 0..) |obj, i| {
            if (obj.kind.ptr == kind.ptr and std.mem.eql(u8, obj.name, name)) return @intCast(i);
        }
        try o.list.append(o.arena, .{ .name = try o.arena.dupeSentinel(u8, name, 0), .kind = kind });
        return @intCast(o.list.items.len - 1);
    }

    fn lessThan(o: *const Objects, x: u32, y: u32) bool {
        const a = o.list.items[x];
        const b = o.list.items[y];
        const ka = kindRank(a.kind);
        const kb = kindRank(b.kind);
        if (ka != kb) return ka < kb;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

const kind_table: [:0]const u8 = "table";
const kind_index: [:0]const u8 = "index";
const kind_overflow: [:0]const u8 = "overflow";
const kind_freelist: [:0]const u8 = "freelist";
const kind_ptrmap: [:0]const u8 = "ptrmap";
const kind_other: [:0]const u8 = "other";

fn kindRank(kind: [:0]const u8) u8 {
    const kinds = [_][:0]const u8{ kind_table, kind_index, kind_overflow, kind_freelist, kind_ptrmap, kind_other };
    for (kinds, 0..) |k, i| if (k.ptr == kind.ptr) return @intCast(i);
    unreachable;
}

/// Whether page 1 of `a` and `b` differs only in the 100-byte database header.
fn headerOnly(arena: Allocator, a: *Snapshot, b: *Snapshot) Error!bool {
    const ps = a.db.page_size;
    const pa = try arena.alloc(u8, ps);
    const pb = try arena.alloc(u8, ps);
    if (vfs.readView(a.db, a.tree.overlay(), pa, 0) != c.SQLITE_OK or vfs.readView(b.db, b.tree.overlay(), pb, 0) != c.SQLITE_OK)
        return fail(error.Io, "diff_tables: cannot read page 1", .{});
    return std.mem.eql(u8, pa[100..], pb[100..]);
}

/// Fills `owner[i]` with the objects page `differing[i]` belongs to in `s`
/// (empty for pages past its end).
fn classify(arena: Allocator, s: *Snapshot, differing: []const u32, owner: []Pair, objects: *Objects) Error!void {
    @memset(owner, .{});
    const ov = s.tree.overlay();
    const page_count = ov.bounds().page_count;
    if (page_count == 0) return;
    const db = s.db;

    const conn = try s.open();
    defer _ = c.sqlite3_close(conn);

    // name -> "table" / "index"
    var kinds: std.StringHashMapUnmanaged([:0]const u8) = .empty;
    {
        const stmt = try prepare(conn, "SELECT name, type FROM sqlite_schema WHERE type IN ('table', 'index')");
        defer _ = c.sqlite3_finalize(stmt);
        while (try step(conn, stmt)) {
            const name = try arena.dupe(u8, columnText(stmt, 0));
            const kind = if (std.mem.eql(u8, columnText(stmt, 1), "index")) kind_index else kind_table;
            try kinds.put(arena, name, kind);
        }
    }
    {
        const stmt = try prepare(conn, "SELECT name, pageno, pagetype FROM dbstat");
        defer _ = c.sqlite3_finalize(stmt);
        while (try step(conn, stmt)) {
            const pgno = c.sqlite3_column_int64(stmt, 1);
            const i = find(differing, pgno) orelse continue;
            const name = columnText(stmt, 0);
            const kind = if (std.mem.eql(u8, columnText(stmt, 2), "overflow"))
                kind_overflow
            else
                kinds.get(name) orelse kind_table; // sqlite_schema itself
            owner[i].add(try objects.intern(name, kind));
        }
    }

    // Header fields, read through the snapshot's own view.
    var hdr: [100]u8 = undefined;
    if (vfs.readView(db, ov, &hdr, 0) != c.SQLITE_OK) return fail(error.Io, "diff_tables: cannot read page 1", .{});
    const usable: u32 = db.page_size - hdr[20];
    const auto_vacuum = std.mem.readInt(u32, hdr[52..56], .big) != 0;

    // Freelist: trunk pages hold the next trunk, a leaf count and the leaves.
    const freelist_id = try objects.intern("", kind_freelist);
    const page = try arena.alloc(u8, db.page_size);
    var trunk = std.mem.readInt(u32, hdr[32..36], .big);
    var guard: u32 = 0;
    while (trunk != 0 and trunk <= page_count and guard < page_count) : (guard += 1) {
        if (find(differing, trunk)) |i| owner[i].add(freelist_id);
        if (vfs.readView(db, ov, page, @as(u64, trunk - 1) * db.page_size) != c.SQLITE_OK)
            return fail(error.Io, "diff_tables: cannot read freelist page {d}", .{trunk});
        const leaves = @min(std.mem.readInt(u32, page[4..8], .big), usable / 4 - 2);
        for (0..leaves) |k| {
            const leaf = std.mem.readInt(u32, page[8 + 4 * k ..][0..4], .big);
            if (find(differing, leaf)) |i| owner[i].add(freelist_id);
        }
        trunk = std.mem.readInt(u32, page[0..4], .big);
    }

    // Whatever is left: pointer-map pages, the lock-byte page, anything else.
    const lock_page: u64 = 1073741824 / db.page_size + 1; // PENDING_BYTE
    for (differing, owner) |pgno, *o| {
        if (pgno > page_count or !o.isEmpty()) continue;
        const kind = if (auto_vacuum and pgno != lock_page and isPtrmapPage(pgno, usable, lock_page)) kind_ptrmap else kind_other;
        o.add(try objects.intern("", kind));
    }
}

/// SQLite's PTRMAP_PAGENO(pgno) == pgno.
fn isPtrmapPage(pgno: u32, usable: u32, lock_page: u64) bool {
    if (pgno < 2) return false;
    const per_map: u64 = usable / 5 + 1;
    var map: u64 = ((pgno - 2) / per_map) * per_map + 2;
    if (map == lock_page) map += 1;
    return map == pgno;
}

fn find(sorted: []const u32, pgno: i64) ?usize {
    if (pgno <= 0 or pgno > std.math.maxInt(u32)) return null;
    const key: u32 = @intCast(pgno);
    return std.sort.binarySearch(u32, sorted, key, struct {
        fn order(k: u32, x: u32) std.math.Order {
            return std.math.order(k, x);
        }
    }.order);
}

fn prepare(conn: *c.sqlite3, sql: [:0]const u8) Error!*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn, sql, -1, &stmt, null) != c.SQLITE_OK)
        return fail(error.Io, "diff_tables: {s}: {s}", .{ sql, c.sqlite3_errmsg(conn) });
    return stmt.?;
}

fn step(conn: *c.sqlite3, stmt: *c.sqlite3_stmt) Error!bool {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        c.SQLITE_NOMEM => error.OutOfMemory,
        else => fail(error.Io, "diff_tables: {s}", .{c.sqlite3_errmsg(conn)}),
    };
}

fn columnText(stmt: *c.sqlite3_stmt, col: c_int) []const u8 {
    const p = c.sqlite3_column_text(stmt, col) orelse return "";
    return p[0..@intCast(c.sqlite3_column_bytes(stmt, col))];
}
