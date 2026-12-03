//! The C ABI declared in `include/ramus.h`; root of libramus.a. Each export is
//! a thin wrapper over `ramus.zig`: it validates pointers (RAMUS_MISUSE),
//! calls the Zig API and maps its error to a return code. The message of the
//! latest failure on the calling thread is available from `ramus_errmsg`.

const std = @import("std");
const ramus = @import("ramus.zig");
const c = @import("sqlite.zig").c;

comptime {
    // The VFS registers itself through SQLITE_EXTRA_INIT (ramus_extra_init),
    // which SQLite calls from sqlite3_initialize().
    _ = @import("vfs.zig");
}

const RAMUS_OK: c_int = @backingInt(ramus.Code.ok);

pub const DbOptions = extern struct { reserved: u32 };
pub const ConnOptions = extern struct { cache_size: i64 };
pub const Stats = extern struct { overlay_bytes: u64, live_snapshots: u64, live_branches: u64 };

fn rc(err: ramus.Error) c_int {
    return @backingInt(ramus.code(err));
}

fn misuse(comptime what: []const u8) c_int {
    return rc(ramus.fail(error.Misuse, what, .{}));
}

fn initSqlite() ?c_int {
    if (c.sqlite3_initialize() != c.SQLITE_OK) return rc(ramus.fail(error.Io, "sqlite3_initialize failed", .{}));
    return null;
}

export fn ramus_errstr(code: c_int) [*:0]const u8 {
    return ramus.Code.describe(@fromBackingInt(@intCast(code))).ptr;
}

export fn ramus_errmsg() [*:0]const u8 {
    return ramus.lastMessage().ptr;
}

export fn ramus_db_open(path: ?[*:0]const u8, opts: ?*const DbOptions, out: ?*?*ramus.Db) c_int {
    const o = out orelse return misuse("ramus_db_open: out is NULL");
    o.* = null;
    const p = path orelse return misuse("ramus_db_open: path is NULL");
    if (opts) |x| if (x.reserved != 0) return misuse("ramus_db_open: options.reserved must be 0");
    if (initSqlite()) |e| return e;
    o.* = ramus.Db.open(std.mem.span(p), .{}) catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_db_close(db: ?*ramus.Db) c_int {
    const d = db orelse return misuse("ramus_db_close: db is NULL");
    d.close() catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_db_snapshot(db: ?*ramus.Db, out: ?*?*ramus.Snapshot) c_int {
    const o = out orelse return misuse("ramus_db_snapshot: out is NULL");
    o.* = null;
    const d = db orelse return misuse("ramus_db_snapshot: db is NULL");
    o.* = d.snapshot() catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_db_stats(db: ?*ramus.Db, out: ?*Stats) c_int {
    const d = db orelse return misuse("ramus_db_stats: db is NULL");
    const o = out orelse return misuse("ramus_db_stats: out is NULL");
    const s = d.stats();
    o.* = .{ .overlay_bytes = s.overlay_bytes, .live_snapshots = s.live_snapshots, .live_branches = s.live_branches };
    return RAMUS_OK;
}

export fn ramus_snapshot_branch(s: ?*ramus.Snapshot, out: ?*?*ramus.Branch) c_int {
    const o = out orelse return misuse("ramus_snapshot_branch: out is NULL");
    o.* = null;
    const snap = s orelse return misuse("ramus_snapshot_branch: snapshot is NULL");
    o.* = snap.branch() catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_snapshot_release(s: ?*ramus.Snapshot) void {
    if (s) |snap| snap.release();
}

export fn ramus_snapshot_open(s: ?*ramus.Snapshot, out: ?*?*c.sqlite3) c_int {
    const o = out orelse return misuse("ramus_snapshot_open: out is NULL");
    o.* = null;
    const snap = s orelse return misuse("ramus_snapshot_open: snapshot is NULL");
    o.* = snap.open() catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_snapshot_name(s: ?*ramus.Snapshot, buf: ?[*]u8, len: usize) c_int {
    const snap = s orelse return misuse("ramus_snapshot_name: snapshot is NULL");
    const b = buf orelse return misuse("ramus_snapshot_name: buf is NULL");
    _ = snap.uri(b[0..len]) catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_branch_open(b: ?*ramus.Branch, opts: ?*const ConnOptions, out: ?*?*c.sqlite3) c_int {
    const o = out orelse return misuse("ramus_branch_open: out is NULL");
    o.* = null;
    const br = b orelse return misuse("ramus_branch_open: branch is NULL");
    var options: ramus.ConnOptions = .{};
    if (opts) |x| if (x.cache_size != 0) {
        options.cache_size = x.cache_size;
    };
    o.* = br.open(options) catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_branch_snapshot(b: ?*ramus.Branch, out: ?*?*ramus.Snapshot) c_int {
    const o = out orelse return misuse("ramus_branch_snapshot: out is NULL");
    o.* = null;
    const br = b orelse return misuse("ramus_branch_snapshot: branch is NULL");
    o.* = br.snapshot() catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_flatten(s: ?*ramus.Snapshot, path: ?[*:0]const u8) c_int {
    const snap = s orelse return misuse("ramus_flatten: snapshot is NULL");
    const p = path orelse return misuse("ramus_flatten: path is NULL");
    snap.flatten(std.mem.span(p)) catch |e| return rc(e);
    return RAMUS_OK;
}

export fn ramus_branch_close(b: ?*ramus.Branch) c_int {
    const br = b orelse return misuse("ramus_branch_close: branch is NULL");
    br.close() catch |e| return rc(e);
    return RAMUS_OK;
}

comptime {
    // The C structs in ramus.h must match these.
    std.debug.assert(@sizeOf(DbOptions) == 4);
    std.debug.assert(@sizeOf(ConnOptions) == 8);
    std.debug.assert(@sizeOf(Stats) == 24);
}
