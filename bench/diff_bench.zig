//! Cost of ramus_diff and ramus_diff_tables (VFS step 4, test 5's
//! measurement). For each database: a branch deletes 0.1% of the rows of the
//! largest table (rowid % 1000 = 0), then, between the base snapshot and the
//! branch's snapshot, it times:
//! * `pages`: diff.pages (ramus_diff), page table walk plus content checks;
//! * `tables`: diff.tables (ramus_diff_tables), which runs dbstat on both
//!   snapshots;
//! * `dbstat`: `SELECT count(*) FROM dbstat` on one snapshot, the floor of
//!   what a dbstat-based mapping costs per side.
//! Warm OS page cache (one warm-up run), median of --runs runs.
//!
//! Usage: diff_bench [--runs N] [--out DIR] DB...
//! The databases are opened read-only and never written.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ramus = @import("ramus");
const c = ramus.sqlite_c;

fn now(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn exec(db: *c.sqlite3, q: [:0]const u8) !void {
    if (c.sqlite3_exec(db, q, null, null, null) != c.SQLITE_OK) {
        std.debug.print("{s}: {s}\n", .{ q, c.sqlite3_errmsg(db) });
        return error.Sqlite;
    }
}

fn scalarText(arena: Allocator, db: *c.sqlite3, q: [:0]const u8) ![]u8 {
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, q, -1, &st, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(st);
    if (c.sqlite3_step(st) != c.SQLITE_ROW) return error.Sqlite;
    const p = c.sqlite3_column_text(st, 0) orelse return arena.dupe(u8, "");
    return arena.dupe(u8, std.mem.span(p));
}

const Count = struct {
    n: u64 = 0,
    fn page(self: *Count, _: u32) void {
        self.n += 1;
    }
    fn object(self: *Count, _: [:0]const u8, _: [:0]const u8, _: u32) void {
        self.n += 1;
    }
};

const Record = struct {
    db: []const u8,
    table: []const u8,
    page_size: u32,
    pages: u32,
    changed_pages: u64,
    objects: u64,
    pages_ns: u64,
    tables_ns: u64,
    dbstat_ns: u64,
};

fn median(xs: []u64) u64 {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    return xs[xs.len / 2];
}

fn benchDb(io: Io, arena: Allocator, out: *Io.Writer, path: [:0]const u8, runs: usize, records: *std.ArrayList(Record)) !void {
    const db = try ramus.Db.open(path, .{});
    defer db.close() catch unreachable;
    const base = try db.snapshot();
    defer base.release();

    const table = blk: {
        const ro = try base.open();
        defer _ = c.sqlite3_close(ro);
        break :blk try scalarText(arena, ro, "SELECT d.name FROM dbstat d JOIN sqlite_schema s ON s.name = d.name " ++
            "WHERE s.type = 'table' AND s.sql NOT LIKE '%WITHOUT ROWID%' GROUP BY d.name ORDER BY count(*) DESC LIMIT 1");
    };
    const br = try base.branch(.{});
    defer br.close() catch unreachable;
    {
        const conn = try br.open(.{});
        defer _ = c.sqlite3_close(conn);
        const q = try std.fmt.allocPrintSentinel(arena, "DELETE FROM \"{s}\" WHERE rowid % 1000 = 0", .{table}, 0);
        try exec(conn, q);
    }
    const after = try br.snapshot();
    defer after.release();

    const pages_ns = try arena.alloc(u64, runs);
    const tables_ns = try arena.alloc(u64, runs);
    const dbstat_ns = try arena.alloc(u64, runs);
    var changed: Count = .{};
    var objects: Count = .{};
    for (0..runs + 1) |r| {
        var pc: Count = .{};
        var t0 = now(io);
        _ = try ramus.diff.pages(base, after, &pc, Count.page);
        const p = now(io) - t0;
        var oc: Count = .{};
        t0 = now(io);
        try ramus.diff.tables(base, after, &oc, Count.object);
        const t = now(io) - t0;
        const ro = try after.open();
        t0 = now(io);
        try exec(ro, "SELECT count(*) FROM dbstat");
        const d = now(io) - t0;
        _ = c.sqlite3_close(ro);
        if (r == 0) continue; // warm-up
        pages_ns[r - 1] = p;
        tables_ns[r - 1] = t;
        dbstat_ns[r - 1] = d;
        changed = pc;
        objects = oc;
    }
    const rec: Record = .{
        .db = std.fs.path.basename(path),
        .table = table,
        .page_size = db.page_size,
        .pages = db.base_pages,
        .changed_pages = changed.n,
        .objects = objects.n,
        .pages_ns = median(pages_ns),
        .tables_ns = median(tables_ns),
        .dbstat_ns = median(dbstat_ns),
    };
    try records.append(arena, rec);
    try out.print("{s}: {d} pages x {d} B, DELETE 0.1% of {s}: {d} pages differ, {d} objects; " ++
        "diff.pages {d:.3} ms, diff.tables {d:.1} ms, dbstat scan of one side {d:.1} ms\n", .{
        rec.db,                                                   rec.pages,                                               rec.page_size, rec.table, rec.changed_pages, rec.objects,
        @as(f64, @floatFromInt(rec.pages_ns)) / std.time.ns_per_ms, @as(f64, @floatFromInt(rec.tables_ns)) / std.time.ns_per_ms, @as(f64, @floatFromInt(rec.dbstat_ns)) / std.time.ns_per_ms,
    });
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runs: usize = 5;
    var out_dir: ?[]const u8 = null;
    var paths: std.ArrayList([:0]const u8) = .empty;
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--runs")) {
            runs = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--out")) {
            out_dir = args.next() orelse return error.MissingValue;
        } else {
            try paths.append(arena, try arena.dupeSentinel(u8, arg, 0));
        }
    }
    if (paths.items.len == 0 or runs == 0) {
        std.debug.print("usage: diff_bench [--runs N] [--out DIR] DB...\n", .{});
        return error.NoDatabases;
    }
    if (c.sqlite3_initialize() != c.SQLITE_OK) return error.Sqlite;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;
    const uts = std.posix.uname();
    try out.print("diff_bench: Zig {s} {s}, SQLite {s}, {s} {s}; median of {d} runs, warm OS cache\n", .{
        builtin.zig_version_string, @tagName(builtin.mode), std.mem.span(c.sqlite3_libversion()), std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.machine, 0), runs,
    });
    try out.flush();

    var records: std.ArrayList(Record) = .empty;
    for (paths.items) |p| try benchDb(io, arena, out, p, runs, &records);

    if (out_dir) |dir_path| {
        var json: Io.Writer.Allocating = .init(arena);
        const w = &json.writer;
        try w.print("{{\"benchmark\":\"diff_bench (VFS step 4)\",\"zig\":\"{s}\",\"optimize\":\"{s}\",\"sqlite\":\"{s}\",\"os\":\"{s} {s}\",\"runs\":{d},\"records\":[", .{
            builtin.zig_version_string, @tagName(builtin.mode), std.mem.span(c.sqlite3_libversion()), std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.machine, 0), runs,
        });
        for (records.items, 0..) |r, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("{{\"db\":\"{s}\",\"table\":\"{s}\",\"page_size\":{d},\"pages\":{d},\"changed_pages\":{d},\"objects\":{d},\"pages_ns\":{d},\"tables_ns\":{d},\"dbstat_ns\":{d}}}", .{
                r.db, r.table, r.page_size, r.pages, r.changed_pages, r.objects, r.pages_ns, r.tables_ns, r.dbstat_ns,
            });
        }
        try w.writeAll("]}\n");
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, dir_path);
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);
        const file_name = try std.fmt.allocPrint(arena, "diff-{s}-{s}.json", .{ std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.machine, 0) });
        try dir.writeFile(io, .{ .sub_path = file_name, .data = json.written() });
        try out.print("wrote {s}/{s}\n", .{ dir_path, file_name });
        try out.flush();
    }
}
