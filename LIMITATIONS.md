# Limitations register

Known limitations, workarounds and assumptions of ramusLite. Entries are never
deleted: a resolved entry is closed with a pointer to the fix. Ids are `L<n>`.

| Id | Area | Status |
|----|------|--------|
| L1 | Fuzzing on macOS | closed (works) |
| L2 | ThreadSanitizer on macOS arm64 | mitigated (works, with gaps; re-run on Linux) |
| L3 | Benchmark platform | open |
| L4 | `page_size` changes | open (by design) |
| L5 | `getMut` lifetime checks are Debug-only and partial | open |
| L6 | Panics in the model test are not shrunk | open |
| L7 | Capacity slack after in-place truncation | accepted |
| L8 | 32-bit reference counts | accepted |
| L9 | `diff` does not list pages held by neither overlay | by design |
| L10 | Two allocations per new page | open (benchmark) |
| L11 | `stats` is a snapshot under concurrency | accepted |
| L12 | `get` / iterator slices are not lifetime-checked | open |
| L13 | Single-owner `Overlay` and `Snapshot` rules are not enforced | open |
| L14 | Freed memory is poisoned in safety builds | accepted |

## L1. Fuzzing on macOS
Expected to be Linux-only. Verified on 2026-12-02 with Zig 0.17.1 on macOS 26 /
arm64 (LLVM backend): `zig build test --fuzz=20K` runs the fuzz test (30 195
runs, no failure). The seeded model test (`zig build test`, `-Dseed`, `-Dseeds`,
`-Dops`) stays the primary check: it is reproducible from a seed and shrinks a
failure to a minimal operation list. Fuzz inputs are capped at 400 operations.

## L2. ThreadSanitizer on macOS arm64
Verified 2026-12-02 (Zig 0.17.1, macOS 26 / arm64): `zig build test-tsan` builds
the `threads:` tests with `sanitize_thread` and runs them (20 rounds, ~7 s).
TSan works, with gaps that the test works around:
* TSan does not treat `free` as an access that conflicts with an earlier read
  on another thread, and it misses races with a `@memset` over a runtime
  range and with reads done by `@memcpy`. So a missing release/acquire on the
  last reference drop would go unseen. Workaround: safety builds poison freed
  nodes and pages with word-sized volatile stores (L14), skipping the word
  that holds the atomic `refs` (a write range starting on it is skipped by TSan).
  Those stores are seen only in Debug, so `test-tsan` always builds Debug.
* `std.testing.allocator` takes a mutex on every call, which creates
  happens-before edges between all threads and hides ordering bugs. Under TSan
  the test allocates with libc `malloc` (`c_allocator`), which adds none.
* A TSan report does not fail the process by itself; the step sets
  `TSAN_OPTIONS=halt_on_error=1`.
