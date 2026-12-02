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

## Current state (verified 2026-12-03)
Zig 0.17.1 (pinned exactly: `build.zig` rejects any other version; source of
truth is `minimum_zig_version` in `build.zig.zon`), macOS 26 / Apple A18 Pro. Commits:
- `0ddd507` step 2: `src/pagetable.zig` (the overlay) + `src/pagetable_test.zig`
  (tests 1-4) + `src/counting_allocator.zig`, `build.zig`.
- `9c981c7` Zig version pin.
- `7acd53e` step 3: `Snapshot`, threads test (5), allocation test (6),
  fast/long/TSan test steps, freed-memory poisoning.
- `0420133` step 4: benchmark `bench/pagetable_bench.zig`, results in
  `bench/results/` (JSON + log per allocator); test root moved to `src/tests.zig`
  so that importing `pagetable.zig` does not pull in the tests.
- step 5 (see `git log`): `docs/pagetable.md`, the module's reference
  documentation (structure, COW, threading, memory ordering, OOM, benchmark
  summary). The page table phase (steps 1-5) is complete.

Build steps (all verified passing):
- `zig build test`: fast suite, 17 tests, ~5-7 s run in Debug (model test 4 seeds x 300 ops).
- `zig build test-long`: model test 40 x 2500, threads test at full size (~3 min Debug).
- `zig build test-tsan`: `threads:` tests under ThreadSanitizer, always Debug,
  libc malloc, 20 rounds, ~7 s. Gaps and workarounds: `LIMITATIONS.md` L2.
- `zig build test --fuzz=20K` works (step 2).
- `zig build bench` (ReleaseFast, c_allocator then smp_allocator), or run
  `zig-out/bin/pagetable_bench --allocator c|smp --out bench/results` for a
  clean log; see `bench/results/README.md`.
Injected bugs caught: step 2's four (no COW, forgotten `base_limit`, page leak,
truncate dropping a child); step 3's three under TSan (non-atomic increment in
`Snapshot.fork`; relaxed last drop; relaxed uniqueness check).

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
- Threads (step 3, user's request): an `Overlay` is single-owner (one thread at
  a time, `fork` included). Cross-thread sharing goes through
  `Overlay.freeze() -> Snapshot` (retains the root; the overlay stays usable).
  `Snapshot.fork` (one atomic increment), `get`, `bounds`, `overlay` are
  thread-safe; `Snapshot.deinit` must not race with the snapshot's own methods;
  forks outlive it. Not enforced at runtime (L13).
- Safety builds poison freed nodes/pages (L14), which is also what lets TSan
  on macOS see release-ordering bugs (L2).

See `LIMITATIONS.md` (L1-L17) for known limitations.

## Benchmark summary (step 4, macOS arm64; Linux re-run pending, L3)
Page-table microbenchmarks only, not end-to-end fork cost (VFS + SQLite
connection setup come on top). Full tables: `docs/pagetable.md`.
Database 262144 x 4 KiB pages. Medians, c_allocator / smp_allocator similar.
- fork: 1.7 ns (tree root) / 0.6 ns (empty overlay); 1000 forks ~1.8 us.
- memory per fork, realistic (empty overlay, base in file): k x 4112 B plus
  nodes 0.2-1.7% (k=1: 4.2 KB, k=1000: 4.12-4.14 MB). Worst case (overlay holds
  all pages, uniform writes): +12-38% node bytes (L16).
- first put after fork 97-119 ns (empty) / ~500 ns (loaded); repeated put
  82-97 ns; get 1.2-3.5 ns; diff of a k=1000 fork 2-6 us (empty) / 4-100 us (loaded).
- Concurrent `Snapshot.fork`: 2 ns/fork on 1 thread, 53-69 ns on 4-8 threads;
  100k forks take longer in total on 4-8 threads than on 1 (L15).
- Baselines: AutoHashMap clone of 262144 entries 2.2-2.4 ms and 6.8 MB;
  memcpy of 1 GiB 44 ms (fresh target 43 / 67 ms).
Decisions on the numbers (user, 2026-12-03):
- L15 accepted as is (no `forkMany`, no per-thread roots); revisit only if the
  end-to-end VFS benchmark shows fork in the profile.
- L16: keep 64-way nodes; the remedy for a branch that rewrote most of the
  database is flattening (export the branch into a new base file, a planned
  feature), not a smaller fan-out.
- L17: rerun the "k distinct puts into a fresh fork" rows with more samples
  before quoting them externally.

## Next
No task agreed yet. The user said the next task (the VFS) will come as a
separate prompt. Known follow-ups recorded elsewhere: Linux re-run of the
benchmark and TSan (L2, L3), flattening (L16).
