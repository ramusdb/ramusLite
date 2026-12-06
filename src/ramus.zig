//! ramusLite's Zig API. The C API (`c_api.zig`, `include/ramus.h`) is a thin
//! layer over it; the VFS (`vfs.zig`) serves the files of the connections
//! opened here.
//!
//! Objects:
//! * `Db`: the read-only base file, shared by everything below. Tracks how many
//!   snapshots and branches are alive; `close` refuses while any is.
//! * `Snapshot`: an immutable state (a `pagetable.Snapshot`), reference-counted.
//!   Every method is thread-safe. Read-only connections and ATTACHes hold their
//!   own reference; the page table snapshot is freed with the last one.
//! * `Branch`: a writable state (an `Overlay`) with at most one open SQLite
//!   connection. Single owner: calls on one branch must not overlap.
//!
//! Allocation: every object and every overlay byte comes from the db's
//! allocator (libc malloc by default, the allocator SQLite uses too, so memory
//! numbers are comparable across methods). Overlay pages and nodes go through
//! an atomic `Counting` wrapper, which `stats` reports. The allocator must be
//! thread-safe: the last reference to a page may be dropped on any thread.
//!
//! Errors: functions return `Error`; `code` maps it to the C return code, and
//! `lastMessage` gives a description of the latest failure on this thread.
//!
//! Processes: a db belongs to the process that opened it (`Db.pid`). After
//! `fork()`, every call on a handle inherited by the child fails with
//! `Misuse` before touching anything (no reference counts, no frees, no
//! locks), and the VFS fails the inherited connections' file calls; the
//! child may open the base again. See `registry.zig` for the fork handlers.
//!
//! Step 5: db open with header checks, snapshots, branches with read-write
//! connections, `Branch.snapshot` / `fork` (between write transactions only),
//! per-branch memory limits, `Snapshot.flatten`, the diff (`diff.zig`), and
//! the process checks.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const pagetable = @import("pagetable.zig");
const Counting = @import("counting_allocator.zig");
const registry = @import("registry.zig");
const os = @import("os.zig");
const vfs = @import("vfs.zig");
const c = @import("sqlite.zig").c;

/// For the benchmarks, which import this file as the module "ramus".
pub const sqlite_c = c;
pub const vfs_internal = vfs;
pub const page_table = pagetable;

/// `diff.pages` (ramus_diff) and `diff.tables` (ramus_diff_tables).
pub const diff = @import("diff.zig");

comptime {
    _ = vfs; // exports ramus_extra_init (SQLITE_EXTRA_INIT)
}

/// Return codes shared with the C API (`RAMUS_*` in ramus.h).
pub const Code = enum(c_int) {
    ok = 0,
    nomem = 1,
    busy = 2,
    ioerr = 3,
    format = 4,
    misuse = 5,
    corrupt = 6,
    _,

    pub fn describe(code_: Code) [:0]const u8 {
        return switch (code_) {
            .ok => "not an error",
            .nomem => "out of memory",
            .busy => "busy: handles alive, connection open or write transaction in progress",
            .ioerr => "I/O error",
            .format => "unusable base file (WAL format, hot journal, changed on disk or bad header)",
            .misuse => "invalid argument or call sequence",
            .corrupt => "branch poisoned: a write failed while SQLite was rolling back; only closing it works",
            _ => "unknown ramus return code",
        };
    }
};

pub const Error = error{ OutOfMemory, Busy, Io, Format, Misuse, Corrupt };

pub fn code(err: Error) Code {
    return switch (err) {
        error.OutOfMemory => .nomem,
        error.Busy => .busy,
        error.Io => .ioerr,
        error.Format => .format,
        error.Misuse => .misuse,
        error.Corrupt => .corrupt,
    };
}

// --- per-thread error message ----------------------------------------------------

threadlocal var message_buf: [512]u8 = undefined;
threadlocal var message_len: usize = 0;

/// Records the message for the failure about to be returned on this thread.
pub fn fail(err: Error, comptime fmt: []const u8, args: anytype) Error {
    const text = std.fmt.bufPrint(message_buf[0 .. message_buf.len - 1], fmt, args) catch
        message_buf[0 .. message_buf.len - 1];
    message_len = text.len;
    message_buf[message_len] = 0;
    return err;
}

/// The message of the latest failure on this thread ("" if none was recorded).
pub fn lastMessage() [:0]const u8 {
    message_buf[message_len] = 0;
    return message_buf[0..message_len :0];
}

pub fn clearMessage() void {
    message_len = 0;
}

// --- Db ----------------------------------------------------------------------------

pub const DbOptions = struct {
    /// Backing allocator for all objects and overlay pages of this db. Must be
    /// thread-safe. Default: libc malloc.
    allocator: Allocator = std.heap.c_allocator,
};

