//! The C ABI declared in `include/ramus.h`; root of libramus.a. Each export is
//! a thin wrapper over `ramus.zig` (also `pub`, for the Zig tests): it validates pointers (RAMUS_MISUSE),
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
pub const Stats = extern struct {
    overlay_bytes: u64,
    live_snapshots: u64,
    live_branches: u64,
    branch_owned_bytes: u64,
    poisoned_branches: u64,
};
pub const BranchOptions = extern struct { memory_limit: u64 };
pub const BranchStats = extern struct {
    owned_bytes: u64,
    memory_limit: u64,
    refusals: u64,
    page_count: u32,
    poisoned: c_int,
};
pub const Bounds = extern struct { a_page_count: u32, a_base_limit: u32, b_page_count: u32, b_base_limit: u32 };

fn branchOptions(opts: ?*const BranchOptions) ramus.BranchOptions {
    return if (opts) |o| .{ .memory_limit = o.memory_limit } else .{};
}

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

pub export fn ramus_errstr(code: c_int) [*:0]const u8 {
    return ramus.Code.describe(@fromBackingInt(@intCast(code))).ptr;
}

pub export fn ramus_errmsg() [*:0]const u8 {
    return ramus.lastMessage().ptr;
}

pub export fn ramus_db_open(path: ?[*:0]const u8, opts: ?*const DbOptions, out: ?*?*ramus.Db) c_int {
    const o = out orelse return misuse("ramus_db_open: out is NULL");
    o.* = null;
    const p = path orelse return misuse("ramus_db_open: path is NULL");
    if (opts) |x| if (x.reserved != 0) return misuse("ramus_db_open: options.reserved must be 0");
    if (initSqlite()) |e| return e;
    o.* = ramus.Db.open(std.mem.span(p), .{}) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_db_close(db: ?*ramus.Db) c_int {
    const d = db orelse return misuse("ramus_db_close: db is NULL");
    d.close() catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_db_snapshot(db: ?*ramus.Db, out: ?*?*ramus.Snapshot) c_int {
    const o = out orelse return misuse("ramus_db_snapshot: out is NULL");
    o.* = null;
    const d = db orelse return misuse("ramus_db_snapshot: db is NULL");
    o.* = d.snapshot() catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_db_stats(db: ?*ramus.Db, out: ?*Stats) c_int {
    const d = db orelse return misuse("ramus_db_stats: db is NULL");
    const o = out orelse return misuse("ramus_db_stats: out is NULL");
    d.checkProcess() catch |e| return rc(e);
    const s = d.stats();
    o.* = .{
        .overlay_bytes = s.overlay_bytes,
        .live_snapshots = s.live_snapshots,
        .live_branches = s.live_branches,
        .branch_owned_bytes = s.branch_owned_bytes,
        .poisoned_branches = s.poisoned_branches,
    };
    return RAMUS_OK;
}

pub export fn ramus_snapshot_branch(s: ?*ramus.Snapshot, opts: ?*const BranchOptions, out: ?*?*ramus.Branch) c_int {
    const o = out orelse return misuse("ramus_snapshot_branch: out is NULL");
    o.* = null;
    const snap = s orelse return misuse("ramus_snapshot_branch: snapshot is NULL");
    o.* = snap.branch(branchOptions(opts)) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_snapshot_release(s: ?*ramus.Snapshot) void {
    // In a fork child that inherited the snapshot, release does nothing.
    if (s) |snap| snap.release();
}

pub export fn ramus_snapshot_open(s: ?*ramus.Snapshot, out: ?*?*c.sqlite3) c_int {
    const o = out orelse return misuse("ramus_snapshot_open: out is NULL");
    o.* = null;
    const snap = s orelse return misuse("ramus_snapshot_open: snapshot is NULL");
    o.* = snap.open() catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_snapshot_name(s: ?*ramus.Snapshot, buf: ?[*]u8, len: usize) c_int {
    const snap = s orelse return misuse("ramus_snapshot_name: snapshot is NULL");
    const b = buf orelse return misuse("ramus_snapshot_name: buf is NULL");
    _ = snap.uri(b[0..len]) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_branch_open(b: ?*ramus.Branch, opts: ?*const ConnOptions, out: ?*?*c.sqlite3) c_int {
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

pub export fn ramus_branch_snapshot(b: ?*ramus.Branch, out: ?*?*ramus.Snapshot) c_int {
    const o = out orelse return misuse("ramus_branch_snapshot: out is NULL");
    o.* = null;
    const br = b orelse return misuse("ramus_branch_snapshot: branch is NULL");
    o.* = br.snapshot() catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_branch_fork(b: ?*ramus.Branch, opts: ?*const BranchOptions, out: ?*?*ramus.Branch) c_int {
    const o = out orelse return misuse("ramus_branch_fork: out is NULL");
    o.* = null;
    const br = b orelse return misuse("ramus_branch_fork: branch is NULL");
    o.* = br.fork(branchOptions(opts)) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_branch_set_limit(b: ?*ramus.Branch, bytes: u64) c_int {
    const br = b orelse return misuse("ramus_branch_set_limit: branch is NULL");
    br.setLimit(bytes) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_branch_stats(b: ?*ramus.Branch, out: ?*BranchStats) c_int {
    const br = b orelse return misuse("ramus_branch_stats: branch is NULL");
    const o = out orelse return misuse("ramus_branch_stats: out is NULL");
    br.db.checkProcess() catch |e| return rc(e);
    const s = br.stats();
    o.* = .{
        .owned_bytes = s.owned_bytes,
        .memory_limit = s.memory_limit,
        .refusals = s.refusals,
        .page_count = s.page_count,
        .poisoned = @intFromBool(s.poisoned),
    };
    // A poisoned branch: the numbers are filled in, the call still fails.
    if (s.poisoned) return rc(ramus.fail(error.Corrupt, "branch {s} is poisoned; only ramus_branch_close works", .{br.name}));
    return RAMUS_OK;
}

const PageCallback = struct {
    f: *const fn (?*anyopaque, u32) callconv(.c) void,
    ctx: ?*anyopaque,
    fn call(self: PageCallback, pgno: u32) void {
        self.f(self.ctx, pgno);
    }
};

pub export fn ramus_diff(
    a: ?*ramus.Snapshot,
    b: ?*ramus.Snapshot,
    on_page: ?*const fn (?*anyopaque, u32) callconv(.c) void,
    ctx: ?*anyopaque,
    out: ?*Bounds,
) c_int {
    const sa = a orelse return misuse("ramus_diff: a is NULL");
    const sb = b orelse return misuse("ramus_diff: b is NULL");
    const f = on_page orelse return misuse("ramus_diff: on_page is NULL");
    const bounds = ramus.diff.pages(sa, sb, PageCallback{ .f = f, .ctx = ctx }, PageCallback.call) catch |e| return rc(e);
    if (out) |o| o.* = .{
        .a_page_count = bounds.a.page_count,
        .a_base_limit = bounds.a.base_limit,
        .b_page_count = bounds.b.page_count,
        .b_base_limit = bounds.b.base_limit,
    };
    return RAMUS_OK;
}

const ObjectCallback = struct {
    f: *const fn (?*anyopaque, [*:0]const u8, [*:0]const u8, u32) callconv(.c) void,
    ctx: ?*anyopaque,
    fn call(self: ObjectCallback, name: [:0]const u8, kind: [:0]const u8, pages: u32) void {
        self.f(self.ctx, name.ptr, kind.ptr, pages);
    }
};

pub export fn ramus_diff_tables(
    a: ?*ramus.Snapshot,
    b: ?*ramus.Snapshot,
    on_object: ?*const fn (?*anyopaque, [*:0]const u8, [*:0]const u8, u32) callconv(.c) void,
    ctx: ?*anyopaque,
) c_int {
    const sa = a orelse return misuse("ramus_diff_tables: a is NULL");
    const sb = b orelse return misuse("ramus_diff_tables: b is NULL");
    const f = on_object orelse return misuse("ramus_diff_tables: on_object is NULL");
    ramus.diff.tables(sa, sb, ObjectCallback{ .f = f, .ctx = ctx }, ObjectCallback.call) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_flatten(s: ?*ramus.Snapshot, path: ?[*:0]const u8) c_int {
    const snap = s orelse return misuse("ramus_flatten: snapshot is NULL");
    const p = path orelse return misuse("ramus_flatten: path is NULL");
    snap.flatten(std.mem.span(p)) catch |e| return rc(e);
    return RAMUS_OK;
}

pub export fn ramus_branch_close(b: ?*ramus.Branch) c_int {
    const br = b orelse return misuse("ramus_branch_close: branch is NULL");
    br.close() catch |e| return rc(e);
    return RAMUS_OK;
}

comptime {
    // The C structs in ramus.h must match these.
    std.debug.assert(@sizeOf(DbOptions) == 4);
    std.debug.assert(@sizeOf(ConnOptions) == 8);
    std.debug.assert(@sizeOf(Stats) == 40);
    std.debug.assert(@sizeOf(BranchOptions) == 8);
    std.debug.assert(@sizeOf(BranchStats) == 32);
    std.debug.assert(@sizeOf(Bounds) == 16);
}
