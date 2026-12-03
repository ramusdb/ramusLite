//! Test 2 (read path) and the base-file checks of `Db.open`.
//!
//! * For page sizes 512, 1024, 4096, 8192 and 65536, an empty-overlay branch
//!   and a snapshot connection give the same rows as the `unix` VFS on the same
//!   file, for a fixed query set (whole tables, indexes, schema, dbstat,
//!   integrity_check) and for random SELECTs.
//! * Direct xRead calls at arbitrary offsets and lengths (100-byte header read,
//!   16 bytes at offset 24, reads across page boundaries, reads past the end)
//!   return the file's bytes, and SQLITE_IOERR_SHORT_READ with zero fill at
//!   the end.
//! * Overlay pages and holes (`.page`, `.zero`) through xRead.
//! * `Db.open` rejects files that are not usable bases.
//! * test-long: a base larger than 1 GiB (lock-byte page at 2^30), generated
//!   once into `.zig-cache/ramus-fixtures/`.

const std = @import("std");
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const vfs = @import("../vfs.zig");
const os = @import("../os.zig");
const sql = @import("sql.zig");
const fixtures = @import("fixtures.zig");
const test_options = @import("test_options");

const page_sizes = [_]u32{ 512, 1024, 4096, 8192, 65536 };

fn randomQueryCount() usize {
    return if (test_options.long) 400 else 40;
}

test "read: empty-overlay branch and snapshot match the unix VFS for every page size" {
    const gpa = testing.allocator;
    var tmp = try fixtures.Tmp.init(gpa);
    defer tmp.deinit(gpa);

    for (page_sizes, 0..) |ps, i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "fixture-{d}.db", .{ps});
        const path = try tmp.file(gpa, name);
        defer gpa.free(path);
        try fixtures.create(gpa, path, .{ .page_size = ps, .seed = 100 + i });

        const db = try ramus.Db.open(path, .{ .allocator = gpa });
        defer db.close() catch unreachable;
        try testing.expectEqual(ps, db.page_size);
        const snap = try db.snapshot();
        defer snap.release();
        const br = try snap.branch(.{});
        defer br.close() catch unreachable;

        const unix_conn = try sql.open(path, c.SQLITE_OPEN_READONLY, "unix");
        defer sql.close(unix_conn);
        const branch_conn = try br.open(.{});
        defer sql.close(branch_conn);
        const snap_conn = try snap.open();
        defer sql.close(snap_conn);

        for (fixtures.fixed_queries) |q| {
            try fixtures.expectSameRows(gpa, q, unix_conn, branch_conn);
            try fixtures.expectSameRows(gpa, q, unix_conn, snap_conn);
        }
        const ok = try sql.scalar(gpa, branch_conn, "PRAGMA integrity_check");
        defer gpa.free(ok);
        try testing.expectEqualStrings("ok", ok);

        var prng = std.Random.DefaultPrng.init(ps);
        var qbuf: [512]u8 = undefined;
        for (0..randomQueryCount()) |_| {
            const q = try fixtures.randomQuery(prng.random(), &qbuf);
            try fixtures.expectSameRows(gpa, q, unix_conn, branch_conn);
            try fixtures.expectSameRows(gpa, q, unix_conn, snap_conn);
        }

        // Direct reads through both files against the file's bytes.
        const bytes = try tmp.dir.dir.readFileAlloc(testing.io, name, gpa, .unlimited);
        defer gpa.free(bytes);
        try checkDirectReads(gpa, vfs.fileOf(branch_conn).?, bytes, ps, prng.random());
        try checkDirectReads(gpa, vfs.fileOf(snap_conn).?, bytes, ps, prng.random());
        try testing.expect(vfs.fileOf(unix_conn) == null);
    }
}

