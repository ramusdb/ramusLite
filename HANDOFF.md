# Handoff

Snapshot for a fresh session. Read `CLAUDE.md` first, then this, then verify
against the repository (`git log`, files).

## Goal
A SQLite VFS in Zig (C ABI) giving instant forks of one database inside one
process (RL / eval environments: one base DB of tens of MB to GB, forked
hundreds to thousands of times, ~10% of forks write). Architecture (agreed,
do not revisit without reason): read-only shared base file; each branch is an
overlay = persistent tree of modified pages; fork = retain the root (O(1));
write = path copy; atomic refcounts; one writer per branch; merge not needed,
diff needed. Transaction atomicity comes from `journal_mode=MEMORY` in the
VFS (next task, not started).

## Current state (verified 2026-12-02)
Zig 0.17.1 (pinned exactly: `build.zig` rejects any other version; source of
truth is `minimum_zig_version` in `build.zig.zon`), macOS 26 / Apple A18 Pro. Commits:
- `0ddd507` step 2: `src/pagetable.zig` (the overlay) + `src/pagetable_test.zig`
  (tests 1-4) + `src/counting_allocator.zig`, `build.zig`.

`zig build test` passes (14 tests, ~45 s Debug). Also passed:
`-Doptimize=ReleaseSafe -Dseeds=300 -Dops=3000`, and `zig build test --fuzz=20K`.
Four injected bugs (no COW, forgotten `base_limit`, page leak, truncate
dropping a child) were each caught by the suite.

## Design decisions (agreed with the user)
- Radix tree, 64-way (`bitmap: u64` + dense children), dynamic height via root
  `shift`; key `idx = pgno - 1`. Pages: `{refs, data}` header + separate
  buffer aligned to `min(page_size, 4096)`.
- Ownership: top-down `refs == 1` chain (no creation tags), as RamusDB's
  `setConsuming`. Uniqueness check `load(.acquire)`; release = `fetchSub(.release)`
  + `load(.acquire)` at zero (Zig 0.17 has no `@fence`).
- Bounds: `page_count` + `base_limit`; `get` returns `.page/.base/.zero/.eof`;
  `init(allocator, page_size, base_pages)`.
- `diff` reports pages held by at least one overlay whose views differ (memcmp
  when pointers differ), skips shared subtrees, returns both bounds.
- Canonical form (no empty nodes, minimal height, no page beyond `page_count`)
  is an invariant checked by `pagetable.verify`.
- `fork` takes `*Overlay`; `getMut` returns `MutPage` (`created`, `prior`,
  Debug generation check `checkMut`, fork-time checksum of the last borrowed page).
- Every mutation: read-only walk, all allocations, infallible apply (OOM-atomic).

See `LIMITATIONS.md` (L1-L12) for known limitations.

## Agreed next steps (from the task)
3. Multithreaded test (N threads fork a shared base and write their own
   branches; isolation at the end; run under TSan if available, L2) and an
   allocation-counting test (second write to the same page allocates nothing).
4. Benchmark exe (ReleaseFast, fast allocator printed with results; 262144
   pages; fork, first/repeat write, get hit/miss, memory per fork after k
   writes, diff; `AutoHashMap` full-copy comparison; print zig version/CPU/OS).
5. `docs/pagetable.md`: node structure, ownership/COW rules, memory ordering,
   benchmark numbers.
Then: the VFS itself (separate task).
