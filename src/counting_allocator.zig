//! Wraps an allocator and counts allocations and live bytes (requested sizes).
//! Thread-safe as long as the backing allocator is: counters are atomic.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Counting = @This();

backing: Allocator,
allocs: std.atomic.Value(usize) = .init(0),
frees: std.atomic.Value(usize) = .init(0),
live_bytes: std.atomic.Value(usize) = .init(0),
peak_bytes: std.atomic.Value(usize) = .init(0),

pub fn init(backing: Allocator) Counting {
    return .{ .backing = backing };
}

pub fn allocator(self: *Counting) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

pub fn liveBytes(self: *const Counting) usize {
    return self.live_bytes.load(.monotonic);
}

pub fn allocCount(self: *const Counting) usize {
    return self.allocs.load(.monotonic);
}

pub fn freeCount(self: *const Counting) usize {
    return self.frees.load(.monotonic);
}

pub fn liveAllocs(self: *const Counting) usize {
    return self.allocs.load(.monotonic) - self.frees.load(.monotonic);
}

fn grew(self: *Counting, by: usize) void {
    const now = self.live_bytes.fetchAdd(by, .monotonic) + by;
    _ = self.peak_bytes.fetchMax(now, .monotonic);
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self: *Counting = @ptrCast(@alignCast(ctx));
    const p = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
    _ = self.allocs.fetchAdd(1, .monotonic);
    self.grew(len);
    return p;
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *Counting = @ptrCast(@alignCast(ctx));
    if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
    if (new_len > memory.len) self.grew(new_len - memory.len) else _ = self.live_bytes.fetchSub(memory.len - new_len, .monotonic);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *Counting = @ptrCast(@alignCast(ctx));
    const p = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    if (new_len > memory.len) self.grew(new_len - memory.len) else _ = self.live_bytes.fetchSub(memory.len - new_len, .monotonic);
    return p;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const self: *Counting = @ptrCast(@alignCast(ctx));
    self.backing.rawFree(memory, alignment, ret_addr);
    _ = self.frees.fetchAdd(1, .monotonic);
    _ = self.live_bytes.fetchSub(memory.len, .monotonic);
}