/// xRead on `f` at fixed and random offsets equals `expected` (the whole
/// database as the file should read); past the end, SHORT_READ and zeros.
fn checkDirectReads(gpa: std.mem.Allocator, f: *vfs.File, expected: []const u8, ps: u32, rnd: std.Random) !void {
    const size = expected.len;
    var file_size: c.sqlite3_int64 = 0;
    try testing.expectEqual(c.SQLITE_OK, f.base.pMethods.*.xFileSize.?(&f.base, &file_size));
    try testing.expectEqual(@as(c.sqlite3_int64, @intCast(size)), file_size);

    const buf = try gpa.alloc(u8, 3 * ps + 7);
    defer gpa.free(buf);
    const Case = struct { off: usize, len: usize };
    var cases: [64]Case = undefined;
    var n: usize = 0;
    cases[n] = .{ .off = 0, .len = 100 };
    n += 1; // header read at open
    cases[n] = .{ .off = 24, .len = 16 };
    n += 1; // change counter + friends
    cases[n] = .{ .off = 92, .len = 8 };
    n += 1;
    cases[n] = .{ .off = ps - 10, .len = 30 };
    n += 1; // across a page boundary
    cases[n] = .{ .off = 0, .len = 3 * ps };
    n += 1; // several whole pages
    cases[n] = .{ .off = size - ps, .len = ps };
    n += 1; // the last page
    while (n < cases.len) : (n += 1) {
        const len = rnd.intRangeAtMost(usize, 1, buf.len);
        cases[n] = .{ .off = rnd.uintLessThan(usize, size - len + 1), .len = len };
    }
    for (cases) |cs| {
        @memset(buf, 0xEE);
        const rc = f.base.pMethods.*.xRead.?(&f.base, buf.ptr, @intCast(cs.len), @intCast(cs.off));
        if (rc != c.SQLITE_OK or !std.mem.eql(u8, buf[0..cs.len], expected[cs.off..][0..cs.len])) {
            std.debug.print("xRead({d} bytes at {d}): rc {d} or bytes differ\n", .{ cs.len, cs.off, rc });
            return error.TestUnexpectedResult;
        }
    }
    // Reads that run past the end: the available part, then zeros.
    for ([_]Case{ .{ .off = size - 50, .len = 100 }, .{ .off = size, .len = 10 }, .{ .off = size + 3 * ps, .len = ps } }) |cs| {
        @memset(buf, 0xEE);
        const rc = f.base.pMethods.*.xRead.?(&f.base, buf.ptr, @intCast(cs.len), @intCast(cs.off));
        try testing.expectEqual(c.SQLITE_IOERR_SHORT_READ, rc);
        const avail = if (cs.off < size) size - cs.off else 0;
        if (avail > 0) try testing.expectEqualSlices(u8, expected[cs.off..][0..avail], buf[0..avail]);
        for (buf[avail..cs.len]) |b| try testing.expectEqual(@as(u8, 0), b);
    }
    const iocap = f.base.pMethods.*.xDeviceCharacteristics.?(&f.base);
    try testing.expect(iocap & c.SQLITE_IOCAP_SUBPAGE_READ != 0);
    try testing.expect(iocap & c.SQLITE_IOCAP_POWERSAFE_OVERWRITE != 0);
}

test "read: overlay pages, holes and the end of file through xRead" {
    const gpa = testing.allocator;
    var tmp = try fixtures.Tmp.init(gpa);
    defer tmp.deinit(gpa);
    const ps: u32 = 1024;
    const path = try tmp.file(gpa, "f.db");
    defer gpa.free(path);
    try fixtures.create(gpa, path, .{ .page_size = ps, .seed = 7, .t1_rows = 50, .t2_rows = 20, .deletes = 0 });
    const bytes = try tmp.dir.dir.readFileAlloc(testing.io, "f.db", gpa, .unlimited);
    defer gpa.free(bytes);
    const base_pages: u32 = @intCast(bytes.len / ps);

    const db = try ramus.Db.open(path, .{ .allocator = gpa });
    defer db.close() catch unreachable;
    const snap = try db.snapshot();
    defer snap.release();
    const br = try snap.branch(.{});
    defer br.close() catch unreachable;

    // Page 3 held by the overlay with marker bytes; the file grows by three
    // pages that read as zeros (holes). Built before the connection is opened,
    // which reads only page 1; no SQL runs on this altered database.
    const marker = try gpa.alloc(u8, ps);
    defer gpa.free(marker);
    @memset(marker, 0x5A);
    try br.overlay.put(3, marker);
    try br.overlay.truncate(base_pages + 3);
    const expected = try gpa.alloc(u8, bytes.len + 3 * ps);
    defer gpa.free(expected);
    @memcpy(expected[0..bytes.len], bytes);
    @memcpy(expected[2 * ps ..][0..ps], marker);
    @memset(expected[bytes.len..], 0);

    const conn = try br.open(.{});
    defer sql.close(conn);
    var prng = std.Random.DefaultPrng.init(3);
    try checkDirectReads(gpa, vfs.fileOf(conn).?, expected, ps, prng.random());
}

