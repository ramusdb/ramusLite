//! The "ramus" SQLite VFS.
//!
//! Registered at the end of every `sqlite3_initialize()` through
//! `SQLITE_EXTRA_INIT=ramus_extra_init` (build.zig), never as the default VFS:
//! the stock `unix` VFS of the same SQLite build stays the default and serves
//! every baseline.
//!
//! `xOpen` serves main-database names from the registry (`registry.zig`):
//! `/ramus/<nonce>/<db>/b<id>` (a branch, read-write, only from `Branch.open`)
//! and `/ramus/<nonce>/<db>/s<id>` (a snapshot, read-only, any number of
//! connections and ATTACHes). A name in the `/ramus/` space that is not
//! registered in this process (closed, or from another process) gets
//! SQLITE_CANTOPEN and never reaches the disk. Any other name (temp databases, temp and sub-journals, VACUUM's
//! temp database, ATTACH or VACUUM INTO of a regular path) goes to the default
//! VFS. A journal or WAL for one of our names is refused: with
//! journal_mode=MEMORY SQLite never opens one.
//!
//! The read path (`readView`) serves any offset and length: a page held by the
//! overlay is copied, a base page is `pread` straight into SQLite's buffer
//! (only the requested bytes, so small header reads stay small), a hole reads
//! as zeros, and a read past the end zero-fills and returns
//! SQLITE_IOERR_SHORT_READ, as the VFS contract requires.
//!
//! Writes (`xWrite`) must be whole, aligned pages: with journal_mode=MEMORY
//! SQLite writes only database pages to the main file. A write past the end
//! may leave holes, which read as zero pages. `xTruncate` shrinks or grows
//! the branch (`Overlay.truncate`). `xSync` is a no-op (a branch lives in
//! memory), locks are recorded and always granted (one connection per
//! branch; snapshots never change).
//!
//! `SQLITE_FCNTL_PRAGMA` enforces what the design relies on: on a branch,
//! journal_mode other than MEMORY (WAL included: with exclusive locking SQLite
//! would allow WAL without shared memory), locking_mode=NORMAL and a page_size
//! different from the current one (a following VACUUM would change it, L4)
//! are refused with SQLITE_ERROR and a message. Queries without a value pass.
//!
//! `fork()`: a connection inherited by a child process is unusable. Every file
//! call of a ramus file first compares its db's pid with the registry's
//! current pid (one atomic load): in the child, reads, writes, truncation,
//! sync, size and file controls fail with an SQLITE_IOERR code (the reason
//! goes to `ramus_errmsg`), and xClose does nothing, so the child never
//! changes a reference count or frees a page.

const std = @import("std");
const c = @import("sqlite.zig").c;
const ramus = @import("ramus.zig");
const registry = @import("registry.zig");
const pagetable = @import("pagetable.zig");

pub const name = "ramus";

/// What a connection's main file is open on. Lives in the sqlite3_file buffer
/// SQLite allocates (`szOsFile` covers it).
pub const File = extern struct {
    base: c.sqlite3_file,
    kind: enum(u8) { branch, snapshot },
    /// Lock level SQLite asked for (recorded only: locks are no-ops, a branch
    /// has one connection and a snapshot never changes).
    lock: c_int,
    target: extern union { branch: *ramus.Branch, snapshot: *ramus.Snapshot },
    /// Number of xRead calls (benchmark: per-xRead overhead).
    reads: u64,

    fn of(f: [*c]c.sqlite3_file) *File {
        return @ptrCast(@alignCast(f));
    }

    fn db(f: *const File) *ramus.Db {
        return switch (f.kind) {
            .branch => f.target.branch.db,
            .snapshot => f.target.snapshot.db,
        };
    }
};

/// The VFS everything not ours is delegated to: SQLite's default VFS at
/// registration time.
var default_vfs: ?*c.sqlite3_vfs = null;

var vfs: c.sqlite3_vfs = .{
    // Version 2: up to xCurrentTimeInt64. The system-call overrides of version
    // 3 are not offered (they would only reach the delegated VFS).
    .iVersion = 2,
    .szOsFile = 0, // set at registration
    .mxPathname = 0, // set at registration
    .zName = name,
    .xOpen = xOpen,
    .xDelete = xDelete,
    .xAccess = xAccess,
    .xFullPathname = xFullPathname,
    .xDlOpen = xDlOpen,
    .xDlError = xDlError,
    .xDlSym = xDlSym,
    .xDlClose = xDlClose,
    .xRandomness = xRandomness,
    .xSleep = xSleep,
    .xCurrentTime = xCurrentTime,
    .xGetLastError = xGetLastError,
    .xCurrentTimeInt64 = xCurrentTimeInt64,
};

