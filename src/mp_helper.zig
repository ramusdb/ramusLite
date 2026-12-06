//! Test helper executable for the multi-process tests
//! (`src/vfs_tests/process_test.zig`); not part of the library. The test
//! starts it with `posix_spawn`. It writes only to stderr (stdout belongs to
//! the test runner's protocol) and reports through its exit status: 0 = ok.
//!
//!   mp_helper run <base> <workdir> <seed> <ops>
//!     Opens <base> with ramus, branches the base snapshot three times, runs a
//!     `sqlgen` script on each branch against its own unix oracle in
//!     <workdir> (made with `ramus_flatten` of the parent state), forks a
//!     child of each branch and runs a second script on the child against
//!     its own oracle. Every statement's outcome and the final state must
//!     match. Exit 1 on a mismatch, 2 on an error.
//!
//!   mp_helper name <base> <outfile>
//!     Opens <base>, takes a snapshot, writes the snapshot's URI to <outfile>
//!     and keeps it registered until <outfile>.done exists (at most 60 s).

const std = @import("std");
const ramus = @import("ramus.zig");
const os = @import("os.zig");
const c = @import("sqlite.zig").c;
const sql = @import("vfs_tests/sql.zig");
const sqlgen = @import("vfs_tests/sqlgen.zig");

const gpa = std.heap.c_allocator;

pub fn main(init: std.process.Init) u8 {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const mode = args.next() orelse return usage();
    if (std.mem.eql(u8, mode, "run")) {
        const base = args.next() orelse return usage();
        const workdir = args.next() orelse return usage();
        const seed = std.fmt.parseInt(u64, args.next() orelse return usage(), 10) catch return usage();
        const ops = std.fmt.parseInt(usize, args.next() orelse return usage(), 10) catch return usage();
        return run(base, workdir, seed, ops) catch |e| {
            std.debug.print("mp_helper run (seed {d}): {t} ({s})\n", .{ seed, e, ramus.lastMessage() });
            return if (e == error.Mismatch) 1 else 2;
        };
    }
    if (std.mem.eql(u8, mode, "name")) {
        const base = args.next() orelse return usage();
        const outfile = args.next() orelse return usage();
        return name(init.io, base, outfile) catch |e| {
            std.debug.print("mp_helper name: {t} ({s})\n", .{ e, ramus.lastMessage() });
            return 2;
        };
    }
    return usage();
}

fn usage() u8 {
    std.debug.print("usage: mp_helper run <base> <workdir> <seed> <ops> | mp_helper name <base> <outfile>\n", .{});
    return 2;
}

fn name(io: std.Io, base: [:0]const u8, outfile: [:0]const u8) !u8 {
    const db = try ramus.Db.open(base, .{});
    defer db.close() catch {};
    const snap = try db.snapshot();
    defer snap.release();
    var buf: [256]u8 = undefined;
    const uri = try snap.uri(&buf);
    // The test checks that the name is refused here too only through a
    // connection of its own; keep one open here so the name is in use.
    const conn = try snap.open();
    defer sql.close(conn);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = outfile, .data = uri });
    const done = try std.fmt.allocPrintSentinel(gpa, "{s}.done", .{outfile}, 0);
    defer gpa.free(done);
    var waited: usize = 0;
    while (os.ramus_os_exists(done) != 1) : (waited += 10) {
        if (waited > 60_000) return error.Timeout;
        _ = c.sqlite3_sleep(10);
    }
    return 0;
}

fn run(base: [:0]const u8, workdir: []const u8, seed: u64, ops: usize) !u8 {
    const db = try ramus.Db.open(base, .{});
    defer db.close() catch |e| std.debug.panic("db close: {t} ({s})", .{ e, ramus.lastMessage() });
    const root = try db.snapshot();
    defer root.release();
    for (0..3) |round| {
        const tag = seed * 10 + round;
        const br = try root.branch(.{});
        defer br.close() catch unreachable;
        const oracle = try std.fmt.allocPrintSentinel(gpa, "{s}/o{d}.db", .{ workdir, tag }, 0);
        defer gpa.free(oracle);
        try root.flatten(oracle);
        try workload(db.page_size, br, oracle, tag, ops);

        // A child of the branch, with an oracle of the branch's state.
        const child = try br.fork(.{});
        defer child.close() catch unreachable;
        const child_oracle = try std.fmt.allocPrintSentinel(gpa, "{s}/c{d}.db", .{ workdir, tag }, 0);
        defer gpa.free(child_oracle);
        {
            const s = try child.snapshot();
            defer s.release();
            try s.flatten(child_oracle);
        }
        try workload(db.page_size, child, child_oracle, tag + 1_000_000, ops / 2);
    }
    const st = db.stats();
    if (st.live_branches != 0 or st.live_snapshots != 1) return error.Mismatch;
    return 0;
}

