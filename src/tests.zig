//! Test root: `zig build test`, `test-long` and `test-tsan` compile this file.
//! Kept apart from `pagetable.zig` so that importing the page table (as the
//! benchmark does) does not pull in the tests and their helper files.

test {
    _ = @import("pagetable.zig");
    _ = @import("pagetable_test.zig");
}