pub const Stats = struct {
    /// All overlay pages and nodes of this db (shared ones counted once).
    overlay_bytes: usize,
    live_snapshots: usize,
    live_branches: usize,
    /// Sum of the live branches' owned-bytes estimates (exact per branch
    /// only through `Branch.stats`).
    branch_owned_bytes: u64,
    poisoned_branches: usize,
};

pub const Db = struct {
    backing: Allocator,
    /// Overlay pages and nodes (never the handle structs).
    counting: Counting,
    fd: c_int,
    path: [:0]u8,
    page_size: u32,
    base_pages: u32,
    /// The base file at open time; checked again at every connection open.
    identity: os.Stat,
    id: u64,
    /// The process that opened the db; handles are refused in any other
    /// (a `fork()` child).
    pid: c_int,
    live_snapshots: std.atomic.Value(usize) = .init(0),
    live_branches: std.atomic.Value(usize) = .init(0),
    /// Sum of the live branches' `owned_estimate`.
    owned_bytes: std.atomic.Value(u64) = .init(0),
    poisoned_branches: std.atomic.Value(usize) = .init(0),

    /// Opens a base file read-only and checks that it is a usable rollback-mode
    /// SQLite database (see `docs/vfs.md`).
    pub fn open(path: []const u8, options: DbOptions) Error!*Db {
        registry.init();
        const gpa = options.allocator;
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(path_z);

        // A -wal or -journal next to the base may be a hot journal that stock
        // SQLite would roll back or replay; we would ignore it.
        for ([_][]const u8{ "-wal", "-journal" }) |suffix| {
            const side = try std.mem.concatWithSentinel(gpa, u8, &.{ path, suffix }, 0);
            defer gpa.free(side);
            const r = os.ramus_os_exists(side);
            if (r < 0) return fail(error.Io, "cannot check for {s}: errno {d}", .{ side, -r });
            if (r == 1) return fail(error.Format, "{s} exists next to the base (a hot journal or WAL would be ignored); " ++
                "open the base once with stock sqlite3 to recover it, then convert a copy with " ++
                "'PRAGMA journal_mode=DELETE'", .{side});
        }

        const fd = os.ramus_os_open_readonly(path_z);
        if (fd < 0) return fail(error.Io, "cannot open {s}: errno {d}", .{ path, -fd });
        errdefer _ = os.ramus_os_close(fd);
        var st: os.Stat = undefined;
        if (os.ramus_os_fstat(fd, &st) < 0) return fail(error.Io, "cannot stat {s}", .{path});

        var header: [100]u8 = undefined;
        if (st.size < header.len) return fail(error.Format, "{s}: {d} bytes, too small to be a SQLite database", .{ path, st.size });
        if (os.ramus_os_pread(fd, &header, header.len, 0) != header.len) return fail(error.Io, "cannot read the header of {s}", .{path});
        const geometry = try checkHeader(path, &header, st.size);

        const db = try gpa.create(Db);
        db.* = .{
            .backing = gpa,
            .counting = .init(gpa),
            .fd = fd,
            .path = path_z,
            .page_size = geometry.page_size,
            .base_pages = geometry.pages,
            .identity = st,
            .id = registry.newId(),
            .pid = std.c.getpid(),
        };
        return db;
    }

    const Geometry = struct { page_size: u32, pages: u32 };

    fn checkHeader(path: []const u8, header: *const [100]u8, size: u64) Error!Geometry {
        if (!std.mem.eql(u8, header[0..16], "SQLite format 3\x00"))
            return fail(error.Format, "{s} is not a SQLite database (bad header string)", .{path});
        const raw = std.mem.readInt(u16, header[16..18], .big);
        const page_size: u32 = if (raw == 1) 65536 else raw;
        if (page_size < pagetable.min_page_size or page_size > pagetable.max_page_size or !std.math.isPowerOfTwo(page_size))
            return fail(error.Format, "{s}: invalid page size {d} in the header", .{ path, raw });
        if (header[18] == 2 or header[19] == 2)
            return fail(error.Format, "{s} is in WAL format; convert a copy to rollback mode with " ++
                "sqlite3 <copy> 'PRAGMA journal_mode=DELETE' and use the copy as the base", .{path});
        if (header[18] != 1 or header[19] != 1)
            return fail(error.Format, "{s}: unsupported file format versions {d}/{d}", .{ path, header[18], header[19] });
        if (size % page_size != 0)
            return fail(error.Format, "{s}: size {d} is not a multiple of the page size {d}", .{ path, size, page_size });
        const pages = size / page_size;
        if (pages > pagetable.max_pgno) return fail(error.Format, "{s}: {d} pages, more than SQLite allows", .{ path, pages });
        return .{ .page_size = page_size, .pages = @intCast(pages) };
    }

    /// Refuses (`Busy`) while any snapshot or branch of this db is alive.
    /// May race with the release of the last handles on other threads (the
    /// result is then `Busy` or success), not with calls that create
    /// handles.
    pub fn close(db: *Db) Error!void {
        try db.checkProcess();
        const snapshots = db.live_snapshots.load(.acquire);
        const branches = db.live_branches.load(.acquire);
        if (snapshots + branches != 0)
            return fail(error.Busy, "{d} snapshot(s) and {d} branch(es) still alive", .{ snapshots, branches });
        std.debug.assert(db.counting.liveBytes() == 0);
        _ = os.ramus_os_close(db.fd);
        const gpa = db.backing;
        gpa.free(db.path);
        gpa.destroy(db);
    }

    /// `Misuse` in any process but the one that opened the db (a `fork()`
    /// child that inherited the handle). Touches nothing else.
    pub fn checkProcess(db: *const Db) Error!void {
        const now = registry.currentPid();
        if (db.pid != now)
            return fail(error.Misuse, "this handle was inherited across fork(): its ramus_db belongs to process {d}, " ++
                "this is process {d}; ramus handles and their connections cannot be used in a forked child " ++
                "(open the base again in the child with ramus_db_open)", .{ db.pid, now });
    }

    /// `Format` if the base file changed since `open` (size, times, inode).
    pub fn checkUnchanged(db: *const Db) Error!void {
        var st: os.Stat = undefined;
        if (os.ramus_os_fstat(db.fd, &st) < 0) return fail(error.Io, "cannot stat {s}", .{db.path});
        if (!st.eql(db.identity))
            return fail(error.Format, "the base {s} changed after it was opened (size {d} -> {d}); " ++
                "a base must never be written while a ramus_db uses it", .{ db.path, db.identity.size, st.size });
    }

    /// A new snapshot of the unmodified base.
    pub fn snapshot(db: *Db) Error!*Snapshot {
        try db.checkProcess();
        var ov = pagetable.Overlay.init(Charging.allocator(&db.counting), db.page_size, db.base_pages) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // the header check validated both
        };
        defer ov.deinit();
        var tree = ov.freeze();
        errdefer tree.deinit();
        return Snapshot.create(db, tree);
    }

    pub fn stats(db: *const Db) Stats {
        return .{
            .overlay_bytes = db.counting.liveBytes(),
            .live_snapshots = db.live_snapshots.load(.monotonic),
            .live_branches = db.live_branches.load(.monotonic),
            .branch_owned_bytes = db.owned_bytes.load(.monotonic),
            .poisoned_branches = db.poisoned_branches.load(.monotonic),
        };
    }

    /// Reads base bytes at `offset`; `Io` on an error or a short read (the base
    /// is never shorter than `base_pages` pages unless someone truncated it).
    pub fn readBase(db: *const Db, buf: []u8, offset: u64) Error!void {
        const r = os.ramus_os_pread(db.fd, buf.ptr, buf.len, @intCast(offset));
        if (r != @as(i64, @intCast(buf.len))) return error.Io;
    }
};

