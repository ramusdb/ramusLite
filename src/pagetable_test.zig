//! Tests for `pagetable.zig`.
//!
//! 1. Model-based: random operations (put, getMut + modify, get, truncate, fork,
//!    deinit of a branch, diff) over up to 8 live branches, compared with a naive
//!    model (`std.AutoHashMap(u32, []u8)` + bounds per branch) after every
//!    operation. After every operation it also checks
//!      * every branch's full contents and bounds (iteration order, `get`);
//!      * `pagetable.verify`: reference counts equal the references found, the
//!        trees are canonical, and the bytes reachable equal the bytes the
//!        overlays' allocator has outstanding (no leak, no premature free);
//!      * witnesses: every branch the operation did not write keeps the very same
//!        physical state (`physicalDigest`), even if its `get` would look right.
//!    A run is a pure function of its seed. On failure the seed is printed, the
//!    operation list is shrunk to a minimal failing sequence and printed.
//!    `zig build test -Dseed=N` replays one seed; `-Dseeds`, `-Dops` size the run.
//!    The same harness is driven by `std.testing.fuzz` (`zig build test --fuzz`).
//! 2. Leaks: everything runs on `std.testing.allocator`; the harness also checks
//!    that the overlays' allocations drop to zero after the last `deinit`.
//! 3. Isolation, including fork-of-fork chains of depth 100.
//! 4. Boundaries: pgno 1, 2^18, 2^24, 4294967294, height growth and lowering,
//!    truncate to 0, truncate then extend, diff of identical branches, diff after
//!    truncate. Plus allocation-failure atomicity.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pt = @import("pagetable.zig");
const Overlay = pt.Overlay;
const Lookup = pt.Lookup;
const Counting = @import("counting_allocator.zig");
const test_options = @import("test_options");

// --- page contents ---------------------------------------------------------------------

/// The base file's page `pgno` (deterministic).
fn baseContent(pgno: u32, buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate((pgno *% 2654435761) >> 7 ^ @as(u32, @truncate(i)) *% 13);
}

fn fillPattern(val: u32, buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate(val *% 31 +% @as(u32, @truncate(i)) *% 7);
    std.mem.writeInt(u32, buf[0..4], val, .little);
}

/// A small in-place modification, so getMut must preserve the rest of the page.
fn modify(buf: []u8, val: u32) void {
    const off = val % @as(u32, @intCast(buf.len - 4));
    std.mem.writeInt(u32, buf[off..][0..4], val ^ 0x5a5a5a5a, .little);
}

// --- model -----------------------------------------------------------------------------

const Model = struct {
    gpa: Allocator,
    pages: std.AutoHashMap(u32, []u8),
    page_count: u32,
    base_limit: u32,

    fn init(gpa: Allocator, base_pages: u32) Model {
        return .{ .gpa = gpa, .pages = .init(gpa), .page_count = base_pages, .base_limit = base_pages };
    }

    fn deinit(m: *Model) void {
        var it = m.pages.valueIterator();
        while (it.next()) |v| m.gpa.free(v.*);
        m.pages.deinit();
    }

    fn clone(m: *const Model) !Model {
        var c: Model = .init(m.gpa, 0);
        errdefer c.deinit();
        c.page_count = m.page_count;
        c.base_limit = m.base_limit;
        var it = m.pages.iterator();
        while (it.next()) |e| {
            const copy = try m.gpa.dupe(u8, e.value_ptr.*);
            errdefer m.gpa.free(copy);
            try c.pages.put(e.key_ptr.*, copy);
        }
        return c;
    }

    fn view(m: *const Model, pgno: u32) Lookup {
        if (pgno > m.page_count) return .eof;
        if (m.pages.get(pgno)) |p| return .{ .page = p };
        return if (pgno <= m.base_limit) .base else .zero;
    }

    fn put(m: *Model, pgno: u32, data: []const u8) !void {
        const copy = try m.gpa.dupe(u8, data);
        errdefer m.gpa.free(copy);
        if (try m.pages.fetchPut(pgno, copy)) |old| m.gpa.free(old.value);
        if (pgno > m.page_count) m.page_count = pgno;
    }

    fn truncate(m: *Model, n: u32) !void {
        if (n >= m.page_count) {
            m.page_count = n;
            return;
        }
        var doomed: std.ArrayList(u32) = .empty;
        defer doomed.deinit(m.gpa);
        var it = m.pages.keyIterator();
        while (it.next()) |k| if (k.* > n) try doomed.append(m.gpa, k.*);
        for (doomed.items) |k| m.gpa.free(m.pages.fetchRemove(k).?.value);
        m.page_count = n;
        m.base_limit = @min(m.base_limit, n);
    }

    fn sortedKeys(m: *const Model, gpa: Allocator) ![]u32 {
        const keys = try gpa.alloc(u32, m.pages.count());
        var it = m.pages.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) keys[i] = k.*;
        std.mem.sort(u32, keys, {}, std.sort.asc(u32));
        return keys;
    }
};

// --- operations ------------------------------------------------------------------------

const max_slots = 8;

const Scenario = struct {
    page_size: u32,
    base_pages: u32,
};