Checked by injecting bugs; each made `test-tsan` fail with a report:
non-atomic increment in `Snapshot.fork`; `.monotonic` instead of
release + acquire on the last drop (page bytes read on one thread, freed on
another); `.monotonic` instead of `.acquire` in the uniqueness check (in-place
write racing with another thread's path-copy read).
Remaining: the final TSan run belongs on Linux x86_64 (with L3), where TSan
also checks `free`; and TSan only sees interleavings that the test produces.

## L3. Benchmark platform
Benchmark numbers in `docs/pagetable.md` are taken on macOS / Apple A18 Pro
(arm64). Final numbers will be re-run on Linux x86_64; allocator behavior
(L10) and atomics costs differ between the two.

## L4. `page_size` changes are not supported
An overlay's page size is fixed by `Overlay.init`. A database whose page size
changes (e.g. `PRAGMA page_size` followed by `VACUUM`, which rewrites the file
with a new page size) cannot be represented by an existing overlay or its forks.
The VFS must refuse such a change, or rebuild the branch from scratch.

## L5. `getMut` lifetime checks are Debug-only and partial
Rule: a `MutPage.data` slice is valid only until the next mutating operation
on its overlay (`fork`, `put`, `getMut`, `truncate`, `deinit`). Writing through
it after `fork` would corrupt a page now shared with the fork. Enforcement,
only when `std.debug.runtime_safety` is on:
* `Overlay.checkMut(m)` panics if any mutating operation happened since `m`
  was returned (generation counter). The VFS must call it; a bare slice cannot
  check itself.
* `fork` checksums the page of the latest `getMut` (if no operation happened
  since); the overlay's next operation or `deinit` verifies it and panics on
  a mismatch. A stale write is detected late (at that next operation), and only
  for the most recent `getMut` page; older stale slices are covered only by
  `checkMut`.

## L6. Panics in the model test are not shrunk
The model test shrinks failures that surface as errors (model mismatches,
`verify` errors, leaks). A bug that trips an assertion, an allocator check or
a segfault aborts the test process: the seed is reproducible, but no minimal
sequence is printed.

## L7. Capacity slack after in-place truncation
Truncating an exclusively owned node clears its bitmap bits in place and keeps
its allocated capacity (`Node.cap`); the slack is reused by later inserts into
that node, and freed with the node. `stats` and `verify` count the allocated
capacity.

## L8. 32-bit reference counts
Reference counts are `u32`. More than 2^32 - 1 references to one node or page
(forks of one branch alive at once) panics with "reference count overflow".

## L9. `diff` does not list pages held by neither overlay
`diff` reports pages that at least one overlay holds. Pages held by neither can
still read differently because of the bounds (`page_count`, `base_limit`):
one branch truncated, or grew leaving holes. Listing them one by one could mean
billions of callbacks (a write to pgno 4294967294), so `diff` returns both
branches' bounds and the caller derives those ranges.

## L10. Two allocations per new page
A page is a small header (`refs`, data pointer) plus a separately allocated
buffer of exactly `page_size` bytes aligned to `min(page_size, 4096)`. One
combined allocation would cost an extra page with most allocators. The cost
(two allocations, one more pointer hop in `get`) is to be measured by the
benchmark.

## L11. `stats` is a snapshot under concurrency
`Overlay.stats` reads reference counts to split owned from shared memory. If
other branches are forked or released concurrently, the split may be stale by
the time it is returned.

## L12. `get` / iterator slices are not lifetime-checked
Slices returned by `get` and by the iterator are valid until the next mutating
operation on the same overlay (a page can be freed by `truncate` or replaced
by a write). Unlike `MutPage`, nothing checks this in Debug builds.

## L13. Single-owner `Overlay` and `Snapshot` rules are not enforced
An `Overlay` must be used by one thread at a time, `fork` included: in-place
writes rely on `refs == 1` meaning nobody else can reach a node, and `fork`
updates the overlay's Debug guard state. To fork one branch from many threads,
`freeze` it into a `Snapshot`, whose `fork`/`get`/`bounds`/`overlay` may run
concurrently from any thread. `Snapshot.deinit` must not race with the
snapshot's own methods; forks may outlive it. Nothing checks these rules (no
owner-thread id); a violation is a data race that TSan can catch in tests.
`Snapshot.overlay()` returns `*const Overlay` for read-only use (`diff`,
`iterate`, `verify`); casting away `const` to mutate it is undefined behavior.

## L14. Freed memory is poisoned in safety builds
With `std.debug.runtime_safety` on, every freed node and page (header and
buffer) is overwritten with `0xDD` words before `free`, except the word holding
its reference count. This makes use-after-free reads visible and gives TSan an
access to check the release ordering against (L2). Cost: one pass over the
memory per free, Debug/ReleaseSafe only; ReleaseFast does nothing.

## Log
* 2026-12-02, step 2 (page table module and tests 1-4): L1-L12 added.
* 2026-12-02, step 3 (threads and allocation tests): L2 changed (TSan works
  with gaps, mitigated); L13 (single-owner rules, `Snapshot`) and L14 (freed
  memory poisoned in safety builds) added.