// --- Snapshot ------------------------------------------------------------------------

pub const Snapshot = struct {
    db: *Db,
    tree: pagetable.Snapshot,
    refs: std.atomic.Value(u32) = .init(1),
    id: u64,
    /// `/ramus/<nonce>/<db>/s<id>`
    name: [:0]u8,

    /// Takes ownership of `tree` on success.
    fn create(db: *Db, tree: pagetable.Snapshot) Error!*Snapshot {
        const gpa = db.backing;
        const s = try gpa.create(Snapshot);
        errdefer gpa.destroy(s);
        const id = registry.newId();
        const name = try registry.makeName(gpa, db.id, .snapshot, id);
        errdefer gpa.free(name);
        s.* = .{ .db = db, .tree = tree, .id = id, .name = name };
        try registry.add(id, .{ .snapshot = s });
        _ = db.live_snapshots.fetchAdd(1, .monotonic);
        return s;
    }

    /// Adds a reference. The caller must hold one.
    pub fn retain(s: *Snapshot) void {
        const old = s.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old > 0);
    }

    /// Drops a reference; the last one unregisters and frees the snapshot.
    /// In a `fork()` child that inherited the snapshot it does nothing (the
    /// reason is left in `lastMessage`).
    pub fn release(s: *Snapshot) void {
        s.db.checkProcess() catch return;
        registry.lock();
        const last = s.refs.fetchSub(1, .acq_rel) == 1;
        if (last) registry.removeLocked(s.id);
        registry.unlock();
        if (last) s.destroy();
    }

    fn destroy(s: *Snapshot) void {
        const db = s.db;
        s.tree.deinit();
        db.backing.free(s.name);
        db.backing.destroy(s);
        _ = db.live_snapshots.fetchSub(1, .release);
    }

    /// A new branch with the snapshot's contents. O(1); thread-safe. The
    /// branch owns nothing yet: its memory limit counts what it adds.
    pub fn branch(s: *Snapshot, options: BranchOptions) Error!*Branch {
        try s.db.checkProcess();
        var ov = s.tree.fork();
        errdefer ov.deinit();
        return Branch.create(s.db, ov, options);
    }

    /// A new read-only connection on the snapshot (holds its own reference
    /// while open). Thread-safe.
    pub fn open(s: *Snapshot) Error!*c.sqlite3 {
        try s.db.checkProcess();
        try s.db.checkUnchanged();
        return openConnection(s.name, c.SQLITE_OPEN_READONLY);
    }

    /// Writes the snapshot as a regular database file at `path`: every page
    /// 1..page_count (overlay, base or zeros) into a temporary file next to
    /// it, fsync, rename over `path`, fsync of the directory. The result opens
    /// with stock SQLite and can be the base of a new `Db`. Refuses to
    /// overwrite the base itself. Thread-safe.
    pub fn flatten(s: *Snapshot, path: []const u8) Error!void {
        try s.db.checkProcess();
        return flattenView(s.db, s.tree.overlay(), path);
    }

    /// `file:/ramus/<nonce>/<db>/s<id>?vfs=ramus&mode=ro`, for ATTACH by a
    /// connection opened with SQLITE_OPEN_URI, written into `buf`; `Misuse` if
    /// `buf` is too small. The name is valid only in this process.
    pub fn uri(s: *const Snapshot, buf: []u8) Error![:0]u8 {
        try s.db.checkProcess();
        return std.fmt.bufPrintSentinel(buf, "file:{s}?vfs={s}&mode=ro", .{ s.name, vfs.name }, 0) catch
            return fail(error.Misuse, "buffer of {d} bytes is too small for the snapshot name", .{buf.len});
    }
};