const Op = union(enum) {
    put: struct { slot: u8, pgno: u32, val: u32 },
    mut: struct { slot: u8, pgno: u32, val: u32 },
    get: struct { slot: u8, pgno: u32 },
    truncate: struct { slot: u8, n: u32 },
    fork: struct { from: u8, to: u8 },
    drop: struct { slot: u8 },
    diff: struct { a: u8, b: u8 },

    pub fn format(op: Op, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (op) {
            .put => |o| try w.print("put   slot={d} pgno={d} val={d}", .{ o.slot, o.pgno, o.val }),
            .mut => |o| try w.print("mut   slot={d} pgno={d} val={d}", .{ o.slot, o.pgno, o.val }),
            .get => |o| try w.print("get   slot={d} pgno={d}", .{ o.slot, o.pgno }),
            .truncate => |o| try w.print("trunc slot={d} n={d}", .{ o.slot, o.n }),
            .fork => |o| try w.print("fork  {d} -> {d}", .{ o.from, o.to }),
            .drop => |o| try w.print("drop  slot={d}", .{o.slot}),
            .diff => |o| try w.print("diff  {d} vs {d}", .{ o.a, o.b }),
        }
    }

    /// The slot whose physical state the operation may change.
    fn writes(op: Op) ?u8 {
        return switch (op) {
            .put => |o| o.slot,
            .mut => |o| o.slot,
            .truncate => |o| o.slot,
            .drop => |o| o.slot,
            .get, .fork, .diff => null,
        };
    }
};

// --- harness ---------------------------------------------------------------------------

