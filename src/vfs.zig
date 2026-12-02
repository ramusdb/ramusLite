//! The "ramus" SQLite VFS.
//!
//! Registered at the end of every `sqlite3_initialize()` through
//! `SQLITE_EXTRA_INIT=ramus_extra_init` (build.zig), never as the default VFS:
//! the stock `unix` VFS of the same SQLite build stays the default and serves
//! every baseline.
//!
//! Step 1: registration only. Every call is delegated to the default VFS
//! (`unix`), files included. Steps 2-4 add branch and snapshot files: `xOpen`
//! will serve names registered by the library and keep delegating everything
//! else (temp databases, temp and sub-journals, VACUUM's temp database, ATTACH
//! of a regular path), as here.

const std = @import("std");
const c = @import("sqlite.zig").c;

pub const name = "ramus";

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
    // Delegated files live in the sqlite3_file buffer SQLite allocates for us.
    vfs.szOsFile = dflt.szOsFile;
    vfs.mxPathname = dflt.mxPathname;
    return c.sqlite3_vfs_register(&vfs, 0);
}

fn base() *c.sqlite3_vfs {
    // Set before the VFS is registered, so before SQLite can call us.
    return default_vfs.?;
}

fn xOpen(_: [*c]c.sqlite3_vfs, z_name: c.sqlite3_filename, file: [*c]c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) callconv(.c) c_int {
    const b = base();
    return b.xOpen.?(b, z_name, file, flags, out_flags);
}

fn xDelete(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, sync_dir: c_int) callconv(.c) c_int {
    const b = base();
    return b.xDelete.?(b, z_name, sync_dir);
}

fn xAccess(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, flags: c_int, res: [*c]c_int) callconv(.c) c_int {
    const b = base();
    return b.xAccess.?(b, z_name, flags, res);
}

fn xFullPathname(_: [*c]c.sqlite3_vfs, z_name: [*c]const u8, n_out: c_int, z_out: [*c]u8) callconv(.c) c_int {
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