test "read: Db.open rejects unusable base files" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = try fixtures.Tmp.init(gpa);
    defer tmp.deinit(gpa);
    const good = try tmp.file(gpa, "good.db");
    defer gpa.free(good);
    try fixtures.create(gpa, good, .{ .page_size = 4096, .seed = 1, .t1_rows = 20, .t2_rows = 5, .deletes = 0 });
    const bytes = try tmp.dir.dir.readFileAlloc(io, "good.db", gpa, .unlimited);
    defer gpa.free(bytes);

    const Case = struct { name: []const u8, data: []const u8, side: ?[]const u8 = null, want: ramus.Error, msg: []const u8 };
    var wal = try gpa.dupe(u8, bytes);
    defer gpa.free(wal);
    wal[18] = 2;
    wal[19] = 2;
    const ragged = try std.mem.concat(gpa, u8, &.{ bytes, "extra" });
    defer gpa.free(ragged);
    var bad_ps = try gpa.dupe(u8, bytes);
    defer gpa.free(bad_ps);
    std.mem.writeInt(u16, bad_ps[16..18], 3000, .big);
    const text = try gpa.alloc(u8, 5000);
    defer gpa.free(text);
    @memset(text, 'h');
    const cases = [_]Case{
        .{ .name = "text.db", .data = text, .want = error.Format, .msg = "not a SQLite database" },
        .{ .name = "tiny.db", .data = bytes[0..50], .want = error.Format, .msg = "too small" },
        .{ .name = "wal.db", .data = wal, .want = error.Format, .msg = "WAL format" },
        .{ .name = "ragged.db", .data = ragged, .want = error.Format, .msg = "not a multiple" },
        .{ .name = "badps.db", .data = bad_ps, .want = error.Format, .msg = "invalid page size" },
        .{ .name = "hot.db", .data = bytes, .side = "-journal", .want = error.Format, .msg = "-journal exists" },
        .{ .name = "walside.db", .data = bytes, .side = "-wal", .want = error.Format, .msg = "-wal exists" },
    };
    for (cases) |cs| {
        try tmp.dir.dir.writeFile(io, .{ .sub_path = cs.name, .data = cs.data });
        if (cs.side) |suffix| {
            const side = try std.mem.concat(gpa, u8, &.{ cs.name, suffix });
            defer gpa.free(side);
            try tmp.dir.dir.writeFile(io, .{ .sub_path = side, .data = "" });
        }
        const path = try tmp.file(gpa, cs.name);
        defer gpa.free(path);
        try testing.expectError(cs.want, ramus.Db.open(path, .{ .allocator = gpa }));
        if (std.mem.indexOf(u8, ramus.lastMessage(), cs.msg) == null) {
            std.debug.print("{s}: message \"{s}\" lacks \"{s}\"\n", .{ cs.name, ramus.lastMessage(), cs.msg });
            return error.TestUnexpectedResult;
        }
    }
    const missing = try tmp.file(gpa, "missing.db");
    defer gpa.free(missing);
    try testing.expectError(error.Io, ramus.Db.open(missing, .{ .allocator = gpa }));
}

test "read: a base changed after open is refused at the next connection open" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = try fixtures.Tmp.init(gpa);
    defer tmp.deinit(gpa);
    const path = try tmp.file(gpa, "base.db");
    defer gpa.free(path);
    try fixtures.create(gpa, path, .{ .page_size = 4096, .seed = 2, .t1_rows = 20, .t2_rows = 5, .deletes = 0 });
    const bytes = try tmp.dir.dir.readFileAlloc(io, "base.db", gpa, .unlimited);
    defer gpa.free(bytes);

    // Two changes: rewriting identical bytes (only the times change) and
    // appending a page.
    for (0..2) |round| {
        const db = try ramus.Db.open(path, .{ .allocator = gpa });
        defer db.close() catch unreachable;
        const snap = try db.snapshot();
        defer snap.release();
        const br = try snap.branch(.{});
        defer br.close() catch unreachable;
        {
            const conn = try br.open(.{}); // unchanged so far
            sql.close(conn);
        }
        const zeros = try gpa.alloc(u8, 4096);
        defer gpa.free(zeros);
        @memset(zeros, 0);
        const data = if (round == 0) bytes else try std.mem.concat(gpa, u8, &.{ bytes, zeros });
        defer if (round != 0) gpa.free(data);
        // Make sure the timestamp moves even on a coarse clock.
        try io.sleep(.fromMilliseconds(5), .awake);
        try tmp.dir.dir.writeFile(io, .{ .sub_path = "base.db", .data = data });
        try testing.expectError(error.Format, br.open(.{}));
        try testing.expect(std.mem.indexOf(u8, ramus.lastMessage(), "changed after it was opened") != null);
        try testing.expectError(error.Format, snap.open());
        try testing.expect(!br.isOpen());
    }
}