/// Called by SQLite at the end of `sqlite3_initialize()` (SQLITE_EXTRA_INIT),
/// outside its init mutex, after the OS layer is set up; again after every
/// `sqlite3_shutdown()` + `sqlite3_initialize()`. Registering the same struct
/// twice is harmless: `sqlite3_vfs_register` unlinks it first.
export fn ramus_extra_init(_: ?[*:0]const u8) c_int {
    const dflt: *c.sqlite3_vfs = c.sqlite3_vfs_find(null) orelse return c.SQLITE_ERROR;
    if (dflt == &vfs) return c.SQLITE_ERROR; // never the default
    default_vfs = dflt;
    // Delegated files live in the same sqlite3_file buffer as ours.
    vfs.szOsFile = @max(dflt.szOsFile, @as(c_int, @sizeOf(File)));
    vfs.mxPathname = dflt.mxPathname;
    return c.sqlite3_vfs_register(&vfs, 0);
}

fn base() *c.sqlite3_vfs {
    // Set before the VFS is registered, so before SQLite can call us.
    return default_vfs.?;
}

// --- device characteristics -------------------------------------------------------

/// Same as the `unix` VFS reports for an ordinary file (3.54.1,
/// `setDeviceCharacteristics`): the oracle in the differential tests runs on
/// `unix`, and matching it keeps SQLite's behavior identical on both. With
/// SUBPAGE_READ, SQLite's direct overflow reads (`DIRECT_OVERFLOW_READ`, on by
/// default) call xRead for parts of a page, which the read path serves.
const branch_iocap = c.SQLITE_IOCAP_POWERSAFE_OVERWRITE | c.SQLITE_IOCAP_SUBPAGE_READ;
/// A snapshot never changes: IMMUTABLE makes SQLite skip locking and change
/// detection (as for `?immutable=1` on a regular file).
const snapshot_iocap = branch_iocap | c.SQLITE_IOCAP_IMMUTABLE;
/// `unix` default (SQLITE_DEFAULT_SECTOR_SIZE); only used for journal layout,
/// and the journal is in memory.
const sector_size = 4096;

const branch_methods: c.sqlite3_io_methods = .{
    .iVersion = 1, // no shared memory (WAL), no xFetch (memory-mapped I/O)
    .xClose = branchClose,
    .xRead = branchRead,
    .xWrite = branchWrite,
    .xTruncate = branchTruncate,
    .xSync = branchSync,
    .xFileSize = branchFileSize,
    .xLock = xLock,
    .xUnlock = xUnlock,
    .xCheckReservedLock = xCheckReservedLock,
    .xFileControl = xFileControl,
    .xSectorSize = xSectorSize,
    .xDeviceCharacteristics = branchDeviceCharacteristics,
};

const snapshot_methods: c.sqlite3_io_methods = .{
    .iVersion = 1,
    .xClose = snapshotClose,
    .xRead = snapshotRead,
    .xWrite = snapshotWrite,
    .xTruncate = snapshotTruncate,
    .xSync = xSync,
    .xFileSize = snapshotFileSize,
    .xLock = xLock,
    .xUnlock = xUnlock,
    .xCheckReservedLock = xCheckReservedLock,
    .xFileControl = xFileControl,
    .xSectorSize = xSectorSize,
    .xDeviceCharacteristics = snapshotDeviceCharacteristics,
};

// --- VFS methods ---------------------------------------------------------------------

fn xOpen(_: [*c]c.sqlite3_vfs, z_name: c.sqlite3_filename, file: [*c]c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) callconv(.c) c_int {
    if (z_name != null) {
        const path = std.mem.span(z_name);
        if (registry.isOurs(path)) return openOurs(path, file, flags, out_flags);
    }
    const b = base();
    return b.xOpen.?(b, z_name, file, flags, out_flags);
}

