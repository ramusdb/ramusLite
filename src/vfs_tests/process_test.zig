//! Multi-process safety (VFS step 5c). Sharing branches between processes is
//! out of scope; these tests check that several processes on one base cannot
//! hurt it or each other, and that misuse gives clear errors.
//!
//! * Spawned processes: 4 copies of `mp_helper` (started with posix_spawn,
//!   not fork) open the same base at once, branch and fork it, and check
//!   random writes against their own oracles. Afterwards the base is
//!   byte-identical and its size, mtime, ctime and inode are unchanged.
//!   Again with the base `chmod 444`.
//! * `fork()` after `ramus_db_open`: in the child every ramus call on an
//!   inherited handle returns RAMUS_MISUSE with a message naming fork() and
//!   changes no reference count; inherited connections cannot read pages that
//!   are not cached, cannot write, and close without touching the parent's
//!   handles; the parent's snapshot name does not open; a db opened in the
//!   child works. The child reports through its exit status.
//! * Foreign names: a ramus name not registered in this process (a closed
//!   branch, another process's snapshot, a forged id, the old name format)
//!   gives SQLITE_CANTOPEN, also through ATTACH, and creates no file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const ramus = @import("../ramus.zig");
const capi = @import("../c_api.zig");
const registry = @import("../registry.zig");
const os = @import("../os.zig");
const sql = @import("sql.zig");
const fixtures = @import("fixtures.zig");
const test_options = @import("test_options");

