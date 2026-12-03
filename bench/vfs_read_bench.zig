//! Read microbenchmark of the ramus VFS (VFS step 2, early signal).
//!
//! **End-to-end SQLite reads, not the full benchmark** (that is
//! `bench/vfs_bench.zig`, step 6). For each database it runs two workloads on
//! the database's largest rowid table, with a tiny page cache
//! (`cache_size`, default 10 pages) so that nearly every page access becomes
//! an xRead:
//! * `lookup`: random rowid point lookups (`SELECT * ... WHERE rowid = ?`);
//! * `scan`: a full scan (`SELECT * FROM t`, every row stepped).
//! Variants (one connection each, all read-only in effect, same SQLite build):
//! * `unix_excl`: stock `unix` VFS, locking_mode=EXCLUSIVE, mmap_size=0 (the
//!   like-for-like baseline: a ramus branch also runs in exclusive mode and
//!   reads with pread);
//! * `unix_mmap`: as `unix_excl` with mmap_size = file size;
//! * `unix_normal`: stock defaults (locking_mode=NORMAL, mmap_size=0), reference;
//! * `ramus_empty`: a branch with an empty overlay (every read is a pread of
//!   the base);
//! * `ramus_loaded`: a branch whose overlay holds every page of the database
//!   (every read is a memcpy from the overlay), the "many written pages" case.
//! Warm OS page cache (one warm-up run per cell), median over `--runs` runs.
//! The per-xRead overhead is (ramus median - unix_excl median) / xRead calls,
//! where the xRead count comes from the ramus file (the same SQLite issues the
//! same reads on both VFSes when mmap is off).
//!
//! Usage: vfs_read_bench [--runs N] [--lookups N] [--cache-pages N]
//!                       [--out DIR] DB...
//! The databases are opened read-only and never written.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ramus = @import("ramus");
const c = ramus.sqlite_c;
const vfs = ramus.vfs_internal;

const Variant = enum { unix_excl, unix_mmap, unix_normal, ramus_empty, ramus_loaded };
const Workload = enum { lookup, scan };

const Record = struct {
    db: []const u8,
    table: []const u8,
    page_size: u32,
    pages: u32,
    variant: Variant,
    workload: Workload,
    ops: usize,
    runs: usize,
    median_ns: u64,
    min_ns: u64,
    max_ns: u64,
    ns_per_op: f64,
    /// xRead calls per run (ramus variants only; 0 otherwise).
    xreads: u64,
};

const Config = struct {
    runs: usize = 5,
    lookups: usize = 2000,
    cache_pages: i64 = 10,
    out: ?[]const u8 = null,
};

fn now(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn exec(db: *c.sqlite3, text: [:0]const u8) !void {
    var msg: [*c]u8 = null;
    if (c.sqlite3_exec(db, text, null, null, &msg) != c.SQLITE_OK) {
        std.debug.print("exec \"{s}\": {s}\n", .{ text, msg });
        c.sqlite3_free(msg);
        return error.Sqlite;
    }
}

fn prepare(db: *c.sqlite3, text: [:0]const u8) !*c.sqlite3_stmt {
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, text, -1, &st, null) != c.SQLITE_OK) {
        std.debug.print("prepare \"{s}\": {s}\n", .{ text, c.sqlite3_errmsg(db) });
        return error.Sqlite;
    }
    return st.?;
}