fn openOurs(path: []const u8, file: [*c]c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) c_int {
    file.*.pMethods = null; // SQLite must not call xClose if we fail
    if (flags & c.SQLITE_OPEN_MAIN_DB == 0) {
        // A journal, WAL or other auxiliary file for one of our names: never
        // opened with journal_mode=MEMORY and without WAL.
        debugLog("xOpen refused for {s} (flags 0x{x}): not a main database", .{ path, flags });
        if (std.debug.runtime_safety and flags & c.SQLITE_OPEN_MAIN_JOURNAL != 0)
            @panic("main journal opened for a ramus file: journal_mode is not MEMORY");
        return c.SQLITE_CANTOPEN;
    }
    const parsed = registry.parse(path) orelse return c.SQLITE_CANTOPEN;
    const f = File.of(file);

    registry.lock();
    const entry = registry.getLocked(parsed.id);
    const ok = blk: {
        const e = entry orelse break :blk false;
        switch (e) {
            .branch => |br| {
                if (parsed.kind != .branch or br.db.id != parsed.db) break :blk false;
                // Only the thread running Branch.open may take the one file
                // slot: a second writable open or an ATTACH of a writable
                // branch is refused.
                if (br.file != null or br.opener == null or br.opener.? != std.Thread.getCurrentId()) break :blk false;
                br.file = f;
                f.* = .{ .base = .{ .pMethods = &branch_methods }, .kind = .branch, .lock = c.SQLITE_LOCK_NONE, .target = .{ .branch = br }, .reads = 0 };
            },
            .snapshot => |s| {
                if (parsed.kind != .snapshot or s.db.id != parsed.db) break :blk false;
                s.retain(); // the connection's own reference
                f.* = .{ .base = .{ .pMethods = &snapshot_methods }, .kind = .snapshot, .lock = c.SQLITE_LOCK_NONE, .target = .{ .snapshot = s }, .reads = 0 };
            },
        }
        break :blk true;
    };
    registry.unlock();
    if (!ok) {
        debugLog("xOpen refused for {s}: not registered, or a branch that is open or not being opened by Branch.open", .{path});
        return c.SQLITE_CANTOPEN;
    }
    // A base changed since ramus_db_open (also catches ATTACH).
    f.db().checkUnchanged() catch {
        closeOurs(f);
        file.*.pMethods = null;
        return c.SQLITE_CANTOPEN;
    };
    if (out_flags != null) {
        out_flags.* = switch (f.kind) {
            .branch => flags,
            .snapshot => (flags & ~@as(c_int, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE)) | c.SQLITE_OPEN_READONLY,
        };
    }
    return c.SQLITE_OK;
}

fn closeOurs(f: *File) void {
    switch (f.kind) {
        .branch => {
            registry.lock();
            defer registry.unlock();
            f.target.branch.file = null;
            f.target.branch.conn = null;
            f.target.branch.connectionClosed();
        },
        .snapshot => f.target.snapshot.release(),
    }
}

fn xDelete(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, sync_dir: c_int) callconv(.c) c_int {
    // Nothing of ours exists as a file (journals of our names are never made).
    if (registry.isOurs(std.mem.span(z_name))) return c.SQLITE_IOERR_DELETE_NOENT;
    const b = base();
    return b.xDelete.?(b, z_name, sync_dir);
}

fn xAccess(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, flags: c_int, res: [*c]c_int) callconv(.c) c_int {
    // SQLite asks for "<name>-journal" and "<name>-wal" (hot journal check):
    // none exists for our names; answering here avoids a syscall.
    if (registry.isOurs(std.mem.span(z_name))) {
        res.* = 0;
        return c.SQLITE_OK;
    }
    const b = base();
    return b.xAccess.?(b, z_name, flags, res);
}

fn xFullPathname(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, n_out: c_int, z_out: [*c]u8) callconv(.c) c_int {
    const path = std.mem.span(z_name);
    if (registry.isOurs(path)) {
        // Already absolute and canonical; must not be resolved on disk.
        if (path.len + 1 > @as(usize, @intCast(n_out))) return c.SQLITE_CANTOPEN;
        @memcpy(z_out[0..path.len], path);
        z_out[path.len] = 0;
        return c.SQLITE_OK;
    }
    const b = base();
    return b.xFullPathname.?(b, z_name, n_out, z_out);
}

fn xDlOpen(_: [*c]c.sqlite3_vfs, z_filename: [*c]const u8) callconv(.c) ?*anyopaque {
    const b = base();
    return b.xDlOpen.?(b, z_filename);
}

