//! Our SQLite build, as seen from Zig: the bindings generated from the pinned
//! amalgamation's sqlite3.h (import "sqlite_c", see build.zig) plus a few
//! helpers. The compile-time options are listed in build.zig (`sqlite_flags`).

pub const c = @import("sqlite_c");
