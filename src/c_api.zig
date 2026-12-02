//! The C ABI declared in `include/ramus.h`; root of libramus.a. Each export is
//! a thin wrapper over `ramus.zig`.

const ramus = @import("ramus.zig");

comptime {
    // The VFS registers itself through SQLITE_EXTRA_INIT (ramus_extra_init),
    // which SQLite calls from sqlite3_initialize().
    _ = @import("vfs.zig");
}

export fn ramus_errstr(rc: c_int) [*:0]const u8 {
    return ramus.Code.describe(@enumFromInt(rc)).ptr;
}