const Harness = struct {
    gpa: Allocator,
    counting: Counting,
    sc: Scenario,
    ovs: [max_slots]?Overlay,
    models: [max_slots]?Model,
    scratch: []u8,
    quiet: bool,
    step: usize = 0,

    /// In place: the overlays keep a pointer to `counting`.
    fn init(h: *Harness, gpa: Allocator, sc: Scenario, quiet: bool) !void {
        h.* = .{
            .gpa = gpa,
            .counting = .init(gpa),
            .sc = sc,
            .ovs = @splat(null),
            .models = @splat(null),
            .scratch = try gpa.alloc(u8, sc.page_size),
            .quiet = quiet,
        };
        h.ovs[0] = try Overlay.init(h.counting.allocator(), sc.page_size, sc.base_pages);
        h.models[0] = .init(gpa, sc.base_pages);
    }

    fn deinit(h: *Harness) void {
        for (&h.ovs, &h.models) |*o, *m| {
            if (o.*) |*ov| ov.deinit();
            if (m.*) |*md| md.deinit();
            o.* = null;
            m.* = null;
        }
        h.gpa.free(h.scratch);
    }

    fn fail(h: *const Harness, comptime fmt: []const u8, args: anytype) error{ModelMismatch} {
        if (!h.quiet) std.debug.print("step {d}: " ++ fmt ++ "\n", .{h.step} ++ args);
        return error.ModelMismatch;
    }

    fn live(h: *const Harness, slot: u8) bool {
        return slot < max_slots and h.ovs[slot] != null;
    }

    fn apply(h: *Harness, op: Op) !void {
        var before: [max_slots]?u64 = @splat(null);
        for (h.ovs, 0..) |o, i| {
            if (o) |*ov| before[i] = ov.physicalDigest();
        }

        switch (op) {
            .put => |o| {
                if (!h.live(o.slot)) return;
                fillPattern(o.val, h.scratch);
                try h.ovs[o.slot].?.put(o.pgno, h.scratch);
                try h.models[o.slot].?.put(o.pgno, h.scratch);
            },
            .mut => |o| try h.applyMut(o.slot, o.pgno, o.val),
            .get => |o| {
                if (!h.live(o.slot)) return;
                try h.expectView(o.slot, o.pgno);
            },
            .truncate => |o| {
                if (!h.live(o.slot)) return;
                try h.ovs[o.slot].?.truncate(o.n);
                try h.models[o.slot].?.truncate(o.n);
            },
            .fork => |o| {
                if (!h.live(o.from) or o.to >= max_slots or h.ovs[o.to] != null) return;
                h.models[o.to] = try h.models[o.from].?.clone();
                h.ovs[o.to] = h.ovs[o.from].?.fork();
            },
            .drop => |o| {
                if (!h.live(o.slot)) return;
                h.ovs[o.slot].?.deinit();
                h.models[o.slot].?.deinit();
                h.ovs[o.slot] = null;
                h.models[o.slot] = null;
            },
            .diff => |o| {
                if (!h.live(o.a) or !h.live(o.b)) return;
                try h.checkDiff(o.a, o.b);
            },
        }

        try h.checkAll();
        const written = op.writes();
        for (h.ovs, 0..) |o, i| {
            const ov = if (o) |*v| v else continue;
            if (written != null and written.? == i) continue;
            const was = before[i] orelse continue; // a fork target is new
            if (ov.physicalDigest() != was) return h.fail("{f}: slot {d} changed physically", .{ op, i });
        }
    }

    fn applyMut(h: *Harness, slot: u8, pgno: u32, val: u32) !void {
        if (!h.live(slot)) return;
        const ov = &h.ovs[slot].?;
        const model = &h.models[slot].?;
        const expected = model.view(pgno);
        const m = try ov.getMut(pgno);
        ov.checkMut(m);
        const buf = h.scratch;
        switch (expected) {
            .page => |bytes| {
                if (m.created) return h.fail("mut pgno={d}: created, but the model holds the page", .{pgno});
                if (!std.mem.eql(u8, m.data, bytes)) return h.fail("mut pgno={d}: wrong contents", .{pgno});
                @memcpy(buf, bytes);
            },
            .base, .zero, .eof => {
                if (!m.created) return h.fail("mut pgno={d}: not created, model: {t}", .{ pgno, expected });
                const want: pt.Prior = switch (expected) {
                    .base => .base,
                    .zero => .zero,
                    .eof => .eof,
                    .page => unreachable,
                };
                if (m.prior != want) return h.fail("mut pgno={d}: prior {?t}, model {t}", .{ pgno, m.prior, want });
                if (want == .base) baseContent(pgno, buf) else @memset(buf, 0);
                @memcpy(m.data, buf);
            },
        }
        modify(m.data, val);
        modify(buf, val);
        try model.put(pgno, buf);
    }

    fn expectView(h: *const Harness, slot: usize, pgno: u32) !void {
        const got = h.ovs[slot].?.get(pgno);
        const want = h.models[slot].?.view(pgno);
        if (!got.eql(want)) return h.fail("slot {d} pgno {d}: got {t}, model {t}", .{ slot, pgno, got, want });
    }

    fn checkAll(h: *Harness) !void {
        var list: [max_slots]*const Overlay = undefined;
        var n: usize = 0;
        for (&h.ovs, 0..) |*o, i| {
            if (o.*) |*ov| {
                list[n] = ov;
                n += 1;
                try h.checkSlot(i);
            }
        }
        const report = pt.verify(h.gpa, list[0..n]) catch |err| return h.fail("verify: {t}", .{err});
        if (report.reachable_bytes != h.counting.liveBytes())
            return h.fail("reachable {d} bytes, allocated {d}", .{ report.reachable_bytes, h.counting.liveBytes() });
    }

    fn checkSlot(h: *const Harness, slot: usize) !void {
        const ov = &h.ovs[slot].?;
        const model = &h.models[slot].?;
        if (ov.page_count != model.page_count or ov.base_limit != model.base_limit)
            return h.fail("slot {d}: bounds {d}/{d}, model {d}/{d}", .{ slot, ov.page_count, ov.base_limit, model.page_count, model.base_limit });
        var it = ov.iterate();
        var seen: usize = 0;
        var prev: u32 = 0;
        while (it.next()) |e| {
            if (e.pgno <= prev) return h.fail("slot {d}: iteration not ascending at {d}", .{ slot, e.pgno });
            prev = e.pgno;
            const want = model.pages.get(e.pgno) orelse return h.fail("slot {d}: extra page {d}", .{ slot, e.pgno });
            if (!std.mem.eql(u8, e.data, want)) return h.fail("slot {d}: page {d} differs", .{ slot, e.pgno });
            seen += 1;
        }
        if (seen != model.pages.count()) return h.fail("slot {d}: {d} pages, model {d}", .{ slot, seen, model.pages.count() });
        // `get` on the bounds and around them.
        const probes = [_]u32{ 1, 2, model.base_limit, model.base_limit +| 1, model.page_count, model.page_count +| 1, pt.max_pgno };
        for (probes) |p| if (p != 0 and p <= pt.max_pgno) try h.expectView(slot, p);
    }

    fn checkDiff(h: *Harness, a: u8, b: u8) !void {
        const Collector = struct {
            gpa: Allocator,
            list: std.ArrayList(pt.DiffEntry) = .empty,
            fn onPage(c: *@This(), e: pt.DiffEntry) anyerror!void {
                try c.list.append(c.gpa, e);
            }
        };
        var col: Collector = .{ .gpa = h.gpa };
        defer col.list.deinit(h.gpa);
        const oa = &h.ovs[a].?;
        const ob = &h.ovs[b].?;
        const summary = try Overlay.diff(oa, ob, &col, Collector.onPage);

        const ma = &h.models[a].?;
        const mb = &h.models[b].?;
        if (summary.a.page_count != ma.page_count or summary.b.base_limit != mb.base_limit)
            return h.fail("diff {d} {d}: wrong bounds", .{ a, b });
        if (summary.reported != col.list.items.len) return h.fail("diff: reported count", .{});

        // Expected: pages either model holds, whose views differ, ascending.
        var keys: std.AutoHashMap(u32, void) = .init(h.gpa);
        defer keys.deinit();
        for ([_]*const Model{ ma, mb }) |m| {
            var it = m.pages.keyIterator();
            while (it.next()) |k| try keys.put(k.*, {});
        }
        var sorted: std.ArrayList(u32) = .empty;
        defer sorted.deinit(h.gpa);
        var kit = keys.keyIterator();
        while (kit.next()) |k| try sorted.append(h.gpa, k.*);
        std.mem.sort(u32, sorted.items, {}, std.sort.asc(u32));

        var i: usize = 0;
        for (sorted.items) |p| {
            const va = ma.view(p);
            const vb = mb.view(p);
            if (va.eql(vb)) continue;
            if (i >= col.list.items.len) return h.fail("diff {d} {d}: missing pgno {d}", .{ a, b, p });
            const e = col.list.items[i];
            if (e.pgno != p) return h.fail("diff {d} {d}: got pgno {d}, expected {d}", .{ a, b, e.pgno, p });
            if (!e.a.eql(va) or !e.b.eql(vb)) return h.fail("diff {d} {d}: pgno {d} wrong views", .{ a, b, p });
            i += 1;
        }
        if (i != col.list.items.len) return h.fail("diff {d} {d}: {d} extra entries (first pgno {d})", .{ a, b, col.list.items.len - i, col.list.items[i].pgno });
    }
};

