//! Test root: `zig build test`, `test-long` and `test-tsan` compile this file.
//! Kept apart from the modules under test so that importing them (as the
//! benchmarks and the library do) does not pull in the tests and their helper
//! files.

test {
    _ = @import("pagetable.zig");
    _ = @import("pagetable_test.zig");
    _ = @import("ramus.zig");
    _ = @import("c_api.zig");
    _ = @import("vfs_tests/smoke.zig");
}
