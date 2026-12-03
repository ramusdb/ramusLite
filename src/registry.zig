//! Process-wide registry that binds SQLite file names to branches and
//! snapshots, so that `xOpen` can find the object a connection is opened on
//! without raw pointers in file names.
//!
//! Names are `/ramus/<db-id>/b<id>` (branch) and `/ramus/<db-id>/s<id>`
//! (snapshot); ids come from one process-wide counter and are never reused.
//! One mutex guards the map and the state transitions that must not race with
//! a lookup: a snapshot's last release (it is removed before it is freed) and
//! a branch's file slot (`Branch.file`, `Branch.opener`).

const std = @import("std");
const ramus = @import("ramus.zig");

pub const prefix = "/ramus/";

pub const Entry = union(enum) {
    branch: *ramus.Branch,
    snapshot: *ramus.Snapshot,
};

/// The parsed form of a registered name.
pub const Name = struct {
    db: u64,
    kind: enum { branch, snapshot },
    id: u64,
};

var mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var map: std.AutoHashMapUnmanaged(u64, Entry) = .empty;
var next_id: std.atomic.Value(u64) = .init(1);

/// The registry's own storage. Not the db's allocator: one map serves every
/// db in the process.
const gpa = std.heap.c_allocator;

pub fn newId() u64 {
    return next_id.fetchAdd(1, .monotonic);
}

pub fn lock() void {
    std.debug.assert(std.c.pthread_mutex_lock(&mutex) == .SUCCESS);
}

pub fn unlock() void {
    std.debug.assert(std.c.pthread_mutex_unlock(&mutex) == .SUCCESS);
}

pub fn add(id: u64, entry: Entry) error{OutOfMemory}!void {
    lock();
    defer unlock();
    try map.put(gpa, id, entry);
}

/// Caller holds the lock.
pub fn removeLocked(id: u64) void {
    std.debug.assert(map.remove(id));
}

/// Caller holds the lock.
pub fn getLocked(id: u64) ?Entry {
    return map.get(id);
}

/// Number of registered names (tests).
pub fn count() usize {
    lock();
    defer unlock();
    return map.count();
}

/// Parses `/ramus/<db>/b<id>` or `/ramus/<db>/s<id>`; null for any other name.
pub fn parse(name: []const u8) ?Name {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const rest = name[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const db = std.fmt.parseInt(u64, rest[0..slash], 10) catch return null;
    const leaf = rest[slash + 1 ..];
    if (leaf.len < 2) return null;
    const kind: @FieldType(Name, "kind") = switch (leaf[0]) {
        'b' => .branch,
        's' => .snapshot,
        else => return null,
    };
    const id = std.fmt.parseInt(u64, leaf[1..], 10) catch return null;
    return .{ .db = db, .kind = kind, .id = id };
}

/// Whether `name` is in the registry's name space (also for journal and WAL
/// names derived from a registered name, e.g. `/ramus/1/b2-journal`).
pub fn isOurs(name: []const u8) bool {
    return std.mem.startsWith(u8, name, prefix);
}

test "registry: name parsing" {
    const t = std.testing;
    const n = parse("/ramus/12/b345").?;
    try t.expectEqual(@as(u64, 12), n.db);
    try t.expectEqual(@as(u64, 345), n.id);
    try t.expect(n.kind == .branch);
    try t.expect(parse("/ramus/1/s2").?.kind == .snapshot);
    try t.expect(parse("/ramus/1/b2-journal") == null);
    try t.expect(parse("/ramus/1/x2") == null);
    try t.expect(parse("/ramus/x/b2") == null);
    try t.expect(parse("/tmp/a.db") == null);
    try t.expect(parse("/ramus/1/b") == null);
    try t.expect(isOurs("/ramus/1/b2-journal"));
}