fn xDlError(_: [*c]c.sqlite3_vfs, n_byte: c_int, z_err: [*c]u8) callconv(.c) void {
    const b = base();
    b.xDlError.?(b, n_byte, z_err);
}

fn xDlSym(_: [*c]c.sqlite3_vfs, handle: ?*anyopaque, z_symbol: [*c]const u8) callconv(.c) ?*const fn () callconv(.c) void {
    const b = base();
    return b.xDlSym.?(b, handle, z_symbol);
}

fn xDlClose(_: [*c]c.sqlite3_vfs, handle: ?*anyopaque) callconv(.c) void {
    const b = base();
    b.xDlClose.?(b, handle);
}

fn xRandomness(_: [*c]c.sqlite3_vfs, n_byte: c_int, z_out: [*c]u8) callconv(.c) c_int {
    const b = base();
    return b.xRandomness.?(b, n_byte, z_out);
}

fn xSleep(_: [*c]c.sqlite3_vfs, microseconds: c_int) callconv(.c) c_int {
    const b = base();
    return b.xSleep.?(b, microseconds);
}

fn xCurrentTime(_: [*c]c.sqlite3_vfs, out: [*c]f64) callconv(.c) c_int {
    const b = base();
    return b.xCurrentTime.?(b, out);
}

fn xGetLastError(_: [*c]c.sqlite3_vfs, n: c_int, z: [*c]u8) callconv(.c) c_int {
    const b = base();
    return b.xGetLastError.?(b, n, z);
}

fn xCurrentTimeInt64(_: [*c]c.sqlite3_vfs, out: [*c]c.sqlite3_int64) callconv(.c) c_int {
    const b = base();
    // The default VFS has version >= 2 (unix: 3), so this method exists.
    std.debug.assert(b.iVersion >= 2);
    return b.xCurrentTimeInt64.?(b, out);
}

// --- file methods --------------------------------------------------------------------

/// A connection inherited by a `fork()` child: its db belongs to the parent
/// (see the module documentation). The reason goes to `ramus_errmsg`.
inline fn inherited(f: *const File) bool {
    const db = f.db();
    if (db.pid == registry.currentPid()) return false;
    db.checkProcess() catch {};
    return true;
}

fn branchClose(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = File.of(file);
    if (inherited(f)) return c.SQLITE_OK; // the parent's handles stay as they are
    closeOurs(f);
    return c.SQLITE_OK;
}

fn snapshotClose(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = File.of(file);
    if (inherited(f)) return c.SQLITE_OK;
    closeOurs(f);
    return c.SQLITE_OK;
}

fn snapshotRead(file: [*c]c.sqlite3_file, buf: ?*anyopaque, amt: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_READ;
    return readFile(file, buf, amt, offset);
}

fn readFile(file: [*c]c.sqlite3_file, buf: ?*anyopaque, amt: c_int, offset: c.sqlite3_int64) c_int {
    const f = File.of(file);
    f.reads += 1;
    const out = @as([*]u8, @ptrCast(buf.?))[0..@intCast(amt)];
    const off: u64 = @intCast(offset);
    return switch (f.kind) {
        .branch => readView(f.target.branch.db, &f.target.branch.overlay, out, off),
        .snapshot => readView(f.target.snapshot.db, f.target.snapshot.tree.overlay(), out, off),
    };
}

/// Reads `out.len` bytes at `off` from the view of `ov` over `db`'s base.
pub fn readView(db: *const ramus.Db, ov: *const pagetable.Overlay, out: []u8, off: u64) c_int {
    const ps: u64 = db.page_size;
    var done: usize = 0;
    while (done < out.len) {
        const pos = off + done;
        const index = pos / ps;
        const in_page: usize = @intCast(pos % ps);
        const n = @min(@as(usize, @intCast(ps)) - in_page, out.len - done);
        const dst = out[done..][0..n];
        const lookup: pagetable.Lookup = if (index >= pagetable.max_pgno) .eof else ov.get(@intCast(index + 1));
        switch (lookup) {
            .page => |p| @memcpy(dst, p[in_page..][0..n]),
            .base => db.readBase(dst, pos) catch return c.SQLITE_IOERR_READ,
            .zero => @memset(dst, 0),
            .eof => {
                @memset(out[done..], 0);
                return c.SQLITE_IOERR_SHORT_READ;
            },
        }
        done += n;
    }
    return c.SQLITE_OK;
}

