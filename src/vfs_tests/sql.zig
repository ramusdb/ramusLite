//! Small SQLite helpers for the tests: open, exec, and collect result rows as
//! text. Failures return errors and print SQLite's message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("../sqlite.zig").c;

pub const Error = Allocator.Error || error{Sqlite};

pub fn open(path: [:0]const u8, flags: c_int, vfs: ?[:0]const u8) Error!*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open_v2(path, &db, flags, if (vfs) |v| v.ptr else null);
    if (rc != c.SQLITE_OK) {
        std.debug.print("sqlite3_open_v2({s}, vfs={?s}): {s}\n", .{ path, vfs, c.sqlite3_errstr(rc) });
        if (db) |d| _ = c.sqlite3_close(d);
        return error.Sqlite;
    }
    return db.?;
}

pub fn close(db: *c.sqlite3) void {
    const rc = c.sqlite3_close(db);
    if (rc != c.SQLITE_OK) std.debug.panic("sqlite3_close: {s}", .{c.sqlite3_errstr(rc)});
}

pub fn exec(db: *c.sqlite3, sql: [:0]const u8) Error!void {
    var msg: [*c]u8 = null;
    const rc = c.sqlite3_exec(db, sql, null, null, &msg);
    defer c.sqlite3_free(msg);
    if (rc != c.SQLITE_OK) {
        const text: [*:0]const u8 = if (msg != null) msg else c.sqlite3_errstr(rc);
        std.debug.print("exec \"{s}\": {s}\n", .{ sql, text });
        return error.Sqlite;
    }
}

/// Result rows as text (NULL as "NULL"), columns joined by '|'. Free with
/// `freeRows`.
pub fn rows(gpa: Allocator, db: *c.sqlite3, sql: [:0]const u8) Error![][]u8 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) {
        std.debug.print("prepare \"{s}\": {s}\n", .{ sql, c.sqlite3_errmsg(db) });
        return error.Sqlite;
    }
    defer _ = c.sqlite3_finalize(stmt);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |line| gpa.free(line);
        out.deinit(gpa);
    }
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) {
            std.debug.print("step \"{s}\": {s}\n", .{ sql, c.sqlite3_errmsg(db) });
            return error.Sqlite;
        }
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(gpa);
        const n = c.sqlite3_column_count(stmt);
        var i: c_int = 0;
        while (i < n) : (i += 1) {
            if (i > 0) try line.append(gpa, '|');
            const text = c.sqlite3_column_text(stmt, i);
            if (text == null) {
                try line.appendSlice(gpa, "NULL");
            } else {
                const len: usize = @intCast(c.sqlite3_column_bytes(stmt, i));
                try line.appendSlice(gpa, text[0..len]);
            }
        }
        try out.append(gpa, try line.toOwnedSlice(gpa));
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeRows(gpa: Allocator, r: []const []u8) void {
    for (r) |line| gpa.free(line);
    gpa.free(r);
}

/// The single value of a one-row, one-column query, as text.
pub fn scalar(gpa: Allocator, db: *c.sqlite3, sql: [:0]const u8) Error![]u8 {
    const r = try rows(gpa, db, sql);
    defer gpa.free(r);
    if (r.len != 1) {
        for (r) |line| gpa.free(line);
        std.debug.print("scalar \"{s}\": {d} rows\n", .{ sql, r.len });
        return error.Sqlite;
    }
    return r[0];
}
