//! Test 1 (build smoke): our SQLite build has the expected version and
//! compile options, and the "ramus" VFS is registered and is not the default.
//! The C ABI counterpart is tests/c_api_test.c.

const std = @import("std");
const testing = std.testing;
const c = @import("../sqlite.zig").c;
const vfs = @import("../vfs.zig");
const sql = @import("sql.zig");
const test_options = @import("test_options");

/// Options every binary of the project is built with (build.zig `sqlite_flags`),
/// as `PRAGMA compile_options` spells them.
const required_options = [_][]const u8{
    "THREADSAFE=2",
    "ENABLE_DBSTAT_VTAB",
    "DEFAULT_MEMSTATUS=0",
    "DQS=0",
    "OMIT_SHARED_CACHE",
    "EXTRA_INIT=ramus_extra_init",
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

test "smoke: SQLite version and compile options" {
    const gpa = testing.allocator;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_initialize());

    const version = std.mem.span(c.sqlite3_libversion());
    const source_id = std.mem.span(c.sqlite3_sourceid());
    try testing.expectEqualStrings(c.SQLITE_VERSION, version);
    try testing.expectEqualStrings("3.54.1", version);
    try testing.expectEqual(@as(c_int, 3054001), c.sqlite3_libversion_number());
    try testing.expectEqualStrings(c.SQLITE_SOURCE_ID, source_id);
    try testing.expectEqual(@as(c_int, 2), c.sqlite3_threadsafe());

    const db = try sql.open(":memory:", c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null);
    defer sql.close(db);
    const options = try sql.rows(gpa, db, "PRAGMA compile_options");
    defer sql.freeRows(gpa, options);

    std.debug.print("\nSQLite {s} ({s})\ncompile options:", .{ version, source_id });
    for (options) |o| std.debug.print(" {s}", .{o});
    std.debug.print("\n", .{});

    for (required_options) |o| {
        if (!contains(options, o)) {
            std.debug.print("missing compile option {s}\n", .{o});
            return error.TestUnexpectedResult;
        }
    }
    // SQLITE_DEBUG only in Debug test builds (build.zig).
    try testing.expectEqual(test_options.sqlite_debug, contains(options, "DEBUG"));
    try testing.expect(!contains(options, "ENABLE_BATCH_ATOMIC_WRITE"));

    // dbstat is usable (ramus_diff_tables relies on it).
    const n = try sql.scalar(gpa, db, "SELECT count(*) >= 0 FROM dbstat");
    defer gpa.free(n);
    try testing.expectEqualStrings("1", n);
}

test "smoke: ramus VFS registered, not the default, survives re-initialization" {
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_initialize());
    for (0..2) |round| {
        const ours: *c.sqlite3_vfs = c.sqlite3_vfs_find(vfs.name) orelse return error.TestUnexpectedResult;
        const dflt: *c.sqlite3_vfs = c.sqlite3_vfs_find(null) orelse return error.TestUnexpectedResult;
        try testing.expect(ours != dflt);
        try testing.expectEqualStrings("ramus", std.mem.span(ours.zName));
        try testing.expectEqualStrings("unix", std.mem.span(dflt.zName));
        try testing.expect(ours.szOsFile >= dflt.szOsFile);
        if (round == 0) {
            // SQLITE_EXTRA_INIT runs again on the next initialize.
            try testing.expectEqual(c.SQLITE_OK, c.sqlite3_shutdown());
            try testing.expectEqual(c.SQLITE_OK, c.sqlite3_initialize());
        }
    }
}

test "smoke: a regular file opened through ramus is served by the default VFS" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fmt.allocPrintSentinel(gpa, "{s}/plain.db", .{dir}, 0);
    defer gpa.free(path);

    {
        const db = try sql.open(path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, vfs.name);
        defer sql.close(db);
        var name: [*c]u8 = null;
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_file_control(db, "main", c.SQLITE_FCNTL_VFSNAME, @ptrCast(&name)));
        defer c.sqlite3_free(name);
        try testing.expectEqualStrings("unix", std.mem.span(name));
        try sql.exec(db, "CREATE TABLE t(x); INSERT INTO t VALUES (42);");
    }
    const db = try sql.open(path, c.SQLITE_OPEN_READONLY, "unix");
    defer sql.close(db);
    const v = try sql.scalar(gpa, db, "SELECT x FROM t");
    defer gpa.free(v);
    try testing.expectEqualStrings("42", v);
}