extern fn ramus_test_spawn(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern fn ramus_test_wait(pid: c_int) c_int;
extern fn ramus_test_fork() c_int;
extern fn ramus_test_exit(code: c_int) noreturn;

const Base = struct {
    tmp: fixtures.Tmp,
    path: [:0]u8,

    fn init(gpa: Allocator) !Base {
        var tmp = try fixtures.Tmp.init(gpa);
        errdefer tmp.deinit(gpa);
        const path = try tmp.file(gpa, "base.db");
        errdefer gpa.free(path);
        try fixtures.create(gpa, path, .{ .page_size = 4096, .seed = 5 });
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(b: *Base, gpa: Allocator) void {
        _ = std.c.chmod(b.path, 0o644);
        gpa.free(b.path);
        b.tmp.deinit(gpa);
    }

    /// Hash of the bytes and the identity of the file.
    fn fingerprint(b: *Base, gpa: Allocator) !struct { hash: u64, st: os.Stat } {
        const bytes = try b.tmp.dir.dir.readFileAlloc(testing.io, "base.db", gpa, .unlimited);
        defer gpa.free(bytes);
        var st: os.Stat = undefined;
        try testing.expectEqual(@as(c_int, 0), os.ramus_os_stat_path(b.path, &st));
        return .{ .hash = std.hash.Wyhash.hash(0, bytes), .st = st };
    }
};

fn spawnHelper(gpa: Allocator, args: []const []const u8) !c_int {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer {
        for (argv.items) |a| if (a) |p| gpa.free(std.mem.span(p));
        argv.deinit(gpa);
    }
    try argv.append(gpa, try gpa.dupeSentinel(u8, test_options.mp_helper, 0));
    for (args) |a| try argv.append(gpa, try gpa.dupeSentinel(u8, a, 0));
    try argv.append(gpa, null);
    const pid = ramus_test_spawn(argv.items[0].?, @ptrCast(argv.items.ptr));
    if (pid < 0) {
        std.debug.print("posix_spawn {s}: errno {d}\n", .{ test_options.mp_helper, -pid });
        return error.Spawn;
    }
    return pid;
}

test "processes: 4 spawned processes on one base leave it byte-identical (also with chmod 444)" {
    const gpa = testing.allocator;
    var base = try Base.init(gpa);
    defer base.deinit(gpa);
    const before = try base.fingerprint(gpa);
    const ops: usize = if (test_options.long) 600 else 150;
    var ops_buf: [16]u8 = undefined;
    const ops_text = try std.fmt.bufPrint(&ops_buf, "{d}", .{ops});

    for ([_]bool{ false, true }) |read_only| {
        if (read_only) try testing.expectEqual(@as(c_int, 0), std.c.chmod(base.path, 0o444));
        var pids: [4]c_int = undefined;
        for (&pids, 0..) |*pid, i| {
            var seed_buf: [16]u8 = undefined;
            const seed = try std.fmt.bufPrint(&seed_buf, "{d}", .{i + @as(usize, if (read_only) 10 else 0)});
            pid.* = try spawnHelper(gpa, &.{ "run", base.path, base.tmp.path, seed, ops_text });
        }
        for (pids, 0..) |pid, i| {
            const status = ramus_test_wait(pid);
            if (status != 0) {
                std.debug.print("helper {d} (read_only={}) exited with {d}\n", .{ i, read_only, status });
                return error.TestUnexpectedResult;
            }
        }
        const after = try base.fingerprint(gpa);
        try testing.expectEqual(before.hash, after.hash);
        try testing.expectEqual(before.st.size, after.st.size);
        try testing.expectEqual(before.st.ino, after.st.ino);
        try testing.expectEqual(before.st.dev, after.st.dev);
        try testing.expectEqual(before.st.mtime_ns, after.st.mtime_ns);
        if (!read_only) try testing.expectEqual(before.st.ctime_ns, after.st.ctime_ns); // chmod changes ctime
        // No side files next to the base.
        for ([_][]const u8{ "-journal", "-wal", "-shm" }) |suffix| {
            const side = try std.mem.concatWithSentinel(gpa, u8, &.{ base.path, suffix }, 0);
            defer gpa.free(side);
            try testing.expectEqual(@as(c_int, 0), os.ramus_os_exists(side));
        }
    }
    std.debug.print("processes: 2 x 4 helpers x 3 branches + 3 forks, {d} statements per branch: base unchanged\n", .{ops});
}

// --- fork() after open ------------------------------------------------------------------

const misuse: c_int = @backingInt(ramus.Code.misuse);

/// The checks the forked child runs; returns the number of the first failing
/// check (its exit status), or 0.
fn childChecks(gpa: Allocator, base_path: [:0]const u8, db: *ramus.Db, snap: *ramus.Snapshot, br: *ramus.Branch, bconn: *c.sqlite3, sconn: *c.sqlite3, uri: [:0]const u8) u8 {
    var n: u8 = 0;
    const live_s = db.live_snapshots.load(.monotonic);
    const live_b = db.live_branches.load(.monotonic);
    const refs = snap.refs.load(.monotonic);
    const names = registry.count();
    const checks = struct {
        fn misuseWithFork(rc: c_int) bool {
            return rc == misuse and std.mem.indexOf(u8, std.mem.span(capi.ramus_errmsg()), "fork()") != null;
        }
        fn noop(_: ?*anyopaque, _: u32) callconv(.c) void {}
        fn noobj(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8, _: u32) callconv(.c) void {}
    };
    var s_out: ?*ramus.Snapshot = null;
    var b_out: ?*ramus.Branch = null;
    var c_out: ?*c.sqlite3 = null;
    var stats: capi.Stats = undefined;
    var usage: capi.BranchStats = undefined;
    var buf: [256]u8 = undefined;
    const results = [_]bool{
        checks.misuseWithFork(capi.ramus_db_snapshot(db, &s_out)) and s_out == null,
        checks.misuseWithFork(capi.ramus_db_stats(db, &stats)),
        checks.misuseWithFork(capi.ramus_db_close(db)),
        checks.misuseWithFork(capi.ramus_snapshot_branch(snap, null, &b_out)) and b_out == null,
        checks.misuseWithFork(capi.ramus_snapshot_open(snap, &c_out)) and c_out == null,
        checks.misuseWithFork(capi.ramus_snapshot_name(snap, &buf, buf.len)),
        checks.misuseWithFork(capi.ramus_flatten(snap, "/nonexistent-dir/x.db")),
        checks.misuseWithFork(capi.ramus_diff(snap, snap, checks.noop, null, null)),
        checks.misuseWithFork(capi.ramus_diff_tables(snap, snap, checks.noobj, null)),
        checks.misuseWithFork(capi.ramus_branch_open(br, null, &c_out)) and c_out == null,
        checks.misuseWithFork(capi.ramus_branch_snapshot(br, &s_out)) and s_out == null,
        checks.misuseWithFork(capi.ramus_branch_fork(br, null, &b_out)) and b_out == null,
        checks.misuseWithFork(capi.ramus_branch_set_limit(br, 1)) and br.limit == 0,
        checks.misuseWithFork(capi.ramus_branch_stats(br, &usage)),
        checks.misuseWithFork(capi.ramus_branch_close(br)),
        blk: {
            capi.ramus_snapshot_release(snap); // does nothing in the child
            break :blk snap.refs.load(.monotonic) == refs;
        },
        // Inherited connections: a page that is not cached cannot be read
        // (10-page caches, a full scan), a write cannot reach the file.
        c.sqlite3_exec(sconn, "SELECT count(*), sum(length(c)) FROM t1", null, null, null) != c.SQLITE_OK,
        c.sqlite3_exec(bconn, "SELECT count(*), sum(length(c)) FROM t1", null, null, null) != c.SQLITE_OK,
        c.sqlite3_exec(bconn, "UPDATE t1 SET a = 1", null, null, null) != c.SQLITE_OK,
        // Closing them changes nothing of the parent's handles.
        c.sqlite3_close(sconn) == c.SQLITE_OK and snap.refs.load(.monotonic) == refs,
        c.sqlite3_close(bconn) == c.SQLITE_OK,
        db.live_snapshots.load(.monotonic) == live_s and db.live_branches.load(.monotonic) == live_b and registry.count() == names,
        // The parent's snapshot name is not registered in the child.
        blk: {
            var conn: ?*c.sqlite3 = null;
            const rc = c.sqlite3_open_v2(uri, &conn, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_URI, null);
            _ = c.sqlite3_close(conn);
            break :blk rc == c.SQLITE_CANTOPEN;
        },
        // The child can open the base itself.
        blk: {
            const db2 = ramus.Db.open(base_path, .{ .allocator = gpa }) catch break :blk false;
            defer db2.close() catch {};
            const s2 = db2.snapshot() catch break :blk false;
            defer s2.release();
            const conn = s2.open() catch break :blk false;
            defer sql.close(conn);
            break :blk c.sqlite3_exec(conn, "SELECT count(*) FROM t1", null, null, null) == c.SQLITE_OK;
        },
    };
    for (results, 1..) |ok, i| {
        if (!ok) {
            std.debug.print("fork child: check {d} failed ({s})\n", .{ i, ramus.lastMessage() });
            if (n == 0) n = @intCast(i);
        }
    }
    return n;
}

test "processes: after fork(), inherited handles give RAMUS_MISUSE in the child and change nothing" {
    const gpa = std.heap.c_allocator; // the child never frees through a test allocator
    var base = try Base.init(testing.allocator);
    defer base.deinit(testing.allocator);
    const db = try ramus.Db.open(base.path, .{});
    defer db.close() catch unreachable;
    const snap = try db.snapshot();
    defer snap.release();
    const br = try snap.branch(.{});
    defer br.close() catch unreachable;
    const bconn = try br.open(.{ .cache_size = 10 });
    defer sql.close(bconn);
    try sql.exec(bconn, "UPDATE t1 SET b = 'parent' WHERE id < 30");
    const sconn = try snap.open();
    defer sql.close(sconn);
    try sql.exec(sconn, "PRAGMA cache_size=10");
    var uri_buf: [256]u8 = undefined;
    const uri = try snap.uri(&uri_buf);
    const before = db.stats();

    const pid = ramus_test_fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) ramus_test_exit(childChecks(gpa, base.path, db, snap, br, bconn, sconn, uri));
    const status = ramus_test_wait(pid);
    if (status != 0) {
        std.debug.print("fork child exited with {d} (the number of the first failing check)\n", .{status});
        return error.TestUnexpectedResult;
    }
    // The parent's handles are untouched and work.
    try testing.expectEqualDeep(before, db.stats());
    const got = try sql.scalar(testing.allocator, bconn, "SELECT count(*) FROM t1 WHERE b = 'parent'");
    defer testing.allocator.free(got);
    try testing.expect(!std.mem.eql(u8, got, "0"));
    try sql.exec(bconn, "UPDATE t1 SET a = 2 WHERE id < 10");
    const n = try sql.scalar(testing.allocator, sconn, "SELECT count(*) FROM t1");
    testing.allocator.free(n);
}

// --- foreign names ----------------------------------------------------------------------

/// Names of the entries of the working directory, sorted (to show that
/// nothing was created).
fn cwdEntries(gpa: Allocator) ![][]u8 {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |e| gpa.free(e);
        list.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| try list.append(gpa, try gpa.dupe(u8, e.name));
    std.mem.sortUnstable([]u8, list.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return list.toOwnedSlice(gpa);
}

fn freeEntries(gpa: Allocator, e: [][]u8) void {
    for (e) |x| gpa.free(x);
    gpa.free(e);
}

/// Opening `name` (a plain path or a URI) with the ramus VFS must give
/// SQLITE_CANTOPEN, read-only and read-write-create, and ATTACH must fail;
/// neither the path nor its parent directory may exist afterwards.
fn expectCantOpen(gpa: Allocator, name: []const u8) !void {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    for ([_]c_int{ c.SQLITE_OPEN_READONLY, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE }) |flags| {
        var conn: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(z, &conn, flags | c.SQLITE_OPEN_URI, "ramus");
        _ = c.sqlite3_close(conn);
        if (rc != c.SQLITE_CANTOPEN) {
            std.debug.print("opening {s} (flags 0x{x}) gave {d}, expected SQLITE_CANTOPEN\n", .{ name, flags, rc });
            return error.TestUnexpectedResult;
        }
    }
    const mem = try sql.open(":memory:", c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, "unix");
    defer sql.close(mem);
    const attach = if (std.mem.startsWith(u8, name, "file:"))
        try std.fmt.allocPrintSentinel(gpa, "ATTACH '{s}' AS x", .{name}, 0)
    else
        try std.fmt.allocPrintSentinel(gpa, "ATTACH 'file:{s}?vfs=ramus' AS x", .{name}, 0);
    defer gpa.free(attach);
    try testing.expect(c.sqlite3_exec(mem, attach, null, null, null) != c.SQLITE_OK);
    // The file path inside the name, and its parent.
    var path = name;
    if (std.mem.startsWith(u8, path, "file:")) path = path[5..];
    if (std.mem.indexOfScalar(u8, path, '?')) |q| path = path[0..q];
    const pz = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(pz);
    try testing.expectEqual(@as(c_int, 0), os.ramus_os_exists(pz));
    const parent = try gpa.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
    defer gpa.free(parent);
    if (!std.mem.eql(u8, parent, "/")) try testing.expectEqual(@as(c_int, 0), os.ramus_os_exists(parent));
}

test "processes: a ramus name not registered in this process gives SQLITE_CANTOPEN and creates no file" {
    const gpa = testing.allocator;
    var base = try Base.init(gpa);
    defer base.deinit(gpa);
    const entries_before = try cwdEntries(gpa);
    defer freeEntries(gpa, entries_before);

    const db = try ramus.Db.open(base.path, .{});
    defer db.close() catch unreachable;
    const snap = try db.snapshot();
    defer snap.release();

    // A closed branch.
    {
        const br = try snap.branch(.{});
        const name = try gpa.dupe(u8, br.name);
        defer gpa.free(name);
        try br.close();
        try expectCantOpen(gpa, name);
    }
    // A released snapshot (its URI).
    {
        const s2 = try db.snapshot();
        var buf: [256]u8 = undefined;
        const uri = try gpa.dupe(u8, try s2.uri(&buf));
        defer gpa.free(uri);
        s2.release();
        try expectCantOpen(gpa, uri);
    }
    // Forged: this process's nonce with an id never issued, another db id, the
    // old name format without a nonce.
    {
        const forged = try registry.makeName(gpa, db.id, .snapshot, std.math.maxInt(u32));
        defer gpa.free(forged);
        try expectCantOpen(gpa, forged);
        const other_db = try registry.makeName(gpa, db.id + 1_000_000, .snapshot, snap.id);
        defer gpa.free(other_db);
        try expectCantOpen(gpa, other_db);
        var old_buf: [64]u8 = undefined;
        try expectCantOpen(gpa, try std.fmt.bufPrint(&old_buf, "/ramus/{d}/s{d}", .{ db.id, snap.id }));
        // Our live snapshot's own db and snapshot ids under another nonce, as
        // another process could produce them: only the nonce tells them apart.
        const alias = try gpa.dupe(u8, snap.name);
        defer gpa.free(alias);
        const at = registry.prefix.len;
        alias[at] = if (alias[at] == '0') '1' else '0';
        try expectCantOpen(gpa, alias);
    }
    // Another process's live snapshot, whose ids may well equal ours.
    {
        const out = try base.tmp.file(gpa, "name.txt");
        defer gpa.free(out);
        const pid = try spawnHelper(gpa, &.{ "name", base.path, out });
        const done = try std.fmt.allocPrintSentinel(gpa, "{s}.done", .{out}, 0);
        defer gpa.free(done);
        var waited: usize = 0;
        while (os.ramus_os_exists(out) != 1) : (waited += 10) {
            if (waited > 30_000) return error.Timeout;
            _ = c.sqlite3_sleep(10);
        }
        _ = c.sqlite3_sleep(20); // let the helper finish writing
        const name = try base.tmp.dir.dir.readFileAlloc(testing.io, "name.txt", gpa, .unlimited);
        defer gpa.free(name);
        try testing.expect(std.mem.startsWith(u8, name, "file:/ramus/"));
        const failure = expectCantOpen(gpa, name);
        try base.tmp.dir.dir.writeFile(testing.io, .{ .sub_path = "name.txt.done", .data = "" });
        try testing.expectEqual(@as(c_int, 0), ramus_test_wait(pid));
        try failure;
    }
    const entries_after = try cwdEntries(gpa);
    defer freeEntries(gpa, entries_after);
    try testing.expectEqualDeep(entries_before, entries_after);
}