/// Runs a script on `br` and on the unix file `oracle`; every outcome and the
/// final state must match.
fn workload(page_size: u32, br: *ramus.Branch, oracle: [:0]const u8, seed: u64, ops: usize) !void {
    const conn = try br.open(.{ .cache_size = 50 });
    defer sql.close(conn);
    const oconn = try sql.open(oracle, c.SQLITE_OPEN_READWRITE, "unix");
    defer sql.close(oconn);
    for ([_][:0]const u8{ "PRAGMA locking_mode=EXCLUSIVE", "PRAGMA journal_mode=MEMORY", "PRAGMA temp_store=MEMORY", "PRAGMA cache_size=50" }) |p|
        try sql.exec(oconn, p);
    var script = try sqlgen.generate(gpa, seed, ops, page_size);
    defer script.deinit();
    for (script.stmts, 0..) |text, i| {
        if (!try sameOutcome(oconn, conn, text)) {
            std.debug.print("statement {d} differs: {s}\n", .{ i, text[0..@min(text.len, 200)] });
            return error.Mismatch;
        }
    }
    if (c.sqlite3_get_autocommit(conn) == 0 or c.sqlite3_get_autocommit(oconn) == 0) {
        if (!try sameOutcome(oconn, conn, "ROLLBACK")) return error.Mismatch;
    }
    for ([_][:0]const u8{
        "SELECT type, name, tbl_name, rootpage, sql FROM sqlite_schema",
        "PRAGMA integrity_check",
        "PRAGMA page_count",
        "PRAGMA freelist_count",
    }) |q| if (!try sameOutcome(oconn, conn, q)) {
        std.debug.print("state check differs: {s}\n", .{q});
        return error.Mismatch;
    };
    const tables = try sql.rows(gpa, oconn, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name");
    defer sql.freeRows(gpa, tables);
    for (tables) |t| {
        const order = if (std.mem.eql(u8, t, "sqlite_stat1")) " ORDER BY 1, 2, 3" else "";
        const q = try std.fmt.allocPrintSentinel(gpa, "SELECT * FROM \"{s}\"{s}", .{ t, order }, 0);
        defer gpa.free(q);
        if (!try sameOutcome(oconn, conn, q)) {
            std.debug.print("table {s} differs\n", .{t});
            return error.Mismatch;
        }
    }
}

/// Runs `text` on both connections: same result code, message, rows (as
/// text), change count and autocommit state.
fn sameOutcome(a: *c.sqlite3, b: *c.sqlite3, text: [:0]const u8) !bool {
    var x = try outcome(a, text);
    defer x.deinit();
    var y = try outcome(b, text);
    defer y.deinit();
    return x.rc == y.rc and std.mem.eql(u8, x.text.items, y.text.items);
}

const Outcome = struct {
    rc: c_int,
    text: std.ArrayList(u8),
    fn deinit(o: *Outcome) void {
        o.text.deinit(gpa);
    }
};

fn outcome(db: *c.sqlite3, text: [:0]const u8) !Outcome {
    var out: Outcome = .{ .rc = c.SQLITE_OK, .text = .empty };
    errdefer out.text.deinit(gpa);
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
                const p = c.sqlite3_column_blob(s, i);
                const len: usize = @intCast(c.sqlite3_column_bytes(s, i));
                try out.text.print(gpa, "{d}:{d}:", .{ c.sqlite3_column_type(s, i), len });
                if (p) |bytes| try out.text.appendSlice(gpa, @as([*]const u8, @ptrCast(bytes))[0..len]);
                try out.text.append(gpa, '|');
            }
            try out.text.append(gpa, '\n');
        }
        if (rc == c.SQLITE_DONE) rc = c.SQLITE_OK;
    };
    out.rc = if (rc == c.SQLITE_OK) rc else c.sqlite3_extended_errcode(db);
    try out.text.print(gpa, "rc={d} msg={s} changes={d} autocommit={d}", .{
        out.rc, if (rc == c.SQLITE_OK) "" else std.mem.span(c.sqlite3_errmsg(db)), c.sqlite3_changes64(db), c.sqlite3_get_autocommit(db),
    });
    return out;
}