fn int(db: *c.sqlite3, text: [:0]const u8) !i64 {
    const st = try prepare(db, text);
    defer _ = c.sqlite3_finalize(st);
    if (c.sqlite3_step(st) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(st, 0);
}

const Target = struct {
    table: [:0]u8,
    min_rowid: i64,
    max_rowid: i64,
    rows: i64,
};

/// The rowid table with the most rows.
fn pickTable(arena: Allocator, db: *c.sqlite3) !Target {
    const st = try prepare(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' " ++
        "AND upper(sql) NOT LIKE '%WITHOUT ROWID%' AND sql NOT LIKE 'CREATE VIRTUAL%'");
    defer _ = c.sqlite3_finalize(st);
    var best: ?Target = null;
    while (c.sqlite3_step(st) == c.SQLITE_ROW) {
        const name = try arena.dupeSentinel(u8, std.mem.span(c.sqlite3_column_text(st, 0)), 0);
        const q = try std.fmt.allocPrintSentinel(arena, "SELECT count(*) FROM \"{s}\"", .{name}, 0);
        const rows = try int(db, q);
        if (best == null or rows > best.?.rows) {
            const lo = try int(db, try std.fmt.allocPrintSentinel(arena, "SELECT coalesce(min(rowid), 0) FROM \"{s}\"", .{name}, 0));
            const hi = try int(db, try std.fmt.allocPrintSentinel(arena, "SELECT coalesce(max(rowid), 0) FROM \"{s}\"", .{name}, 0));
            best = .{ .table = name, .min_rowid = lo, .max_rowid = hi, .rows = rows };
        }
    }
    return best orelse error.NoTable;
}

fn runWorkload(st: *c.sqlite3_stmt, workload: Workload, rowids: []const i64) !usize {
    switch (workload) {
        .lookup => {
            for (rowids) |r| {
                _ = c.sqlite3_bind_int64(st, 1, r);
                while (true) {
                    const rc = c.sqlite3_step(st);
                    if (rc == c.SQLITE_DONE) break;
                    if (rc != c.SQLITE_ROW) return error.Sqlite;
                }
                _ = c.sqlite3_reset(st);
            }
            return rowids.len;
        },
        .scan => {
            var n: usize = 0;
            while (true) {
                const rc = c.sqlite3_step(st);
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) return error.Sqlite;
                n += 1;
            }
            _ = c.sqlite3_reset(st);
            return n;
        },
    }
}

fn openVariant(variant: Variant, path: [:0]const u8, size: u64, cfg: Config, empty: *ramus.Branch, loaded: *ramus.Branch) !*c.sqlite3 {
    var buf: [128]u8 = undefined;
    switch (variant) {
        .ramus_empty => return empty.open(.{ .cache_size = cfg.cache_pages }),
        .ramus_loaded => return loaded.open(.{ .cache_size = cfg.cache_pages }),
        .unix_excl, .unix_mmap, .unix_normal => {
            var db: ?*c.sqlite3 = null;
            if (c.sqlite3_open_v2(path, &db, c.SQLITE_OPEN_READONLY, "unix") != c.SQLITE_OK) return error.Sqlite;
            if (variant != .unix_normal) try exec(db.?, "PRAGMA locking_mode=EXCLUSIVE");
            if (variant == .unix_mmap) try exec(db.?, try std.fmt.bufPrintSentinel(&buf, "PRAGMA mmap_size={d}", .{size}, 0));
            try exec(db.?, try std.fmt.bufPrintSentinel(&buf, "PRAGMA cache_size={d}", .{cfg.cache_pages}, 0));
            return db.?;
        },
    }
}