// --- generation ------------------------------------------------------------------------

/// Where random choices come from: a seeded PRNG or the fuzzer.
const Source = union(enum) {
    prng: std.Random,
    smith: *testing.Smith,

    fn below(s: Source, n: u32) u32 {
        std.debug.assert(n > 0);
        return switch (s) {
            .prng => |r| r.uintLessThan(u32, n),
            .smith => |sm| sm.valueRangeLessThan(u32, 0, n),
        };
    }
};

const special_pgnos = [_]u32{
    1,           2,      63,     64,       65,       4095,     4096,    4097,
    262143,      262144, 262145, 16777215, 16777216, 16777217, 1 << 30, 4294967293,
    pt.max_pgno,
};

const Gen = struct {
    src: Source,
    /// Most page numbers are in 1..range.
    range: u32,

    fn scenario(src: Source) Scenario {
        const sizes = [_]u32{ 512, 512, 1024, 4096 };
        return .{ .page_size = sizes[src.below(sizes.len)], .base_pages = src.below(120) };
    }

    fn liveSlot(g: *Gen, h: *const Harness) ?u8 {
        var live: [max_slots]u8 = undefined;
        var n: u32 = 0;
        for (h.ovs, 0..) |o, i| if (o != null) {
            live[n] = @intCast(i);
            n += 1;
        };
        if (n == 0) return null;
        return live[g.src.below(n)];
    }

    fn freeSlot(h: *const Harness) ?u8 {
        for (h.ovs, 0..) |o, i| if (o == null) return @intCast(i);
        return null;
    }

    fn liveCount(h: *const Harness) usize {
        var n: usize = 0;
        for (h.ovs) |o| n += @intFromBool(o != null);
        return n;
    }

    fn pgno(g: *Gen, h: *const Harness, slot: u8) u32 {
        const pc = h.models[slot].?.page_count;
        const r = g.src.below(100);
        if (r < 60) return 1 + g.src.below(g.range);
        if (r < 75) {
            const near: u64 = @as(u64, pc) + g.src.below(5);
            return @intCast(std.math.clamp(near, 3, @as(u64, pt.max_pgno) + 2) - 2);
        }
        if (r < 88) return special_pgnos[g.src.below(special_pgnos.len)];
        return 1 + g.src.below(g.range * 8);
    }

    fn next(g: *Gen, h: *const Harness) Op {
        const slot = g.liveSlot(h).?;
        const r = g.src.below(100);
        const val = g.src.below(std.math.maxInt(u32));
        if (r < 25) return .{ .put = .{ .slot = slot, .pgno = g.pgno(h, slot), .val = val } };
        if (r < 50) return .{ .mut = .{ .slot = slot, .pgno = g.pgno(h, slot), .val = val } };
        if (r < 58) return .{ .get = .{ .slot = slot, .pgno = g.pgno(h, slot) } };
        if (r < 67) {
            const pc = h.models[slot].?.page_count;
            const t = g.src.below(100);
            const n: u32 = if (t < 15) 0 else if (t < 55) g.src.below(pc +| 1) else if (t < 85) g.src.below(g.range) else pc +| g.src.below(10);
            return .{ .truncate = .{ .slot = slot, .n = @min(n, pt.max_pgno) } };
        }
        if (r < 80) {
            if (freeSlot(h)) |to| return .{ .fork = .{ .from = slot, .to = to } };
        }
        if (r < 88 and liveCount(h) > 1) return .{ .drop = .{ .slot = slot } };
        return .{ .diff = .{ .a = slot, .b = g.liveSlot(h).? } };
    }
};

// --- running, replaying, shrinking -----------------------------------------------------

fn replay(gpa: Allocator, sc: Scenario, ops: []const Op, quiet: bool) !void {
    var h: Harness = undefined;
    try h.init(gpa, sc, quiet);
    var done = false;
    defer if (!done) h.deinit();
    for (ops, 0..) |op, i| {
        h.step = i;
        try h.apply(op);
    }
    done = true;
    h.deinit();
    if (h.counting.liveBytes() != 0) {
        if (!quiet) std.debug.print("leak: {d} bytes after deinit of every branch\n", .{h.counting.liveBytes()});
        return error.Leak;
    }
}

fn scenarioFor(seed: u64) Scenario {
    var prng: std.Random.DefaultPrng = .init(seed);
    return Gen.scenario(.{ .prng = prng.random() });
}

/// Generates and runs `n_ops` operations for `seed`, recording them in `ops`.
fn runSeed(gpa: Allocator, seed: u64, n_ops: usize, ops: *std.ArrayList(Op)) !void {
    const sc = scenarioFor(seed);
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    var gen: Gen = .{ .src = .{ .prng = prng.random() }, .range = 20 + @as(u32, @intCast(seed % 180)) };

    var h: Harness = undefined;
    try h.init(gpa, sc, true);
    var done = false;
    defer if (!done) h.deinit();
    for (0..n_ops) |i| {
        h.step = i;
        const op = gen.next(&h);
        try ops.append(gpa, op);
        try h.apply(op);
    }
    done = true;
    h.deinit();
    if (h.counting.liveBytes() != 0) return error.Leak;
}

