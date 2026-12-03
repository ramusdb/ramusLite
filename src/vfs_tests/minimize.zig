//! Delta debugging (a simplified ddmin) over a list of statements: drops
//! chunks, halving the chunk size down to single statements, and keeps every
//! removal after which the script still fails. Used by the differential test
//! to print a short reproducer.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Shrinks `0..n` to a subset of indices for which `ctx.fails(subset)` is
/// still true, calling it at most `budget` times. `ctx.fails(all)` is assumed
/// true. Returns the indices in order, owned by the caller.
pub fn minimize(gpa: Allocator, n: usize, ctx: anytype, budget: usize) ![]usize {
    var cur = try gpa.alloc(usize, n);
    errdefer gpa.free(cur);
    for (cur, 0..) |*x, i| x.* = i;
    var scratch = try gpa.alloc(usize, n);
    defer gpa.free(scratch);
    var calls: usize = 0;
    var parts: usize = 2;
    outer: while (cur.len > 1) {
        const chunk = std.math.divCeil(usize, cur.len, parts) catch unreachable;
        var removed = false;
        var start: usize = 0;
        while (start < cur.len) {
            if (calls == budget) break :outer;
            const end = @min(start + chunk, cur.len);
            const cand = scratch[0 .. cur.len - (end - start)];
            @memcpy(cand[0..start], cur[0..start]);
            @memcpy(cand[start..], cur[end..]);
            calls += 1;
            if (try ctx.fails(cand)) {
                @memcpy(cur[0..cand.len], cand);
                cur = cur[0..cand.len];
                removed = true;
            } else {
                start = end;
            }
        }
        if (removed) {
            parts = @max(parts - 1, 2);
        } else {
            if (chunk == 1) break;
            parts = @min(parts * 2, cur.len);
        }
    }
    // `cur` may be a prefix of the original allocation.
    const out = try gpa.dupe(usize, cur);
    gpa.free(cur.ptr[0..n]);
    return out;
}

test "minimize: finds the statements that matter" {
    const Ctx = struct {
        calls: usize = 0,
        pub fn fails(c: *@This(), idx: []const usize) !bool {
            c.calls += 1;
            var a = false;
            var b = false;
            var order_ok = false;
            for (idx) |i| {
                if (i == 17) a = true;
                if (i == 230 and a) {
                    b = true;
                    order_ok = true;
                }
            }
            for (idx) |i| if (i == 401 and b and order_ok) return true;
            return false;
        }
    };
    var ctx: Ctx = .{};
    const out = try minimize(std.testing.allocator, 500, &ctx, 10_000);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(usize, &.{ 17, 230, 401 }, out);
    try std.testing.expect(ctx.calls < 500);
}

test "minimize: stops at the budget" {
    const Ctx = struct {
        pub fn fails(_: *@This(), idx: []const usize) !bool {
            return idx.len > 0;
        }
    };
    var ctx: Ctx = .{};
    const out = try minimize(std.testing.allocator, 100, &ctx, 3);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len < 100);
}
