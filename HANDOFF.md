# Handoff

Snapshot for a fresh session. Read `CLAUDE.md` first, then this, then verify
against the repository (`git log`, files).

## Goal
A SQLite VFS in Zig (C ABI) giving instant forks of one database inside one
process (RL / eval environments: one base DB of tens of MB to GB, forked
hundreds to thousands of times, ~10% of forks write). Architecture (agreed,
do not revisit without reason): read-only shared base file (`pread`); each
branch is an overlay = persistent tree of modified pages; fork = retain the
root (O(1)); write = path copy; atomic refcounts; one writer per branch;
`journal_mode=MEMORY`, `locking_mode=EXCLUSIVE`, VFS locks are no-ops; forks
only between write transactions; merge not needed, diff needed.

## Phases
- Page table (steps 1-5): done, `23ef9b2`. Reference: `docs/pagetable.md`.
- VFS (current; task prompt given 2026-12-03, steps 0-7 with review stops after
  0, 2, 4, 6, 7): SQLite build, VFS, C API `include/ramus.h`, tests 1-11
  against stock SQLite, end-to-end benchmark on macOS, stop-criteria verdict
  S1-S4. Out of scope: Python, xFetch/mmap, WAL/shm, multi-process, delta
  export, row-level diff API, BATCH_ATOMIC_WRITE, running Linux-only cases.

## Current state (verified 2026-12-03)
Zig 0.17.1 (pinned exactly: `build.zig` rejects any other version; source of
truth is `minimum_zig_version` in `build.zig.zon`), macOS 26 / Apple A18 Pro,
8 GiB, APFS. Commits, page table phase: `0ddd507` (overlay + model tests),
`9c981c7` (Zig pin), `7acd53e` (`Snapshot`, threads/TSan), `0420133`
(benchmark, `bench/results/`), `23ef9b2` (`docs/pagetable.md`).
VFS phase:
- step 0 (review only, no commit): API check, picks, flags, layout agreed.
- step 1 (commit pending at time of writing): SQLite 3.54.1 amalgamation pinned in
  `build.zig.zon` (URL + Zig hash; zip SHA3-256 `92281c86...df28e30`, checked),
  unpacked by Zig into `zig-pkg/` (gitignored); `build.zig` `addSqlite` compiles
  `sqlite3.c` into every module that needs it (same optimize/sanitizer as the
  module) and generates bindings with `addTranslateC` (import `sqlite_c`);
  `src/vfs.zig`: "ramus" VFS registered via `SQLITE_EXTRA_INIT`, not default,
  delegates everything to `unix` for now; `src/ramus.zig` (return codes),
  `src/c_api.zig` (`ramus_errstr`), `include/ramus.h` (full API declared, only
  `ramus_errstr` implemented); test 1 in `src/vfs_tests/smoke.zig` and
  `tests/c_api_test.c` (strict C99, links `libramus.a`).

Build steps (all verified passing at step 1):
- `zig build test`: 21 Zig tests + the C API test, ~7 s Debug (first build
  compiles `sqlite3.c`, ~30 s). Prints SQLite version and compile options.
- `zig build test-long`: model test 40 x 2500, threads test at full size (~3 min).
- `zig build test-tsan`: `threads:` tests under TSan, always Debug, libc malloc;
  `sqlite3.c` is instrumented too (checked: `__tsan_read4` in `sqlite3_initialize`).
  Gaps and workarounds: L2.
- `zig build lib`: `zig-out/lib/libramus.a` + `zig-out/include/{ramus,sqlite3}.h`.
- `zig build bench`: page table benchmark (see `bench/results/README.md`).

## Design decisions (agreed with the user)
Page table (full list: `docs/pagetable.md`): 64-way radix tree, top-down
`refs == 1` ownership, `page_count` + `base_limit` bounds, OOM-atomic
mutations, single-owner `Overlay`, cross-thread sharing only via `Snapshot`
(L13), freed memory poisoned in safety builds (L14). `truncate` also grows
(holes read as zero), so `xTruncate` needs no module change.
VFS (step 0 review, 2026-12-03):
- SQLite flags: `THREADSAFE=2`, `ENABLE_DBSTAT_VTAB`, `DEFAULT_MEMSTATUS=0`,
  `DQS=0`, `OMIT_SHARED_CACHE`, `EXTRA_INIT=ramus_extra_init`; `SQLITE_DEBUG`
  only in Debug test builds. Memory status is turned on with
  `sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1)` only in benchmark memory runs,
  for all methods alike. UBSan (Zig Debug default for C): report, never disable.
- `ramus_snapshot` is reference-counted: connections and ATTACHes hold their
  own reference; the page table `Snapshot` is deinit'ed with the last one.
- `ramus_snapshot_name` returns `file:/ramus/...?vfs=ramus&mode=ro` (attaching
  connection needs `SQLITE_OPEN_URI`).
- Overlay allocator: libc malloc (same as SQLite) under the atomic `Counting`.
- Mid-transaction fork guard: the RAMUS_BUSY check is `sqlite3_txn_state`. A
  dirty flag is only a Debug diagnostic unless tests show a case txn_state
  misses; decide in step 4. Source facts (3.54.1): `COMMIT_PHASETWO` is sent
  only on commit; a rollback after a cache spill rewrites pages via `xWrite`
  in `pager_playback`, then calls `sqlite3PagerSync` (`SQLITE_FCNTL_SYNC`).
- Benchmark data: BIRD dev set at `bird_data/dev_20240627/` (gitignored); picks
  superhero, formula_1, codebase_community, european_football_2 (L18). A copy of
  `card_games` (WAL format) is the "reject a WAL base" fixture. Caps: memory 4
  GiB, keep >= 20 GB disk free, 10 min per cell; `fork()` method DNF if
  `kern.maxprocperuid` (1333) stops it; report system-wide memory delta next to
  `phys_footprint`; record compressions/swapouts before and after every memory
  run and flag runs where they changed (not compared across methods).

## Benchmark summary (page table only, step 4, macOS arm64; L3)
Not end-to-end. Full tables: `docs/pagetable.md`. 262144 x 4 KiB pages:
fork 0.6-1.7 ns; memory per fork ~k x 4.1 KB; first put after fork 97-119 ns;
get 1.2-3.5 ns; concurrent `Snapshot.fork` 53-69 ns on 4-8 threads (L15,
accepted; revisit if the end-to-end profile shows fork). L16: keep 64-way,
remedy is flattening. L17: rerun per-write rows before quoting externally.

## Next
VFS step 2 (agreed in the task prompt): db open with all header checks,
empty-overlay branch, `xRead`/`xFileSize`/partial reads (incl.
`DIRECT_OVERFLOW_READ`, on by default), snapshot connections, tests 2 and 7,
read microbenchmark; then stop and show the read-overhead numbers.
Follow-ups elsewhere: Linux re-run of benchmarks and TSan (L2, L3).