/// Removes chunks of operations while the run still fails.
fn shrink(gpa: Allocator, sc: Scenario, ops: *std.ArrayList(Op)) !void {
    var candidate: std.ArrayList(Op) = .empty;
    defer candidate.deinit(gpa);
    var chunk = @max(ops.items.len / 2, 1);
    while (true) {
        var i: usize = 0;
        var removed_any = false;
        while (i < ops.items.len) {
            const end = @min(i + chunk, ops.items.len);
            candidate.clearRetainingCapacity();
            try candidate.appendSlice(gpa, ops.items[0..i]);
            try candidate.appendSlice(gpa, ops.items[end..]);
            if (replay(gpa, sc, candidate.items, true)) |_| {
                i = end;
            } else |_| {
                ops.clearRetainingCapacity();
                try ops.appendSlice(gpa, candidate.items);
                removed_any = true;
            }
        }
        if (chunk == 1 and !removed_any) break;
        chunk = @max(chunk / 2, 1);
    }
}

fn reportFailure(gpa: Allocator, seed: u64, err: anyerror, ops: *std.ArrayList(Op)) void {
    const sc = scenarioFor(seed);
    std.debug.print(
        "\nmodel test FAILED: seed={d} error={t} after {d} ops (page_size={d} base_pages={d})\n" ++
            "replay: zig build test -Dseed={d} -Dops={d}\n",
        .{ seed, err, ops.items.len, sc.page_size, sc.base_pages, seed, ops.items.len },
    );
    shrink(gpa, sc, ops) catch |e| std.debug.print("(shrinking failed: {t})\n", .{e});
    std.debug.print("minimal failing sequence ({d} ops):\n", .{ops.items.len});
    for (ops.items, 0..) |op, i| std.debug.print("  {d:>4}: {f}\n", .{ i, op });
    replay(gpa, sc, ops.items, false) catch |e| std.debug.print("minimal sequence fails with {t}\n", .{e});
}