fn branchWrite(file: [*c]c.sqlite3_file, buf: ?*const anyopaque, amt: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_WRITE;
    const br = File.of(file).target.branch;
    const ps = br.db.page_size;
    if (amt != ps or @mod(offset, ps) != 0 or offset < 0) {
        debugLog("xWrite({d} bytes at {d}) on {s}: not one whole page of {d} bytes", .{ amt, offset, br.name, ps });
        return c.SQLITE_IOERR_WRITE;
    }
    const index: u64 = @intCast(@divExact(offset, ps));
    if (index >= pagetable.max_pgno) return c.SQLITE_IOERR_WRITE;
    const data = @as([*]const u8, @ptrCast(buf.?))[0..ps];
    return br.vfsWrite(@intCast(index + 1), data);
}

fn branchTruncate(file: [*c]c.sqlite3_file, size: c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_TRUNCATE;
    const br = File.of(file).target.branch;
    const ps = br.db.page_size;
    if (size < 0 or @mod(size, ps) != 0) {
        debugLog("xTruncate({d}) on {s}: not a multiple of the page size {d}", .{ size, br.name, ps });
        return c.SQLITE_IOERR_TRUNCATE;
    }
    const pages = @divExact(size, ps);
    if (pages > pagetable.max_pgno) return c.SQLITE_IOERR_TRUNCATE;
    return br.vfsTruncate(@intCast(pages));
}

/// A poisoned branch fails every I/O call with an SQLITE_IOERR code: SQLite
/// answers I/O errors by stopping (its pager enters the error state and
/// the statement fails), which is what a branch whose contents cannot be
/// trusted needs. SQLITE_CORRUPT is not a VFS method result in SQLite's
/// contract and would be reported as a damaged page.
fn branchRead(file: [*c]c.sqlite3_file, buf: ?*anyopaque, amt: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_READ;
    const br = File.of(file).target.branch;
    br.checkOwner("xRead");
    if (br.isPoisoned()) return c.SQLITE_IOERR_READ;
    return readFile(file, buf, amt, offset);
}

fn branchSync(file: [*c]c.sqlite3_file, _: c_int) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_FSYNC;
    const br = File.of(file).target.branch;
    if (br.isPoisoned()) return c.SQLITE_IOERR_FSYNC;
    br.endRollbackWindow();
    return c.SQLITE_OK; // nothing is durable: a branch lives in memory
}

fn branchFileSize(file: [*c]c.sqlite3_file, size: [*c]c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_FSTAT;
    if (File.of(file).target.branch.isPoisoned()) return c.SQLITE_IOERR_FSTAT;
    return xFileSize(file, size);
}

fn snapshotWrite(_: [*c]c.sqlite3_file, _: ?*const anyopaque, _: c_int, _: c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_READONLY;
}

fn snapshotTruncate(_: [*c]c.sqlite3_file, _: c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_READONLY;
}

fn xSync(_: [*c]c.sqlite3_file, _: c_int) callconv(.c) c_int {
    return c.SQLITE_OK; // nothing is durable: a branch lives in memory
}

fn snapshotFileSize(file: [*c]c.sqlite3_file, size: [*c]c.sqlite3_int64) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR_FSTAT;
    return xFileSize(file, size);
}

fn xFileSize(file: [*c]c.sqlite3_file, size: [*c]c.sqlite3_int64) c_int {
    const f = File.of(file);
    const bounds = switch (f.kind) {
        .branch => f.target.branch.overlay.bounds(),
        .snapshot => f.target.snapshot.tree.bounds(),
    };
    size.* = @as(c.sqlite3_int64, bounds.page_count) * f.db().page_size;
    return c.SQLITE_OK;
}

fn xLock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    File.of(file).lock = level;
    return c.SQLITE_OK;
}

fn xUnlock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    File.of(file).lock = level;
    return c.SQLITE_OK;
}

fn xCheckReservedLock(_: [*c]c.sqlite3_file, res: [*c]c_int) callconv(.c) c_int {
    res.* = 0; // nobody else can hold a lock on a branch or snapshot file
    return c.SQLITE_OK;
}