// --- Branch --------------------------------------------------------------------------

pub const ConnOptions = struct {
    /// `PRAGMA cache_size` value (pages if > 0, KiB if < 0); null keeps SQLite's
    /// default.
    cache_size: ?i64 = null,
};

pub const BranchOptions = struct {
    /// Limit in bytes on the overlay memory the branch owns (pages and tree
    /// nodes no other handle shares); 0 = unlimited. See `Branch.setLimit`.
    memory_limit: u64 = 0,
};

pub const BranchStats = struct {
    /// Overlay bytes only this branch keeps alive, measured exactly (a walk of
    /// the branch's tree).
    owned_bytes: u64,
    memory_limit: u64,
    /// Writes refused with SQLITE_FULL because of the limit.
    refusals: u64,
    poisoned: bool,
    page_count: u32,
};

/// Debug builds check that a branch with an open connection is used from the
/// thread that opened it (single ownership is what the fork guard relies on).
const owner_checks = builtin.mode == .debug;

pub const Branch = struct {
    db: *Db,
    overlay: pagetable.Overlay,
    id: u64,
    /// `/ramus/<nonce>/<db>/b<id>`
    name: [:0]u8,
    /// The VFS file of the open connection. Guarded by the registry lock.
    file: ?*vfs.File = null,
    /// Set while `open` runs `sqlite3_open_v2`: only that thread's `xOpen` may
    /// take the file slot. Guarded by the registry lock.
    opener: ?std.Thread.Id = null,
    /// The open connection (set by `open`, cleared when its file closes).
    /// Read by the owner only.
    conn: ?*c.sqlite3 = null,
    /// The thread that opened the connection, 0 while none is open (checked
    /// in Debug builds only).
    owner: std.atomic.Value(u64) = .init(0),

    // Memory limit (owner only, except where noted).
    limit: u64 = 0,
    /// Running estimate of `owned_bytes`: bytes allocated minus bytes freed by
    /// this branch's own writes and truncations, set to the exact value by
    /// every re-measurement and to 0 when the branch is frozen (all its pages
    /// become shared). Exact before any refusal.
    owned_estimate: u64 = 0,
    refusals: u64 = 0,
    /// Open from a failed write (a refusal or an allocation failure) until
    /// SQLite's rollback ends: writes then ignore the limit (see `vfsWrite`).
    rollback_window: bool = false,
    /// A write failed inside the rollback window: the branch's contents can no
    /// longer be trusted. Read from any thread (stats).
    poisoned: std.atomic.Value(bool) = .init(false),

    /// Takes ownership of `overlay` on success.
    fn create(db: *Db, overlay: pagetable.Overlay, options: BranchOptions) Error!*Branch {
        const gpa = db.backing;
        const b = try gpa.create(Branch);
        errdefer gpa.destroy(b);
        const id = registry.newId();
        const name = try registry.makeName(gpa, db.id, .branch, id);
        errdefer gpa.free(name);
        b.* = .{ .db = db, .overlay = overlay, .id = id, .name = name, .limit = options.memory_limit };
        try registry.add(id, .{ .branch = b });
        _ = db.live_branches.fetchAdd(1, .monotonic);
        return b;
    }

    /// Opens the branch's one read-write connection and applies the pragmas
    /// the VFS relies on (locking_mode=EXCLUSIVE, journal_mode=MEMORY,
    /// temp_store=MEMORY). `Busy` if a connection is already open. The
    /// calling thread becomes the branch's owner until the connection closes.
    pub fn open(b: *Branch, options: ConnOptions) Error!*c.sqlite3 {
        try b.db.checkProcess();
        try b.checkPoisoned();
        try b.db.checkUnchanged();
        {
            registry.lock();
            defer registry.unlock();
            if (b.file != null or b.opener != null) return fail(error.Busy, "branch {s} already has an open connection", .{b.name});
            b.opener = std.Thread.getCurrentId();
        }
        const conn = openConnection(b.name, c.SQLITE_OPEN_READWRITE);
        {
            registry.lock();
            defer registry.unlock();
            b.opener = null;
        }
        const db = try conn;
        errdefer _ = c.sqlite3_close(db);
        try setPragma(db, "PRAGMA locking_mode=EXCLUSIVE", "PRAGMA locking_mode", "exclusive");
        try setPragma(db, "PRAGMA journal_mode=MEMORY", "PRAGMA journal_mode", "memory");
        try setPragma(db, "PRAGMA temp_store=MEMORY", "PRAGMA temp_store", "2");
        if (options.cache_size) |n| {
            var buf: [64]u8 = undefined;
            const set = std.fmt.bufPrintSentinel(&buf, "PRAGMA cache_size={d}", .{n}, 0) catch unreachable;
            var want_buf: [32]u8 = undefined;
            const want = std.fmt.bufPrint(&want_buf, "{d}", .{n}) catch unreachable;
            try setPragma(db, set, "PRAGMA cache_size", want);
        }
        b.conn = db;
        b.owner.store(threadId(), .monotonic);
        return db;
    }

    /// Freezes the branch's committed state into a new snapshot (one reference,
    /// the caller's). `Busy` while the branch's connection is in a write
    /// transaction: the overlay may then hold uncommitted pages. Allowed with
    /// read statements open. `Corrupt` if the branch is poisoned. Owner only.
    pub fn snapshot(b: *Branch) Error!*Snapshot {
        const s = try b.freeze("snapshot");
        // Everything the branch held is now shared with the snapshot.
        b.setEstimate(0);
        return s;
    }

    /// `snapshot` without the accounting update: on failure nothing changed.
    fn freeze(b: *Branch, comptime what: []const u8) Error!*Snapshot {
        try b.db.checkProcess();
        b.checkOwner(what);
        try b.checkPoisoned();
        if (b.conn) |db| {
            if (c.sqlite3_txn_state(db, "main") == c.SQLITE_TXN_WRITE)
                return fail(error.Busy, "branch {s} is in a write transaction; snapshot between transactions", .{b.name});
        }
        var tree = b.overlay.freeze();
        errdefer tree.deinit();
        return Snapshot.create(b.db, tree);
    }

    /// A new branch with this branch's committed state: `snapshot` +
    /// `Snapshot.branch` + `release`. The new branch has its own owner and its
    /// own accounting (it owns nothing yet). If it fails, nothing changed,
    /// `b`'s accounting included. Owner only (of `b`).
    pub fn fork(b: *Branch, options: BranchOptions) Error!*Branch {
        const s = try b.freeze("fork");
        defer s.release();
        const child = try s.branch(options);
        // Everything `b` held is now shared with the child.
        b.setEstimate(0);
        return child;
    }

    /// Sets the memory limit in bytes (0 = unlimited). Takes effect for the
    /// next write; lowering it below the current usage refuses new pages
    /// from then on, it frees nothing. `Corrupt` (and nothing changes) on a
    /// poisoned branch. Owner only.
    pub fn setLimit(b: *Branch, bytes: u64) Error!void {
        try b.db.checkProcess();
        b.checkOwner("setLimit");
        try b.checkPoisoned();
        b.limit = bytes;
    }

    /// Exact accounting (walks the branch's tree, O(pages)). Also on a
    /// poisoned branch (`poisoned` is set; the C API then returns
    /// RAMUS_CORRUPT with the numbers filled in). Owner only; the caller has
    /// checked the process (`Db.checkProcess`).
    pub fn stats(b: *Branch) BranchStats {
        b.checkOwner("stats");
        b.remeasure();
        return .{
            .owned_bytes = b.owned_estimate,
            .memory_limit = b.limit,
            .refusals = b.refusals,
            .poisoned = b.poisoned.load(.acquire),
            .page_count = b.overlay.bounds().page_count,
        };
    }

    /// Whether the branch's connection is open (its main file is open).
    pub fn isOpen(b: *const Branch) bool {
        registry.lock();
        defer registry.unlock();
        return b.file != null;
    }

    /// Frees the branch. `Busy` while its connection is open. Works on a
    /// poisoned branch.
    pub fn close(b: *Branch) Error!void {
        try b.db.checkProcess();
        b.checkOwner("close");
        {
            registry.lock();
            defer registry.unlock();
            if (b.file != null or b.opener != null) return fail(error.Busy, "branch {s} still has an open connection", .{b.name});
            registry.removeLocked(b.id);
        }
        const db = b.db;
        b.setEstimate(0);
        if (b.poisoned.load(.monotonic)) _ = db.poisoned_branches.fetchSub(1, .monotonic);
        b.overlay.deinit();
        db.backing.free(b.name);
        db.backing.destroy(b);
        _ = db.live_branches.fetchSub(1, .release);
    }

    // --- the VFS side (called from src/vfs.zig on the connection's thread) ----------

    /// xWrite of one whole page. Memory limit:
    /// * a page the branch owns is overwritten in place: allocates nothing,
    ///   never refused (this is what a rollback mostly writes);
    /// * otherwise, if the estimate says the new page would pass the limit,
    ///   ownership is re-measured exactly; if still over, a write that would
    ///   not change the page (same bytes as the current view) succeeds as a
    ///   no-op, anything else is refused with SQLITE_FULL;
    /// * a refused or failed write opens the rollback window: SQLite answers
    ///   a failed write with a rollback of the transaction (directly, or
    ///   after a failed cache spill as a replay of the in-memory journal at
    ///   the next access or at close), and a rollback can need new pages
    ///   (pages truncated or added in the transaction). Until the rollback
    ///   ends (`endRollbackWindow`) the limit is not applied; a write that
    ///   still fails poisons the branch. A rollback after a spill also
    ///   rewrites every journaled page, most of them unchanged: inside the
    ///   window such a write to a page the branch does not own is a no-op
    ///   (no copy of identical bytes).
    pub fn vfsWrite(b: *Branch, pgno: u32, data: []const u8) c_int {
        b.checkOwner("xWrite");
        if (b.poisoned.load(.monotonic)) return c.SQLITE_IOERR_WRITE;
        if (b.rollback_window) {
            if (!b.overlay.owns(pgno) and b.sameAsView(pgno, data)) return c.SQLITE_OK;
        } else if (b.limit != 0 and !b.overlay.owns(pgno)) {
            const cost: u64 = b.db.page_size + page_overhead;
            if (b.owned_estimate + cost > b.limit) {
                b.remeasure();
                if (b.owned_estimate + cost > b.limit) {
                    if (b.sameAsView(pgno, data)) return c.SQLITE_OK;
                    b.refusals += 1;
                    b.rollback_window = true;
                    if (builtin.is_test) if (test_on_refusal) |hook| hook.call(hook.ctx, b);
                    return c.SQLITE_FULL;
                }
            }
        }
        const before = charge;
        b.overlay.put(pgno, data) catch |e| {
            b.writeFailed();
            return switch (e) {
                error.OutOfMemory => c.SQLITE_IOERR_NOMEM,
                error.InvalidPgno, error.InvalidPageSize => c.SQLITE_IOERR_WRITE,
            };
        };
        b.addEstimate(charge - before);
        return c.SQLITE_OK;
    }

    /// xTruncate to `pages` pages (shrinking frees; growing allocates nothing).
    pub fn vfsTruncate(b: *Branch, pages: u32) c_int {
        b.checkOwner("xTruncate");
        if (b.poisoned.load(.monotonic)) return c.SQLITE_IOERR_TRUNCATE;
        const before = charge;
        b.overlay.truncate(pages) catch |e| {
            b.writeFailed();
            return switch (e) {
                error.OutOfMemory => c.SQLITE_IOERR_NOMEM,
                error.InvalidPgno, error.InvalidPageSize => c.SQLITE_IOERR_TRUNCATE,
            };
        };
        b.addEstimate(charge - before);
        return c.SQLITE_OK;
    }

    /// SQLite's rollback (or commit) has finished: SQLITE_FCNTL_SYNC (sent
    /// after every rollback that wrote to the file, whatever `synchronous`
    /// is), xSync, a successful COMMIT_PHASETWO, or the file's close.
    pub fn endRollbackWindow(b: *Branch) void {
        b.rollback_window = false;
    }

    /// SQLITE_IOERR_* for any further VFS call on a poisoned branch.
    pub fn isPoisoned(b: *const Branch) bool {
        return b.poisoned.load(.monotonic);
    }

    fn writeFailed(b: *Branch) void {
        if (!b.rollback_window) {
            b.rollback_window = true;
            return;
        }
        // A write failed while SQLite was rolling back: the rollback is
        // incomplete and the in-memory journal may be gone.
        if (!b.poisoned.swap(true, .acq_rel)) {
            _ = b.db.poisoned_branches.fetchAdd(1, .monotonic);
            debugLog("branch {s} poisoned: a write failed during a rollback", .{b.name});
        }
    }

    fn checkPoisoned(b: *const Branch) Error!void {
        if (b.poisoned.load(.acquire))
            return fail(error.Corrupt, "branch {s} is poisoned: a write failed while SQLite was rolling back, so its contents " ++
                "cannot be trusted; only ramus_branch_close works", .{b.name});
    }

    /// True if writing `data` as page `pgno` would not change what the branch
    /// shows (only on the refusal path: a base page costs a pread).
    fn sameAsView(b: *const Branch, pgno: u32, data: []const u8) bool {
        return switch (b.overlay.get(pgno)) {
            .page => |p| std.mem.eql(u8, p, data),
            .zero => std.mem.allEqual(u8, data, 0),
            .eof => false, // growing the file is a change
            .base => blk: {
                var buf: [pagetable.max_page_size]u8 = undefined;
                const cur = buf[0..data.len];
                b.db.readBase(cur, @as(u64, pgno - 1) * b.db.page_size) catch break :blk false;
                break :blk std.mem.eql(u8, cur, data);
            },
        };
    }

    fn remeasure(b: *Branch) void {
        const st = b.overlay.stats();
        b.setEstimate(st.node_bytes_owned + st.page_bytes_owned);
    }

    fn setEstimate(b: *Branch, bytes: u64) void {
        if (bytes >= b.owned_estimate)
            _ = b.db.owned_bytes.fetchAdd(bytes - b.owned_estimate, .monotonic)
        else
            _ = b.db.owned_bytes.fetchSub(b.owned_estimate - bytes, .monotonic);
        b.owned_estimate = bytes;
    }

    fn addEstimate(b: *Branch, delta: isize) void {
        const now: i128 = @as(i128, b.owned_estimate) + delta;
        b.setEstimate(if (now < 0) 0 else @intCast(now));
    }

    pub fn checkOwner(b: *const Branch, comptime what: []const u8) void {
        if (!owner_checks) return;
        const owner = b.owner.load(.monotonic);
        const me = threadId();
        if (owner == 0 or owner == me) return;
        if (builtin.is_test) if (test_owner_violations) |n| {
            _ = n.fetchAdd(1, .monotonic);
            return;
        };
        std.debug.panic("ramus: {s} on branch {s} from thread {d}, but its connection was opened by thread {d}; " ++
                "a branch with an open connection has one owner thread (close the connection to hand the branch over)", .{ what, b.name, me, owner });
    }

    /// Called when the connection's main file closes.
    pub fn connectionClosed(b: *Branch) void {
        b.rollback_window = false;
        b.owner.store(0, .monotonic);
    }
};

