//! Process-wide registry that binds SQLite file names to branches and
//! snapshots, so that `xOpen` can find the object a connection is opened on
//! without raw pointers in file names.
//!
//! Names are `/ramus/<nonce>/<db-id>/b<id>` (branch) and
//! `/ramus/<nonce>/<db-id>/s<id>` (snapshot). Ids come from one process-wide
//! counter and are never reused. The nonce is 16 hex digits of randomness
//! chosen once per process (and again in a `fork()` child), so a name that
//! comes from another process, whose ids restart at 1, can never match an
//! object of this one: `parse` refuses a foreign nonce.
//!
//! One mutex guards the map and the state transitions that must not race with
//! a lookup: a snapshot's last release (it is removed before it is freed) and
//! a branch's file slot (`Branch.file`, `Branch.opener`).
//!
//! `fork()`: `init` registers `pthread_atfork` handlers. The forking thread
//! takes the mutex before the fork and releases it on both sides, so the
//! child's copy of the map is consistent and its mutex is free. The child
//! records its own pid and picks a new nonce: handles inherited from the
//! parent (whose `Db.pid` is the parent's) are refused, their names no longer
//! parse, and new dbs opened in the child work.

const std = @import("std");
const builtin = @import("builtin");
const ramus = @import("ramus.zig");
const os = @import("os.zig");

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

/// Set once by `init` (under the mutex), and in a fork child.
var initialized: bool = false;
var current_pid: std.atomic.Value(c_int) = .init(0);
var nonce: std.atomic.Value(u64) = .init(0);

/// The registry's own storage. Not the db's allocator: one map serves every
/// db in the process.
const gpa = std.heap.c_allocator;

/// Tests only: after this many more successful `add`s, the next one fails
/// with OutOfMemory (as if the map had to grow and the allocation failed);
/// null = never.
pub var test_fail_add_after: if (builtin.is_test) ?u32 else void = if (builtin.is_test) null else {};

/// Sets up the process state (pid, nonce, fork handlers) on first use. Every
/// `Db.open` calls it; cheap after the first call.
pub fn init() void {
    lock();
    defer unlock();
    if (initialized) return;
    initialized = true;
    current_pid.store(std.c.getpid(), .release);
    nonce.store(newNonce(), .release);
    if (std.c.pthread_atfork(atforkPrepare, atforkParent, atforkChild) != 0)
        std.debug.panic("ramus: pthread_atfork failed", .{});
}

/// This process's pid, as seen by the registry (updated in a fork child).
/// One atomic load: the VFS checks it on every file call.
pub inline fn currentPid() c_int {
    return current_pid.load(.monotonic);
}

fn newNonce() u64 {
    var bytes: [8]u8 = undefined;
    if (os.ramus_os_random(&bytes, bytes.len) != 0) {
        // No entropy source: the pid and a stack address (randomized by
        // ASLR) still make an accidental match with another live process
        // unlikely.
        var h = std.hash.Wyhash.init(@intCast(std.c.getpid()));
        const addr = @intFromPtr(&bytes);
        h.update(std.mem.asBytes(&addr));
        return h.final();
    }
    return std.mem.readInt(u64, &bytes, .little);
}

fn atforkPrepare() callconv(.c) void {
    lock();
}

fn atforkParent() callconv(.c) void {
    unlock();
}

fn atforkChild() callconv(.c) void {
    current_pid.store(std.c.getpid(), .release);
    nonce.store(newNonce(), .release);
    unlock();
}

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
    if (builtin.is_test) if (test_fail_add_after) |n| {
        if (n == 0) {
            test_fail_add_after = null;
            return error.OutOfMemory;
        }
        test_fail_add_after = n - 1;
    };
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

/// Writes `/ramus/<nonce>/<db>/<kind><id>` with this process's nonce.
pub fn makeName(alloc: std.mem.Allocator, db: u64, kind: @FieldType(Name, "kind"), id: u64) error{OutOfMemory}![:0]u8 {
    const k: u8 = switch (kind) {
        .branch => 'b',
        .snapshot => 's',
    };
    return std.fmt.allocPrintSentinel(alloc, "{s}{x:0>16}/{d}/{c}{d}", .{ prefix, nonce.load(.monotonic), db, k, id }, 0);
}

/// Parses a name made by `makeName` in this process; null for any other name,
/// including a ramus name from another process (or from the parent of a
/// fork child).
pub fn parse(name: []const u8) ?Name {
    return parseWith(name, nonce.load(.monotonic));
}

fn parseWith(name: []const u8, want_nonce: u64) ?Name {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    var rest = name[prefix.len..];
    if (rest.len < 17 or rest[16] != '/') return null;
    const n = std.fmt.parseInt(u64, rest[0..16], 16) catch return null;
    if (n != want_nonce) return null;
    rest = rest[17..];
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
/// names derived from a registered name, e.g. `/ramus/<nonce>/1/b2-journal`,
/// and for names of other processes): such names never reach the disk.
pub fn isOurs(name: []const u8) bool {
    return std.mem.startsWith(u8, name, prefix);
}

test "registry: name parsing" {
    const t = std.testing;
    const nz: u64 = 0x0123456789abcdef;
    const n = parseWith("/ramus/0123456789abcdef/12/b345", nz).?;
    try t.expectEqual(@as(u64, 12), n.db);
    try t.expectEqual(@as(u64, 345), n.id);
    try t.expect(n.kind == .branch);
    try t.expect(parseWith("/ramus/0123456789abcdef/1/s2", nz).?.kind == .snapshot);
    try t.expect(parseWith("/ramus/0123456789abcdee/1/s2", nz) == null); // another process
    try t.expect(parseWith("/ramus/1/s2", nz) == null); // old format, no nonce
    try t.expect(parseWith("/ramus/0123456789abcdef/1/b2-journal", nz) == null);
    try t.expect(parseWith("/ramus/0123456789abcdef/1/x2", nz) == null);
    try t.expect(parseWith("/ramus/0123456789abcdef/x/b2", nz) == null);
    try t.expect(parseWith("/tmp/a.db", nz) == null);
    try t.expect(parseWith("/ramus/0123456789abcdef/1/b", nz) == null);
    try t.expect(isOurs("/ramus/0123456789abcdef/1/b2-journal"));

    init();
    const made = try makeName(t.allocator, 7, .snapshot, 9);
    defer t.allocator.free(made);
    const back = parse(made).?;
    try t.expectEqual(@as(u64, 7), back.db);
    try t.expectEqual(@as(u64, 9), back.id);
    try t.expect(back.kind == .snapshot);
}
