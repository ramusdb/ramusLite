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
//! Step 3: db open with header checks, snapshots, branches with read-write
//! connections, `Branch.snapshot` (freeze between write transactions),
//! `Snapshot.flatten`. Diff and the full fork API come in step 4.

const std = @import("std");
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
    _,

    pub fn describe(code_: Code) [:0]const u8 {
        return switch (code_) {
            .ok => "not an error",
            .nomem => "out of memory",
            .busy => "busy: handles alive, connection open or write transaction in progress",
            .ioerr => "I/O error",
            .format => "unusable base file (WAL format, hot journal, changed on disk or bad header)",
            .misuse => "invalid argument or call sequence",
            _ => "unknown ramus return code",
        };
    }
};

pub const Error = error{ OutOfMemory, Busy, Io, Format, Misuse };

pub fn code(err: Error) Code {
    return switch (err) {
        error.OutOfMemory => .nomem,
        error.Busy => .busy,
        error.Io => .ioerr,
        error.Format => .format,
        error.Misuse => .misuse,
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
    overlay_bytes: usize,
    live_snapshots: usize,
    live_branches: usize,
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
    live_snapshots: std.atomic.Value(usize) = .init(0),
    live_branches: std.atomic.Value(usize) = .init(0),

    /// Opens a base file read-only and checks that it is a usable rollback-mode
    /// SQLite database (see `docs/vfs.md`).
    pub fn open(path: []const u8, options: DbOptions) Error!*Db {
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
    pub fn close(db: *Db) Error!void {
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
        var ov = pagetable.Overlay.init(db.counting.allocator(), db.page_size, db.base_pages) catch |e| switch (e) {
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
    /// `/ramus/<db>/s<id>`
    name: [:0]u8,

    /// Takes ownership of `tree` on success.
    fn create(db: *Db, tree: pagetable.Snapshot) Error!*Snapshot {
        const gpa = db.backing;
        const s = try gpa.create(Snapshot);
        errdefer gpa.destroy(s);
        const id = registry.newId();
        const name = try std.fmt.allocPrintSentinel(gpa, "{s}{d}/s{d}", .{ registry.prefix, db.id, id }, 0);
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
    pub fn release(s: *Snapshot) void {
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

    /// A new branch with the snapshot's contents. O(1); thread-safe.
    pub fn branch(s: *Snapshot) Error!*Branch {
        var ov = s.tree.fork();
        errdefer ov.deinit();
        return Branch.create(s.db, ov);
    }

    /// A new read-only connection on the snapshot (holds its own reference
    /// while open). Thread-safe.
    pub fn open(s: *Snapshot) Error!*c.sqlite3 {
        try s.db.checkUnchanged();
        return openConnection(s.name, c.SQLITE_OPEN_READONLY);
    }

    /// Writes the snapshot as a regular database file at `path`: every page
    /// 1..page_count (overlay, base or zeros) into a temporary file next to
    /// it, fsync, rename over `path`, fsync of the directory. The result opens
    /// with stock SQLite and can be the base of a new `Db`. Refuses to
    /// overwrite the base itself. Thread-safe.
    pub fn flatten(s: *Snapshot, path: []const u8) Error!void {
        return flattenView(s.db, s.tree.overlay(), path);
    }

    /// `file:/ramus/<db>/s<id>?vfs=ramus&mode=ro`, for ATTACH by a connection
    /// opened with SQLITE_OPEN_URI, written into `buf`; `Misuse` if `buf` is
    /// too small.
    pub fn uri(s: *const Snapshot, buf: []u8) Error![:0]u8 {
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

pub const Branch = struct {
    db: *Db,
    overlay: pagetable.Overlay,
    id: u64,
    /// `/ramus/<db>/b<id>`
    name: [:0]u8,
    /// The VFS file of the open connection. Guarded by the registry lock.
    file: ?*vfs.File = null,
    /// Set while `open` runs `sqlite3_open_v2`: only that thread's `xOpen` may
    /// take the file slot. Guarded by the registry lock.
    opener: ?std.Thread.Id = null,
    /// The open connection (set by `open`, cleared when its file closes).
    /// Read by the owner only.
    conn: ?*c.sqlite3 = null,

    /// Takes ownership of `overlay` on success.
    fn create(db: *Db, overlay: pagetable.Overlay) Error!*Branch {
        const gpa = db.backing;
        const b = try gpa.create(Branch);
        errdefer gpa.destroy(b);
        const id = registry.newId();
        const name = try std.fmt.allocPrintSentinel(gpa, "{s}{d}/b{d}", .{ registry.prefix, db.id, id }, 0);
        errdefer gpa.free(name);
        b.* = .{ .db = db, .overlay = overlay, .id = id, .name = name };
        try registry.add(id, .{ .branch = b });
        _ = db.live_branches.fetchAdd(1, .monotonic);
        return b;
    }

    /// Opens the branch's one read-write connection and applies the pragmas
    /// the VFS relies on (locking_mode=EXCLUSIVE, journal_mode=MEMORY,
    /// temp_store=MEMORY). `Busy` if a connection is already open.
    pub fn open(b: *Branch, options: ConnOptions) Error!*c.sqlite3 {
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
        return db;
    }

    /// Freezes the branch's committed state into a new snapshot (one reference,
    /// the caller's). `Busy` while the branch's connection is in a write
    /// transaction: the overlay may then hold uncommitted pages. Allowed with
    /// read statements open. Owner only.
    pub fn snapshot(b: *Branch) Error!*Snapshot {
        if (b.conn) |db| {
            if (c.sqlite3_txn_state(db, "main") == c.SQLITE_TXN_WRITE)
                return fail(error.Busy, "branch {s} is in a write transaction; snapshot between transactions", .{b.name});
        }
        var tree = b.overlay.freeze();
        errdefer tree.deinit();
        return Snapshot.create(b.db, tree);
    }

    /// Whether the branch's connection is open (its main file is open).
    pub fn isOpen(b: *const Branch) bool {
        registry.lock();
        defer registry.unlock();
        return b.file != null;
    }

    /// Frees the branch. `Busy` while its connection is open.
    pub fn close(b: *Branch) Error!void {
        {
            registry.lock();
            defer registry.unlock();
            if (b.file != null or b.opener != null) return fail(error.Busy, "branch {s} still has an open connection", .{b.name});
            registry.removeLocked(b.id);
        }
        const db = b.db;
        b.overlay.deinit();
        db.backing.free(b.name);
        db.backing.destroy(b);
        _ = db.live_branches.fetchSub(1, .release);
    }
};

fn flattenView(db: *Db, ov: *const pagetable.Overlay, path: []const u8) Error!void {
    const gpa = db.backing;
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

fn openConnection(name: [:0]const u8, flags: c_int) Error!*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open_v2(name, &db, flags, vfs.name);
    if (rc != c.SQLITE_OK) {
        const msg: [*:0]const u8 = if (db) |d| c.sqlite3_errmsg(d) else c.sqlite3_errstr(rc);
        const err = fail(if (rc == c.SQLITE_NOMEM) error.OutOfMemory else error.Io, "cannot open a connection on {s}: {s}", .{ name, msg });
        _ = c.sqlite3_close(db);
        return err;
    }
    return db.?;
}

/// Runs `set`, then checks that `query` returns `want`.
fn setPragma(db: *c.sqlite3, set: [:0]const u8, query: [:0]const u8, want: []const u8) Error!void {
    if (c.sqlite3_exec(db, set, null, null, null) != c.SQLITE_OK)
        return fail(error.Io, "{s}: {s}", .{ set, c.sqlite3_errmsg(db) });
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, query, -1, &stmt, null) != c.SQLITE_OK)
        return fail(error.Io, "{s}: {s}", .{ query, c.sqlite3_errmsg(db) });
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return fail(error.Io, "{s}: no result", .{query});
    const got_ptr = c.sqlite3_column_text(stmt, 0);
    const got: []const u8 = if (got_ptr == null) "" else std.mem.span(got_ptr);
    if (!std.ascii.eqlIgnoreCase(got, want))
        return fail(error.Io, "{s} gave {s}, expected {s}", .{ query, got, want });
}

test "Code values match ramus.h" {
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(Code.ok));
    try std.testing.expectEqual(@as(c_int, 5), @backingInt(Code.misuse));
    try std.testing.expectEqualStrings("unknown ramus return code", Code.describe(@fromBackingInt(@intCast(99))));
}