/// Tests only: called when a write is refused by the memory limit, before
/// SQLITE_FULL goes back to SQLite (the OOM tests arm a failing allocator
/// there, to fail allocations during the rollback that follows).
pub const RefusalHook = struct { ctx: *anyopaque, call: *const fn (*anyopaque, *Branch) void };
pub var test_on_refusal: if (builtin.is_test) ?RefusalHook else void = if (builtin.is_test) null else {};

/// Tests only: count owner-thread violations here instead of panicking.
pub var test_owner_violations: if (builtin.is_test) ?*std.atomic.Value(u32) else void = if (builtin.is_test) null else {};

/// Allocator overhead of a new page besides its buffer (the `Page` header).
const page_overhead = 16;

fn threadId() u64 {
    return @intCast(std.Thread.getCurrentId());
}

fn debugLog(comptime fmt: []const u8, args: anytype) void {
    if (builtin.mode == .debug) std.debug.print("ramus: " ++ fmt ++ "\n", args);
}

// --- overlay allocator ---------------------------------------------------------------

/// Bytes allocated minus bytes freed through `Db.charging` on this thread.
/// A branch reads it before and after one of its own operations to learn what
/// that operation allocated (`Branch.owned_estimate`); frees caused elsewhere
/// (another thread releasing a snapshot) never touch the branch's estimate.
threadlocal var charge: isize = 0;