test "model: seeded random operations against the naive model" {
    const gpa = testing.allocator;
    const first: u64 = test_options.seed orelse 0;
    const count: u64 = if (test_options.seed != null) 1 else test_options.seeds;
    var ops: std.ArrayList(Op) = .empty;
    defer ops.deinit(gpa);
    var coverage_before: std.EnumArray(pt.CoveragePoint, usize) = .initUndefined();
    for (std.enums.values(pt.CoveragePoint)) |point| coverage_before.set(point, pt.coverage.getPtr(point).load(.monotonic));
    for (first..first + count) |seed| {
        ops.clearRetainingCapacity();
        runSeed(gpa, seed, test_options.ops, &ops) catch |err| {
            reportFailure(gpa, seed, err, &ops);
            return err;
        };
    }
    // The random operations must reach every structural case of the tree (only
    // meaningful for the default multi-seed run).
    if (test_options.seed == null) {
        var missing = false;
        for (std.enums.values(pt.CoveragePoint)) |point| {
            if (pt.coverage.getPtr(point).load(.monotonic) == coverage_before.get(point)) {
                std.debug.print("model test never reached: {t}\n", .{point});
                missing = true;
            }
        }
        if (missing) return error.CoverageGap;
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const src: Source = .{ .smith = smith };
    const sc = Gen.scenario(src);
    var gen: Gen = .{ .src = src, .range = 1 + src.below(200) };
    var h: Harness = undefined;
    try h.init(testing.allocator, sc, false);
    var done = false;
    defer if (!done) h.deinit();
    var i: usize = 0;
    while (i < 400 and !smith.eos()) : (i += 1) {
        h.step = i;
        try h.apply(gen.next(&h));
    }
    done = true;
    h.deinit();
    try testing.expectEqual(@as(usize, 0), h.counting.liveBytes());
}

test "model: fuzz (zig build test --fuzz)" {
    try testing.fuzz({}, fuzzOne, .{});
}

// --- directed tests --------------------------------------------------------------------

const ps_small: u32 = 512;

fn pageOf(val: u32) [ps_small]u8 {
    var b: [ps_small]u8 = undefined;
    fillPattern(val, &b);
    return b;
}

fn expectPage(ov: *const Overlay, pgno: u32, val: u32) !void {
    const want = pageOf(val);
    switch (ov.get(pgno)) {
        .page => |p| try testing.expectEqualSlices(u8, &want, p),
        else => |v| {
            std.debug.print("pgno {d}: expected a page, got {t}\n", .{ pgno, v });
            return error.TestExpectedEqual;
        },
    }
}

fn expectKind(ov: *const Overlay, pgno: u32, kind: std.meta.Tag(Lookup)) !void {
    try testing.expectEqual(kind, std.meta.activeTag(ov.get(pgno)));
}

fn expectVerified(gpa: Allocator, overlays: []const *const Overlay) !void {
    _ = try pt.verify(gpa, overlays);
}

test "isolation: writes to a fork are invisible to the parent and siblings, and vice versa" {
    const gpa = testing.allocator;
    var base = try Overlay.init(gpa, ps_small, 1000);
    defer base.deinit();
    for (1..300) |p| try base.put(@intCast(p), &pageOf(@intCast(p)));

    var a = base.fork();
    defer a.deinit();
    var b = base.fork();
    defer b.deinit();

    try a.put(5, &pageOf(5005));
    try b.put(5, &pageOf(6005));
    try base.put(6, &pageOf(7006));
    const m = try a.getMut(7);
    modify(m.data, 42);
    try a.put(2000, &pageOf(2000)); // beyond the base: grows a's height

    try expectPage(&base, 5, 5);
    try expectPage(&a, 5, 5005);
    try expectPage(&b, 5, 6005);
    try expectPage(&base, 6, 7006);
    try expectPage(&a, 6, 6);
    try expectPage(&b, 6, 6);
    try expectPage(&base, 7, 7);
    try expectPage(&b, 7, 7);
    try testing.expect(!std.mem.eql(u8, &pageOf(7), a.get(7).page));
    try expectKind(&base, 2000, .eof);
    try expectKind(&b, 2000, .eof);
    try expectPage(&a, 2000, 2000);
    try testing.expectEqual(@as(u32, 1000), base.page_count);
    try testing.expectEqual(@as(u32, 2000), a.page_count);
    try expectVerified(gpa, &.{ &base, &a, &b });

    // Dropping the parent does not affect the forks.
    var c = a.fork();
    a.deinit();
    a = c.fork();
    c.deinit();
    try expectPage(&a, 5, 5005);
    try expectPage(&a, 2000, 2000);
    try expectVerified(gpa, &.{ &base, &a, &b });
}

test "isolation: fork-of-fork chains of depth 100" {
    const gpa = testing.allocator;
    const depth = 100;
    var chain: [depth + 1]Overlay = undefined;
    chain[0] = try Overlay.init(gpa, ps_small, 0);
    for (1..400) |p| try chain[0].put(@intCast(p), &pageOf(@intCast(p)));
    for (1..depth + 1) |k| {
        chain[k] = chain[k - 1].fork();
        // Each level rewrites page 1 (shared by all), adds its own page, and
        // rewrites a page in a different subtree every few levels.
        try chain[k].put(1, &pageOf(@intCast(100_000 + k)));
        try chain[k].put(@intCast(1000 + k), &pageOf(@intCast(200_000 + k)));
        if (k % 7 == 0) try chain[k].put(@intCast(64 * (k % 6) + 2), &pageOf(@intCast(300_000 + k)));
    }
    var ptrs: [depth + 1]*const Overlay = undefined;
    for (&ptrs, &chain) |*p, *c| p.* = c;
    try expectVerified(gpa, &ptrs);

    for (0..depth + 1) |k| {
        const ov = &chain[k];
        try expectPage(ov, 1, if (k == 0) 1 else @intCast(100_000 + k));
        for (1..depth + 1) |j| {
            if (j <= k) try expectPage(ov, @intCast(1000 + j), @intCast(200_000 + j)) else try expectKind(ov, @intCast(1000 + j), .eof);
        }
        for (0..6) |slot| {
            const p: u32 = @intCast(64 * slot + 2);
            // The latest level <= k that wrote page p, if any.
            var want: u32 = p;
            for (1..k + 1) |j| if (j % 7 == 0 and j % 6 == slot) {
                want = @intCast(300_000 + j);
            };
            try expectPage(ov, p, want);
        }
    }
    // Release in an interleaved order: middle levels first.
    var order: [depth + 1]usize = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().shuffle(usize, &order);
    for (order) |k| chain[k].deinit();
}

test "boundaries: page numbers 1, 2^18, 2^24, 4294967294 and height growth" {
    const gpa = testing.allocator;
    var ov = try Overlay.init(gpa, ps_small, 0);
    defer ov.deinit();
    try testing.expectEqual(@as(u32, 0), ov.stats().height);

    const steps = [_]struct { pgno: u32, height: u32 }{
        .{ .pgno = 1, .height = 1 },
        .{ .pgno = 64, .height = 1 },
        .{ .pgno = 65, .height = 2 },
        .{ .pgno = 4097, .height = 3 },
        .{ .pgno = 1 << 18, .height = 3 },
        .{ .pgno = (1 << 18) + 1, .height = 4 },
        .{ .pgno = 1 << 24, .height = 4 },
        .{ .pgno = (1 << 24) + 1, .height = 5 },
        .{ .pgno = pt.max_pgno, .height = 6 },
    };
    for (steps) |s| {
        try ov.put(s.pgno, &pageOf(s.pgno));
        try testing.expectEqual(s.height, ov.stats().height);
        try testing.expectEqual(s.pgno, ov.page_count);
        try expectVerified(gpa, &.{&ov});
    }
    for (steps) |s| try expectPage(&ov, s.pgno, s.pgno);
    try expectKind(&ov, 2, .zero);
    try expectKind(&ov, pt.max_pgno - 1, .zero);
    try testing.expectError(error.InvalidPgno, ov.put(0, &pageOf(0)));
    try testing.expectError(error.InvalidPgno, ov.put(pt.max_pgno + 1, &pageOf(0)));
    try testing.expectError(error.InvalidPgno, ov.getMut(0));

    var it = ov.iterate();
    for (steps) |s| try testing.expectEqual(s.pgno, it.next().?.pgno);
    try testing.expect(it.next() == null);

    // A fork growing on its own: shared lower levels, private new root.
    var f = ov.fork();
    defer f.deinit();
    try f.put(3, &pageOf(33));
    try expectPage(&ov, 1, 1);
    try expectKind(&ov, 3, .zero);
    try expectPage(&f, 3, 33);

    // Truncation lowers the height again (minimal height is part of canonical form).
    try ov.truncate(100);
    try testing.expectEqual(@as(u32, 2), ov.stats().height);
    try ov.truncate(64);
    try testing.expectEqual(@as(u32, 1), ov.stats().height);
    try expectPage(&ov, 64, 64);
    try expectKind(&ov, 65, .eof);
    try expectPage(&f, pt.max_pgno, pt.max_pgno);
    try expectVerified(gpa, &.{ &ov, &f });
}

test "boundaries: the first write into an empty overlay at a huge page number" {
    const gpa = testing.allocator;
    var ov = try Overlay.init(gpa, ps_small, 0);
    defer ov.deinit();
    try ov.put(pt.max_pgno, &pageOf(9));
    try testing.expectEqual(@as(u32, 6), ov.stats().height);
    try expectPage(&ov, pt.max_pgno, 9);
    try ov.put(1, &pageOf(1));
    try expectVerified(gpa, &.{&ov});
    try ov.truncate(pt.max_pgno - 1);
    try testing.expectEqual(@as(u32, 1), ov.stats().height);
    try expectVerified(gpa, &.{&ov});
}

test "truncate: to 0, then extend past the old boundary" {
    const gpa = testing.allocator;
    var ov = try Overlay.init(gpa, ps_small, 100);
    defer ov.deinit();
    for (1..80) |p| try ov.put(@intCast(p), &pageOf(@intCast(p)));
    var keep = ov.fork();
    defer keep.deinit();

    try ov.truncate(50);
    try expectPage(&ov, 50, 50);
    try expectKind(&ov, 51, .eof);
    try testing.expectEqual(@as(u32, 50), ov.base_limit);
    try ov.put(80, &pageOf(880));
    try expectKind(&ov, 51, .zero); // a hole: not the stale base page
    try expectKind(&ov, 79, .zero);
    try expectPage(&ov, 80, 880);
    try expectKind(&ov, 81, .eof);

    try ov.truncate(0);
    try testing.expect(ov.root == null);
    try testing.expectEqual(@as(u32, 0), ov.page_count);
    try testing.expectEqual(@as(u32, 0), ov.base_limit);
    try expectKind(&ov, 1, .eof);
    try ov.truncate(10); // extend without writing: holes
    try expectKind(&ov, 1, .zero);
    try expectKind(&ov, 11, .eof);
    const m = try ov.getMut(3);
    try testing.expect(m.created);
    try testing.expectEqual(pt.Prior.zero, m.prior.?);

    // The fork taken before all this is untouched.
    for (1..80) |p| try expectPage(&keep, @intCast(p), @intCast(p));
    try expectKind(&keep, 90, .base);
    try expectVerified(gpa, &.{ &ov, &keep });
}

test "truncate: shared trees are cut by copying only the boundary path" {
    const gpa = testing.allocator;
    var counting: Counting = .init(gpa);
    const alloc = counting.allocator();
    var base = try Overlay.init(alloc, ps_small, 0);
    defer base.deinit();
    for (1..5000) |p| try base.put(@intCast(p), &pageOf(@intCast(p)));
    var f = base.fork();
    defer f.deinit();

    const allocs_before = counting.allocCount();
    try f.truncate(2500);
    // Height 3: at most 3 node copies, no page copies.
    try testing.expect(counting.allocCount() - allocs_before <= 3);
    try expectPage(&f, 2500, 2500);
    try expectKind(&f, 2501, .eof);
    try expectPage(&base, 4999, 4999);
    const st = f.stats();
    try testing.expectEqual(@as(usize, 2500), st.pages());
    try testing.expectEqual(@as(usize, 0), st.pages_owned);
    const r = try pt.verify(gpa, &.{ &base, &f });
    try testing.expectEqual(counting.liveBytes(), r.reachable_bytes);
}

test "getMut: created flag, prior, and a second getMut returns the same buffer" {
    const gpa = testing.allocator;
    var ov = try Overlay.init(gpa, ps_small, 10);
    defer ov.deinit();
    const m1 = try ov.getMut(4);
    try testing.expect(m1.created);
    try testing.expectEqual(pt.Prior.base, m1.prior.?);
    @memset(m1.data, 7);
    const m2 = try ov.getMut(4);
    try testing.expect(!m2.created);
    try testing.expect(m2.prior == null);
    try testing.expectEqual(m1.data.ptr, m2.data.ptr);
    try testing.expectEqual(@as(u8, 7), m2.data[100]);
    const m3 = try ov.getMut(12);
    try testing.expectEqual(pt.Prior.eof, m3.prior.?);
    try testing.expectEqual(@as(u32, 12), ov.page_count);

    // After a fork the parent's next getMut copies the page once.
    var f = ov.fork();
    defer f.deinit();
    if (std.debug.runtime_safety) try testing.expect(m2.gen != ov.debug.gen);
    const m4 = try ov.getMut(4);
    try testing.expect(m4.data.ptr != m2.data.ptr);
    @memset(m4.data, 9);
    try testing.expectEqual(@as(u8, 7), f.get(4).page[0]);
    try testing.expectEqual(@as(u8, 9), ov.get(4).page[0]);
    const m5 = try ov.getMut(4);
    try testing.expectEqual(m4.data.ptr, m5.data.ptr);
}

test "diff: identical branches, equal bytes in different buffers, after truncate" {
    const gpa = testing.allocator;
    var base = try Overlay.init(gpa, ps_small, 50);
    defer base.deinit();
    for (1..200) |p| try base.put(@intCast(p), &pageOf(@intCast(p)));

    const Collector = struct {
        list: std.ArrayList(pt.DiffEntry) = .empty,
        fn onPage(c: *@This(), e: pt.DiffEntry) anyerror!void {
            try c.list.append(testing.allocator, e);
        }
    };

    var a = base.fork();
    defer a.deinit();
    var b = base.fork();
    defer b.deinit();
    {
        var col: Collector = .{};
        defer col.list.deinit(gpa);
        const s = try Overlay.diff(&a, &b, &col, Collector.onPage);
        try testing.expectEqual(@as(usize, 0), s.reported);
    }
    // Same bytes written independently: different buffers, no difference.
    try a.put(10, &pageOf(1010));
    try b.put(10, &pageOf(1010));
    {
        var col: Collector = .{};
        defer col.list.deinit(gpa);
        _ = try Overlay.diff(&a, &b, &col, Collector.onPage);
        try testing.expectEqual(@as(usize, 0), col.list.items.len);
    }
    try a.put(11, &pageOf(1011));
    try b.truncate(150);
    try b.put(300, &pageOf(300)); // b: 151..299 are holes, 300 a page
    {
        var col: Collector = .{};
        defer col.list.deinit(gpa);
        const s = try Overlay.diff(&a, &b, &col, Collector.onPage);
        try testing.expectEqual(@as(u32, 199), s.a.page_count);
        try testing.expectEqual(@as(u32, 300), s.b.page_count);
        try testing.expectEqual(@as(u32, 50), s.b.base_limit);
        // 11 (contents), 151..199 (a: page, b: zero), 300 (a: eof, b: page).
        try testing.expectEqual(@as(usize, 1 + 49 + 1), col.list.items.len);
        try testing.expectEqual(@as(u32, 11), col.list.items[0].pgno);
        try testing.expectEqual(@as(u32, 151), col.list.items[1].pgno);
        try testing.expect(col.list.items[1].b == .zero);
        const last = col.list.items[col.list.items.len - 1];
        try testing.expectEqual(@as(u32, 300), last.pgno);
        try testing.expect(last.a == .eof);
    }
    // Different heights: a tree with a huge page against one without.
    try a.put(pt.max_pgno, &pageOf(5));
    {
        var col: Collector = .{};
        defer col.list.deinit(gpa);
        _ = try Overlay.diff(&b, &a, &col, Collector.onPage);
        try testing.expectEqual(@as(u32, pt.max_pgno), col.list.items[col.list.items.len - 1].pgno);
    }
}

test "page sizes and buffer alignment" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidPageSize, Overlay.init(gpa, 256, 0));
    try testing.expectError(error.InvalidPageSize, Overlay.init(gpa, 3000, 0));
    try testing.expectError(error.InvalidPageSize, Overlay.init(gpa, 131072, 0));
    for ([_]u32{ 512, 1024, 4096, 8192, 65536 }) |ps| {
        var ov = try Overlay.init(gpa, ps, 0);
        defer ov.deinit();
        const m = try ov.getMut(3);
        try testing.expectEqual(@as(usize, ps), m.data.len);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(m.data.ptr) % @min(ps, 4096));
        const buf = try gpa.alloc(u8, ps);
        defer gpa.free(buf);
        @memset(buf, 1);
        try ov.put(3, buf);
        try testing.expectError(error.InvalidPageSize, ov.put(3, buf[1..]));
    }
}