// --- test-long: a base larger than 1 GiB ----------------------------------------------

const big_rows = 280_000; // ~1 row per 4 KiB page: about 1.15 GB
const big_dir = ".zig-cache/ramus-fixtures";
const big_name = "big-4096-v1.db";

/// Generates the >1 GiB fixture once (atomically: temp name, then rename).
fn bigFixture(gpa: std.mem.Allocator) ![:0]u8 {
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, big_dir);
    const rel = big_dir ++ "/" ++ big_name;
    const path = try cwd.realPathFileAlloc(io, big_dir, gpa);
    defer gpa.free(path);
    const full = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ path, big_name }, 0);
    errdefer gpa.free(full);
    if (cwd.access(io, rel, .{})) |_| {
        return full;
    } else |_| {}
    const partial = try std.fmt.allocPrintSentinel(gpa, "{s}.partial", .{full}, 0);
    defer gpa.free(partial);
    cwd.deleteFile(io, big_dir ++ "/" ++ big_name ++ ".partial") catch {};
    std.debug.print("\ngenerating {s} (once)...\n", .{rel});
    {
        const db = try sql.open(partial, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, "unix");
        defer sql.close(db);
        try sql.exec(db, "PRAGMA page_size=4096; PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;");
        try sql.exec(db, "CREATE TABLE big(id INTEGER PRIMARY KEY, k INTEGER, pad BLOB)");
        var buf: [256]u8 = undefined;
        try sql.exec(db, try std.fmt.bufPrintSentinel(&buf,
            \\WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < {d})
            \\INSERT INTO big SELECT i, (i * 7919) % {d}, randomblob(3900) FROM r
        , .{ big_rows, big_rows }, 0));
        try sql.exec(db, "CREATE INDEX big_k ON big(k)");
    }
    try cwd.rename(big_dir ++ "/" ++ big_name ++ ".partial", cwd, rel, io);
    return full;
}

test "read: a base larger than 1 GiB (lock-byte page) matches the unix VFS" {
    if (!test_options.long) return error.SkipZigTest;
    const gpa = testing.allocator;
    const path = try bigFixture(gpa);
    defer gpa.free(path);

    const db = try ramus.Db.open(path, .{ .allocator = gpa });
    defer db.close() catch unreachable;
    try testing.expect(@as(u64, db.base_pages) * db.page_size > 1 << 30);
    const snap = try db.snapshot();
    defer snap.release();
    const br = try snap.branch(.{});
    defer br.close() catch unreachable;
    const unix_conn = try sql.open(path, c.SQLITE_OPEN_READONLY, "unix");
    defer sql.close(unix_conn);
    const conn = try br.open(.{});
    defer sql.close(conn);

    const queries = [_][:0]const u8{
        "PRAGMA page_count",
        "SELECT count(*), sum(k), sum(length(pad)) FROM big",
        // Rows stored around the lock-byte page (page 262145 at 4 KiB pages).
        "SELECT id, k, hex(substr(pad, 1, 16)) FROM big WHERE id BETWEEN 261000 AND 263500 ORDER BY id",
        "SELECT id, k FROM big INDEXED BY big_k WHERE k BETWEEN 1000 AND 1300 ORDER BY k",
        "SELECT name, count(*) FROM dbstat GROUP BY name ORDER BY name",
        "PRAGMA integrity_check",
    };
    for (queries) |q| try fixtures.expectSameRows(gpa, q, unix_conn, conn);

    // Direct reads across offset 2^30 against the file's bytes.
    const fd = os.ramus_os_open_readonly(path);
    try testing.expect(fd >= 0);
    defer _ = os.ramus_os_close(fd);
    const f = vfs.fileOf(conn).?;
    var want: [3 * 4096]u8 = undefined;
    var got: [3 * 4096]u8 = undefined;
    for ([_]u64{ (1 << 30) - 4096, (1 << 30) - 100, 1 << 30, (1 << 30) + 4096 - 7 }) |off| {
        try testing.expectEqual(@as(i64, want.len), os.ramus_os_pread(fd, &want, want.len, @intCast(off)));
        try testing.expectEqual(c.SQLITE_OK, f.base.pMethods.*.xRead.?(&f.base, &got, want.len, @intCast(off)));
        try testing.expectEqualSlices(u8, &want, &got);
    }
}