fn benchDb(io: Io, arena: Allocator, out: *Io.Writer, path: [:0]const u8, cfg: Config, records: *std.ArrayList(Record)) !void {
    const db = ramus.Db.open(path, .{}) catch |e| {
        std.debug.print("ramus.Db.open({s}): {t}: {s}\n", .{ path, e, ramus.lastMessage() });
        return e;
    };
    defer db.close() catch |e| std.debug.panic("db close: {t}", .{e});
    const size: u64 = @as(u64, db.base_pages) * db.page_size;
    const snap = try db.snapshot();
    defer snap.release();
    const empty = try snap.branch(.{});
    defer empty.close() catch unreachable;
    const loaded = try snap.branch(.{});
    defer loaded.close() catch unreachable;
    {
        // Every page of the base into the overlay: reads then never touch the file.
        const page = try arena.alloc(u8, db.page_size);
        var pgno: u32 = 1;
        while (pgno <= db.base_pages) : (pgno += 1) {
            try db.readBase(page, @as(u64, pgno - 1) * db.page_size);
            try loaded.overlay.put(pgno, page);
        }
    }

    const probe = try openVariant(.unix_excl, path, size, cfg, empty, loaded);
    const target = try pickTable(arena, probe);
    _ = c.sqlite3_close(probe);
    const name = std.fs.path.basename(path);
    try out.print("\n{s}: {d} pages x {d} B ({d:.1} MB), table \"{s}\" ({d} rows, rowid {d}..{d}), overlay of the loaded branch {d:.1} MB\n", .{
        name,                                                    db.base_pages, db.page_size,     @as(f64, @floatFromInt(size)) / 1e6,
        target.table,                                            target.rows,   target.min_rowid, target.max_rowid,
        @as(f64, @floatFromInt(db.stats().overlay_bytes)) / 1e6,
    });
    try out.flush();

    var prng = std.Random.DefaultPrng.init(12345);
    const rowids = try arena.alloc(i64, cfg.lookups);
    for (rowids) |*r| r.* = prng.random().intRangeAtMost(i64, target.min_rowid, target.max_rowid);
    const lookup_sql = try std.fmt.allocPrintSentinel(arena, "SELECT * FROM \"{s}\" WHERE rowid = ?", .{target.table}, 0);
    const scan_sql = try std.fmt.allocPrintSentinel(arena, "SELECT * FROM \"{s}\"", .{target.table}, 0);

    const times = try arena.alloc(u64, cfg.runs);
    for ([_]Workload{ .lookup, .scan }) |workload| {
        var baseline: ?u64 = null;
        for (std.enums.values(Variant)) |variant| {
            const conn = try openVariant(variant, path, size, cfg, empty, loaded);
            defer _ = c.sqlite3_close(conn);
            const st = try prepare(conn, if (workload == .lookup) lookup_sql else scan_sql);
            defer _ = c.sqlite3_finalize(st);
            const file = vfs.fileOf(conn);
            const ops = try runWorkload(st, workload, rowids); // warm-up
            var xreads: u64 = 0;
            for (times) |*t| {
                const r0 = if (file) |f| f.reads else 0;
                const t0 = now(io);
                _ = try runWorkload(st, workload, rowids);
                t.* = now(io) - t0;
                if (file) |f| xreads = f.reads - r0;
            }
            std.mem.sort(u64, times, {}, std.sort.asc(u64));
            const median = times[times.len / 2];
            if (variant == .unix_excl) baseline = median;
            const rec: Record = .{
                .db = name,
                .table = target.table,
                .page_size = db.page_size,
                .pages = db.base_pages,
                .variant = variant,
                .workload = workload,
                .ops = ops,
                .runs = cfg.runs,
                .median_ns = median,
                .min_ns = times[0],
                .max_ns = times[times.len - 1],
                .ns_per_op = @as(f64, @floatFromInt(median)) / @as(f64, @floatFromInt(@max(ops, 1))),
                .xreads = xreads,
            };
            try records.append(arena, rec);
            try out.print("  {t:<7} {t:<13} {d:>8} ops  median {d:>10.3} ms  (min {d:.3}, max {d:.3})  {d:>9.1} ns/op", .{
                workload,                              variant,                                 ops,
                @as(f64, @floatFromInt(median)) / 1e6, @as(f64, @floatFromInt(times[0])) / 1e6, @as(f64, @floatFromInt(times[times.len - 1])) / 1e6,
                rec.ns_per_op,
            });
            if (baseline) |b| try out.print("  x{d:.3} vs unix_excl", .{@as(f64, @floatFromInt(median)) / @as(f64, @floatFromInt(b))});
            if (xreads > 0) {
                const extra = @as(f64, @floatFromInt(median)) - @as(f64, @floatFromInt(baseline.?));
                try out.print("  {d} xRead/run, {d:.1} ns/xRead over unix_excl", .{ xreads, extra / @as(f64, @floatFromInt(xreads)) });
            }
            try out.print("\n", .{});
            try out.flush();
        }
    }
}

fn writeJson(w: *Io.Writer, meta: anytype, records: []const Record) !void {
    try w.writeAll("{\n  \"meta\": {");
    inline for (@typeInfo(@TypeOf(meta)).@"struct".field_names, 0..) |fname, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\n    \"{s}\": ", .{fname});
        try writeValue(w, @field(meta, fname));
    }
    try w.writeAll("\n  },\n  \"results\": [");
    for (records, 0..) |r, ri| {
        if (ri > 0) try w.writeAll(",");
        try w.writeAll("\n    {");
        inline for (@typeInfo(Record).@"struct".field_names, 0..) |fname, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("\"{s}\": ", .{fname});
            try writeValue(w, @field(r, fname));
        }
        try w.writeAll("}");
    }
    try w.writeAll("\n  ]\n}\n");
}

