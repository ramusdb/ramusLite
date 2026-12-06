//! Fault injection for the OOM tests (test 10).
//!
//! * `Fault`: an allocator that wraps another one and fails on demand: after
//!   `arm(n, mode)`, n more allocations succeed and the next fails; `.once`
//!   fails only that one, `.sticky` every one from then on until `disarm`.
//!   (std.testing.FailingAllocator is always sticky.) Used as a `Db`'s
//!   allocator, it reaches every allocation ramus makes: handles, names and
//!   overlay pages and nodes. Resizes pass through: a failed resize is not an
//!   error for the caller, it allocates instead (and that allocation counts).
//!   Single-threaded use; the counters are atomic only so that a stray call
//!   from another thread is not a data race.
//! * `SqliteFault`: the same countdown for SQLite's own allocations, through
//!   `SQLITE_CONFIG_MALLOC` (needs `sqlite3_shutdown`, so only while no
//!   connection is open).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const c = @import("../sqlite.zig").c;

pub const Mode = enum { once, sticky };

pub const Fault = struct {
    backing: Allocator,
    /// Allocations left before the failure; maxInt = disarmed.
    countdown: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    mode: Mode = .once,
    /// Failures injected since the last `arm`.
    failures: std.atomic.Value(usize) = .init(0),
    /// Successful allocations since the last `arm`.
    allocs: std.atomic.Value(usize) = .init(0),

    pub fn init(backing: Allocator) Fault {
        return .{ .backing = backing };
    }

    pub fn allocator(f: *Fault) Allocator {
        return .{ .ptr = f, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Lets `n` allocations succeed, then fails the next one (`.once`) or all
    /// following ones (`.sticky`).
    pub fn arm(f: *Fault, n: usize, mode: Mode) void {
        f.mode = mode;
        f.failures.store(0, .monotonic);
        f.allocs.store(0, .monotonic);
        f.countdown.store(n, .monotonic);
    }

    pub fn disarm(f: *Fault) void {
        f.countdown.store(std.math.maxInt(usize), .monotonic);
    }

    pub fn failed(f: *const Fault) usize {
        return f.failures.load(.monotonic);
    }

    fn shouldFail(f: *Fault) bool {
        const left = f.countdown.load(.monotonic);
        if (left == std.math.maxInt(usize)) return false;
        if (left > 0) {
            f.countdown.store(left - 1, .monotonic);
            return false;
        }
        _ = f.failures.fetchAdd(1, .monotonic);
        if (f.mode == .once) f.disarm();
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const f: *Fault = @ptrCast(@alignCast(ctx));
        if (f.shouldFail()) return null;
        const p = f.backing.rawAlloc(len, alignment, ret) orelse return null;
        _ = f.allocs.fetchAdd(1, .monotonic);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret: usize) bool {
        const f: *Fault = @ptrCast(@alignCast(ctx));
        return f.backing.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const f: *Fault = @ptrCast(@alignCast(ctx));
        return f.backing.rawRemap(memory, alignment, new_len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        const f: *Fault = @ptrCast(@alignCast(ctx));
        f.backing.rawFree(memory, alignment, ret);
    }
};

test "fault: once and sticky" {
    var f: Fault = .init(std.testing.allocator);
    const a = f.allocator();
    f.arm(1, .once);
    const p = try a.create(u64);
    defer a.destroy(p);
    try std.testing.expectError(error.OutOfMemory, a.create(u64));
    const q = try a.create(u64); // once: the next one works again
    a.destroy(q);
    try std.testing.expectEqual(@as(usize, 1), f.failed());
    f.arm(0, .sticky);
    try std.testing.expectError(error.OutOfMemory, a.create(u64));
    try std.testing.expectError(error.OutOfMemory, a.create(u64));
    f.disarm();
    const r = try a.create(u64);
    a.destroy(r);
    try std.testing.expectEqual(@as(usize, 2), f.failed());
}

/// SQLite's allocations with a countdown (see the module documentation).
pub const SqliteFault = struct {
    var original: c.sqlite3_mem_methods = undefined;
    var countdown: std.atomic.Value(i64) = .init(-1);
    var failures: std.atomic.Value(usize) = .init(0);

    /// Shuts SQLite down and installs the wrapper. No connection may be open.
    pub fn install() !void {
        if (c.sqlite3_shutdown() != c.SQLITE_OK) return error.SqliteBusy;
        if (c.sqlite3_config(c.SQLITE_CONFIG_GETMALLOC, &original) != c.SQLITE_OK) return error.SqliteConfig;
        var methods = original;
        methods.xMalloc = xMalloc;
        methods.xRealloc = xRealloc;
        if (c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &methods) != c.SQLITE_OK) return error.SqliteConfig;
        if (c.sqlite3_initialize() != c.SQLITE_OK) return error.SqliteInit;
    }

    /// Restores SQLite's allocator. No connection may be open.
    pub fn uninstall() void {
        disarm();
        if (c.sqlite3_shutdown() != c.SQLITE_OK) @panic("sqlite3_shutdown with connections open");
        if (c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &original) != c.SQLITE_OK) @panic("restoring SQLite's allocator");
        if (c.sqlite3_initialize() != c.SQLITE_OK) @panic("sqlite3_initialize");
    }

    /// Lets `n` allocations succeed, then fails every following one until
    /// `disarm` (SQLite gives up at its first failure anyway).
    pub fn arm(n: usize) void {
        failures.store(0, .monotonic);
        countdown.store(@intCast(n), .monotonic);
    }

    pub fn disarm() void {
        countdown.store(-1, .monotonic);
    }

    pub fn failed() usize {
        return failures.load(.monotonic);
    }

    fn shouldFail() bool {
        const left = countdown.load(.monotonic);
        if (left < 0) return false;
        if (left > 0) {
            countdown.store(left - 1, .monotonic);
            return false;
        }
        _ = failures.fetchAdd(1, .monotonic);
        return true;
    }

    fn xMalloc(n: c_int) callconv(.c) ?*anyopaque {
        if (shouldFail()) return null;
        return original.xMalloc.?(n);
    }

    fn xRealloc(p: ?*anyopaque, n: c_int) callconv(.c) ?*anyopaque {
        if (shouldFail()) return null;
        return original.xRealloc.?(p, n);
    }
};
