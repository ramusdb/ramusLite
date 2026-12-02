//! ramusLite's Zig API. The C API (`c_api.zig`, `include/ramus.h`) is a thin
//! layer over it.
//!
//! Step 1: return codes only; databases, snapshots and branches come in steps
//! 2-4.

/// Return codes shared with the C API (`RAMUS_*` in ramus.h).
pub const Code = enum(c_int) {
    ok = 0,
    nomem = 1,
    busy = 2,
    ioerr = 3,
    format = 4,
    misuse = 5,
    _,

    pub fn describe(code: Code) [:0]const u8 {
        return switch (code) {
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

test "Code values match ramus.h" {
    const std = @import("std");
    try std.testing.expectEqual(@as(c_int, 0), @intFromEnum(Code.ok));
    try std.testing.expectEqual(@as(c_int, 5), @intFromEnum(Code.misuse));
    try std.testing.expectEqualStrings("unknown ramus return code", Code.describe(@enumFromInt(99)));
}