fn writeValue(w: *Io.Writer, v: anytype) !void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int, .comptime_int => try w.print("{d}", .{v}),
        .float => try w.print("{d:.3}", .{v}),
        .@"enum" => try w.print("\"{t}\"", .{v}),
        .bool => try w.writeAll(if (v) "true" else "false"),
        else => {
            // strings
            try w.writeAll("\"");
            for (@as([]const u8, v)) |ch| switch (ch) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                else => if (ch < 0x20) try w.print("\\u{x:0>4}", .{ch}) else try w.writeByte(ch),
            };
            try w.writeAll("\"");
        },
    }
}

fn cpuName(arena: Allocator) []const u8 {
    if (builtin.os.tag == .macos) {
        var buf: [256]u8 = undefined;
        var len: usize = buf.len;
        if (std.c.sysctlbyname("machdep.cpu.brand_string", &buf, &len, null, 0) == 0 and len > 0)
            return arena.dupe(u8, std.mem.sliceTo(buf[0..len], 0)) catch "unknown";
    }
    return "unknown";
}

fn compileOptions(arena: Allocator) ![]const u8 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(":memory:", &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_close(db);
    const st = try prepare(db.?, "PRAGMA compile_options");
    defer _ = c.sqlite3_finalize(st);
    var list: std.ArrayList(u8) = .empty;
    while (c.sqlite3_step(st) == c.SQLITE_ROW) {
        if (list.items.len > 0) try list.append(arena, ' ');
        try list.appendSlice(arena, std.mem.span(c.sqlite3_column_text(st, 0)));
    }
    return list.items;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg: Config = .{};
    var paths: std.ArrayList([:0]const u8) = .empty;
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--runs")) {
            cfg.runs = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--lookups")) {
            cfg.lookups = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--cache-pages")) {
            cfg.cache_pages = try std.fmt.parseInt(i64, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--out")) {
            cfg.out = args.next() orelse return error.MissingValue;
        } else {
            try paths.append(arena, try arena.dupeSentinel(u8, arg, 0));
        }
    }
    if (paths.items.len == 0) {
        std.debug.print("usage: vfs_read_bench [--runs N] [--lookups N] [--cache-pages N] [--out DIR] DB...\n", .{});
        return error.NoDatabases;
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const uts = std.posix.uname();
    const meta = .{
        .benchmark = "vfs_read_bench (VFS step 2, end-to-end SQLite reads, tiny page cache)",
        .zig = builtin.zig_version_string,
        .optimize = @tagName(builtin.mode),
        .sqlite = std.mem.span(c.sqlite3_libversion()),
        .sqlite_source_id = std.mem.span(c.sqlite3_sourceid()),
        .compile_options = try compileOptions(arena),
        .os = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.release, 0), std.mem.sliceTo(&uts.machine, 0) }),
        .cpu = cpuName(arena),
        .vm_page_size = std.heap.pageSize(),
        .runs = cfg.runs,
        .lookups = cfg.lookups,
        .cache_pages = cfg.cache_pages,
        .timestamp_s = @divTrunc(Io.Timestamp.now(io, .real).toNanoseconds(), std.time.ns_per_s),
    };
    try out.print("vfs_read_bench: Zig {s} {s}, SQLite {s} ({s})\ncompile options: {s}\n{s}, {s}, VM page {d} B\n" ++
        "runs {d} (median), lookups {d}, cache_size {d} pages, warm OS cache\n", .{
        meta.zig,         meta.optimize, meta.sqlite,       meta.sqlite_source_id, meta.compile_options,
        meta.os,          meta.cpu,      meta.vm_page_size, meta.runs,             meta.lookups,
        meta.cache_pages,
    });
    try out.flush();

    var records: std.ArrayList(Record) = .empty;
    for (paths.items) |p| try benchDb(io, arena, out, p, cfg, &records);

    if (cfg.out) |dir_path| {
        var json: Io.Writer.Allocating = .init(arena);
        try writeJson(&json.writer, meta, records.items);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, dir_path);
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);
        const file_name = try std.fmt.allocPrint(arena, "read-micro-cache{d}-{s}-{s}.json", .{ cfg.cache_pages, std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.machine, 0) });
        try dir.writeFile(io, .{ .sub_path = file_name, .data = json.written() });
        try out.print("\nwrote {s}/{s}\n", .{ dir_path, file_name });
        try out.flush();
    }
}