fn xFileControl(file: [*c]c.sqlite3_file, op: c_int, arg: ?*anyopaque) callconv(.c) c_int {
    if (inherited(File.of(file))) return c.SQLITE_IOERR;
    switch (op) {
        c.SQLITE_FCNTL_VFSNAME => {
            const out: *[*c]u8 = @ptrCast(@alignCast(arg.?));
            out.* = c.sqlite3_mprintf("%s", name.ptr);
            return c.SQLITE_OK;
        },
        c.SQLITE_FCNTL_PRAGMA => {
            const f = File.of(file);
            if (f.kind != .branch) return c.SQLITE_NOTFOUND;
            const az: [*][*c]u8 = @ptrCast(@alignCast(arg.?));
            const verdict = checkPragma(std.mem.span(az[1]), if (az[2] == null) null else std.mem.span(az[2]), f.db().page_size);
            const msg = verdict orelse return c.SQLITE_NOTFOUND;
            az[0] = c.sqlite3_mprintf("ramus: %s", msg.ptr);
            return c.SQLITE_ERROR;
        },
        c.SQLITE_FCNTL_SYNC, c.SQLITE_FCNTL_COMMIT_PHASETWO => {
            // The end of a rollback (FCNTL_SYNC is sent after every rollback
            // that wrote to the file, whatever `synchronous` is) or of a
            // commit. NOTFOUND keeps SQLite's default handling.
            const f = File.of(file);
            if (f.kind == .branch) {
                if (f.target.branch.isPoisoned()) return c.SQLITE_IOERR_FSYNC;
                f.target.branch.endRollbackWindow();
            }
            return c.SQLITE_NOTFOUND;
        },
        else => return c.SQLITE_NOTFOUND,
    }
}

/// Null if the pragma may run, else why it is refused on a branch.
pub fn checkPragma(pragma: []const u8, value: ?[]const u8, page_size: u32) ?[:0]const u8 {
    const v = value orelse return null; // queries pass through
    if (std.ascii.eqlIgnoreCase(pragma, "journal_mode")) {
        if (std.ascii.eqlIgnoreCase(v, "memory")) return null;
        return "a branch uses journal_mode=MEMORY; other journal modes (WAL, DELETE, TRUNCATE, PERSIST, OFF) are not supported";
    }
    if (std.ascii.eqlIgnoreCase(pragma, "locking_mode")) {
        if (std.ascii.eqlIgnoreCase(v, "exclusive")) return null;
        return "a branch uses locking_mode=EXCLUSIVE; locking_mode=NORMAL is not supported";
    }
    if (std.ascii.eqlIgnoreCase(pragma, "page_size")) {
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, v, " "), 10) catch return "page_size: not a number";
        if (n == page_size) return null;
        return "the page size of a branch is fixed by its base (a VACUUM would change it); page_size cannot be changed";
    }
    return null;
}

test "vfs: pragma checks" {
    const t = std.testing;
    try t.expect(checkPragma("journal_mode", null, 4096) == null);
    try t.expect(checkPragma("journal_mode", "MEMORY", 4096) == null);
    try t.expect(checkPragma("JOURNAL_MODE", "wal", 4096) != null);
    try t.expect(checkPragma("journal_mode", "off", 4096) != null);
    try t.expect(checkPragma("locking_mode", "Exclusive", 4096) == null);
    try t.expect(checkPragma("locking_mode", "normal", 4096) != null);
    try t.expect(checkPragma("page_size", "4096", 4096) == null);
    try t.expect(checkPragma("page_size", "8192", 4096) != null);
    try t.expect(checkPragma("cache_size", "10", 4096) == null);
}

fn xSectorSize(_: [*c]c.sqlite3_file) callconv(.c) c_int {
    return sector_size;
}

fn branchDeviceCharacteristics(_: [*c]c.sqlite3_file) callconv(.c) c_int {
    return branch_iocap;
}

fn snapshotDeviceCharacteristics(_: [*c]c.sqlite3_file) callconv(.c) c_int {
    return snapshot_iocap;
}

/// The VFS file behind a connection's main database, or null if it is not one
/// of ours (tests and the benchmark: xRead counts, direct reads).
pub fn fileOf(db: *c.sqlite3) ?*File {
    var p: [*c]c.sqlite3_file = null;
    if (c.sqlite3_file_control(db, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&p)) != c.SQLITE_OK or p == null) return null;
    if (p.*.pMethods != &branch_methods and p.*.pMethods != &snapshot_methods) return null;
    return File.of(p);
}

fn debugLog(comptime fmt: []const u8, args: anytype) void {
    if (std.debug.runtime_safety) std.log.scoped(.ramus_vfs).debug(fmt, args);
}