test "allocation failure leaves the overlay unchanged and leaks nothing" {
    const gpa = testing.allocator;
    const Case = enum { put_shared, put_grow, put_fresh, getmut_shared, truncate_shared };
    for (std.enums.values(Case)) |case| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing: testing.FailingAllocator = .init(gpa, .{});
            const alloc = failing.allocator();
            var base = try Overlay.init(alloc, ps_small, 20);
            defer base.deinit();
            if (case != .put_fresh) for (1..300) |p| try base.put(@intCast(p * 3), &pageOf(@intCast(p)));
            var f = base.fork();
            defer f.deinit();
            try f.put(4, &pageOf(4)); // f owns part of a path
            const before = f.physicalDigest();
            const base_before = base.physicalDigest();

            failing.fail_index = failing.alloc_index + fail_index;
            const result = switch (case) {
                .put_shared => f.put(700, &pageOf(1)),
                .put_grow => f.put(100_000, &pageOf(1)),
                .put_fresh => f.put(pt.max_pgno, &pageOf(1)),
                .getmut_shared => if (f.getMut(600)) |_| {} else |e| e,
                .truncate_shared => f.truncate(400),
            };
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(base_before, base.physicalDigest());
            if (result) |_| {
                try expectVerified(gpa, &.{ &base, &f });
                break; // succeeded without failure: every fail point was covered
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(before, f.physicalDigest());
                try expectVerified(gpa, &.{ &base, &f });
            }
        }
        try testing.expect(fail_index > 0);
    }
}

test "fork is O(1): no allocation" {
    const gpa = testing.allocator;
    var counting: Counting = .init(gpa);
    var ov = try Overlay.init(counting.allocator(), ps_small, 0);
    defer ov.deinit();
    for (1..1000) |p| try ov.put(@intCast(p), &pageOf(@intCast(p)));
    const n = counting.allocCount();
    var forks: [16]Overlay = undefined;
    for (&forks) |*f| f.* = ov.fork();
    try testing.expectEqual(n, counting.allocCount());
    for (&forks) |*f| f.deinit();
}