/// Every overlay allocates through this: the db's `Counting` plus `charge`.
const Charging = struct {
    fn allocator(counting: *Counting) Allocator {
        return .{ .ptr = counting, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn inner(ctx: *anyopaque) Allocator {
        const counting: *Counting = @ptrCast(@alignCast(ctx));
        return counting.allocator();
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const p = inner(ctx).rawAlloc(len, alignment, ret_addr) orelse return null;
        charge += @intCast(len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        if (!inner(ctx).rawResize(memory, alignment, new_len, ret_addr)) return false;
        charge += @as(isize, @intCast(new_len)) - @as(isize, @intCast(memory.len));
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const p = inner(ctx).rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        charge += @as(isize, @intCast(new_len)) - @as(isize, @intCast(memory.len));
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        inner(ctx).rawFree(memory, alignment, ret_addr);
        charge -= @intCast(memory.len);
    }
};

/// Tests only: makes the write loop of the next flatten fail at this offset.
pub var test_flatten_fail_at: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {};

fn flattenView(db: *Db, ov: *const pagetable.Overlay, path: []const u8) Error!void {
    const gpa = db.backing;
    try db.checkUnchanged();
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var existing: os.Stat = undefined;
    if (os.ramus_os_stat_path(path_z, &existing) == 0 and existing.dev == db.identity.dev and existing.ino == db.identity.ino)
        return fail(error.Misuse, "flatten would overwrite the base {s}", .{db.path});
    const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.ramus-tmp-{d}", .{ path, registry.newId() }, 0);
    defer gpa.free(tmp);
    const fd = os.ramus_os_create_excl(tmp);
    if (fd < 0) return fail(error.Io, "cannot create {s}: errno {d}", .{ tmp, -fd });
    var keep = false;
    defer if (!keep) {
        _ = os.ramus_os_unlink(tmp);
    };
    {
        defer _ = os.ramus_os_close(fd);
        const ps: u64 = db.page_size;
        const total: u64 = @as(u64, ov.bounds().page_count) * ps;
        const chunk_len: usize = @intCast(@max(ps, 1 << 20)); // whole pages, 1 MiB
        const chunk = try gpa.alloc(u8, chunk_len);
        defer gpa.free(chunk);
        var off: u64 = 0;
        while (off < total) {
            const n: usize = @intCast(@min(chunk_len, total - off));
            if (builtin.is_test) if (test_flatten_fail_at) |at| if (at < off + n) {
                test_flatten_fail_at = null;
                return fail(error.Io, "flatten of {s}: injected write failure at offset {d}", .{ path, at });
            };
            const rc = vfs.readView(db, ov, chunk[0..n], off);
            if (rc != c.SQLITE_OK) return fail(error.Io, "reading pages at offset {d} for {s} failed ({d})", .{ off, path, rc });
            const w = os.ramus_os_pwrite_all(fd, chunk.ptr, n, @intCast(off));
            if (w < 0) return fail(error.Io, "writing {s}: errno {d}", .{ tmp, -w });
            off += n;
        }
        const f = os.ramus_os_fsync(fd);
        if (f < 0) return fail(error.Io, "fsync of {s}: errno {d}", .{ tmp, -f });
    }
    const r = os.ramus_os_rename(tmp, path_z);
    if (r < 0) return fail(error.Io, "rename {s} -> {s}: errno {d}", .{ tmp, path, -r });
    keep = true;
    const d = os.ramus_os_fsync_dir_of(path_z);
    if (d < 0) return fail(error.Io, "fsync of the directory of {s}: errno {d}", .{ path, -d });
}

fn sqliteFailure(db: *c.sqlite3, rc: c_int, what: [:0]const u8) Error {
    const err: Error = if (rc & 0xff == c.SQLITE_NOMEM or rc == c.SQLITE_IOERR_NOMEM) error.OutOfMemory else error.Io;
    return fail(err, "{s}: {s}", .{ what, c.sqlite3_errmsg(db) });
}

fn openConnection(name: [:0]const u8, flags: c_int) Error!*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open_v2(name, &db, flags, vfs.name);
    if (rc != c.SQLITE_OK) {
        const msg: [*:0]const u8 = if (db) |d| c.sqlite3_errmsg(d) else c.sqlite3_errstr(rc);
        const err = fail(if (rc & 0xff == c.SQLITE_NOMEM or rc == c.SQLITE_IOERR_NOMEM) error.OutOfMemory else error.Io, "cannot open a connection on {s}: {s}", .{ name, msg });
        _ = c.sqlite3_close(db);
        return err;
    }
    return db.?;
}

/// Runs `set`, then checks that `query` returns `want`. SQLite running out of
/// memory gives `OutOfMemory`, any other failure `Io`.
fn setPragma(db: *c.sqlite3, set: [:0]const u8, query: [:0]const u8, want: []const u8) Error!void {
    var rc = c.sqlite3_exec(db, set, null, null, null);
    if (rc != c.SQLITE_OK) return sqliteFailure(db, rc, set);
    var stmt: ?*c.sqlite3_stmt = null;
    rc = c.sqlite3_prepare_v2(db, query, -1, &stmt, null);
    if (rc != c.SQLITE_OK) return sqliteFailure(db, rc, query);
    defer _ = c.sqlite3_finalize(stmt);
    rc = c.sqlite3_step(stmt);
    if (rc != c.SQLITE_ROW) {
        if (rc == c.SQLITE_DONE) return fail(error.Io, "{s}: no result", .{query});
        return sqliteFailure(db, rc, query);
    }
    const got_ptr = c.sqlite3_column_text(stmt, 0);
    if (got_ptr == null and c.sqlite3_errcode(db) == c.SQLITE_NOMEM)
        return fail(error.OutOfMemory, "{s}: out of memory", .{query});
    const got: []const u8 = if (got_ptr == null) "" else std.mem.span(got_ptr);
    if (!std.ascii.eqlIgnoreCase(got, want))
        return fail(error.Io, "{s} gave {s}, expected {s}", .{ query, got, want });
}

test "Code values match ramus.h" {
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(Code.ok));
    try std.testing.expectEqual(@as(c_int, 5), @backingInt(Code.misuse));
    try std.testing.expectEqual(@as(c_int, 6), @backingInt(Code.corrupt));
    try std.testing.expectEqualStrings("unknown ramus return code", Code.describe(@fromBackingInt(@intCast(99))));
}
