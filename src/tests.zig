//! Test root: `zig build test`, `test-long` and `test-tsan` compile this file.
//! Kept apart from the modules under test so that importing them (as the
//! benchmarks and the library do) does not pull in the tests and their helper
//! files.

test {
    _ = @import("pagetable.zig");
    _ = @import("pagetable_test.zig");
    _ = @import("ramus.zig");
    _ = @import("c_api.zig");
    _ = @import("registry.zig");
    _ = @import("vfs.zig");
    _ = @import("vfs_tests/smoke.zig");
    _ = @import("vfs_tests/read_test.zig");
    _ = @import("vfs_tests/snapshot_test.zig");
    _ = @import("vfs_tests/sqlgen.zig");
    _ = @import("vfs_tests/minimize.zig");
    _ = @import("vfs_tests/differential_test.zig");
    _ = @import("vfs_tests/limit_test.zig");
    _ = @import("vfs_tests/fork_test.zig");
    _ = @import("vfs_tests/diff_test.zig");
    _ = @import("vfs_tests/fault.zig");
    _ = @import("vfs_tests/oom_test.zig");
    _ = @import("vfs_tests/process_test.zig");
    _ = @import("vfs_tests/thread_test.zig");
}
