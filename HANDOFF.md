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
- step 1 `3a8a0c7`: SQLite 3.54.1 amalgamation pinned in `build.zig.zon`
  (URL + Zig hash; zip SHA3-256 `92281c86...df28e30`, checked), unpacked into
  `zig-pkg/` (gitignored); `build.zig` `addSqlite` compiles `sqlite3.c` and
  `src/os.c` into every module that needs them (same optimize/sanitizer) and
  generates bindings with `addTranslateC` (import `sqlite_c`); "ramus" VFS
  registered via `SQLITE_EXTRA_INIT`, not default; test 1 (`smoke.zig`,
  `tests/c_api_test.c`, strict C99 against `libramus.a`).
- step 2 (commit pending at time of writing): read path.
  `src/ramus.zig` (Zig API: `Db.open` with header/WAL/side-file checks and
  identity check at every connection open; ref-counted `Snapshot`; `Branch`
  with one read-write connection and the three pragmas; per-thread error
  message `lastMessage`), `src/registry.zig` (names `/ramus/<db>/b|s<id>` ->
  objects, one pthread mutex), `src/vfs.zig` (`xOpen` from the registry, rest
  delegated to `unix`; `readView` = any offset/length, `.page` memcpy, `.base`
  pread of exactly the bytes asked, `.zero`, `.eof` -> zero fill +
  SHORT_READ; iocaps as `unix`: POWERSAFE_OVERWRITE|SUBPAGE_READ, snapshots +
  IMMUTABLE; branch `xWrite`/`xTruncate` fail until step 3), `src/os.c` (open,
  fstat, pread, exists: portable, since Zig 0.17 std lacks a portable fstat
  with device id). C API: db open/close/snapshot/stats, snapshot
  branch/release/open/name, branch open/close, plus `ramus_errmsg` (new).
  Tests 2 and 7 (`src/vfs_tests/read_test.zig`, `snapshot_test.zig`), C test
  extended. Read microbenchmark `bench/vfs_read_bench.zig`, results in
  `bench/results/vfs/` (see README there).

Build steps (all verified passing at step 2):
- `zig build test`: 30 Zig tests (+1 skipped: the >1 GiB base) + the C API
  test, ~25 s Debug incl. fixtures. Prints SQLite version and compile options.
- `zig build test-long`: also model test 40 x 2500, full-size thread tests and
  a 1.15 GB base (lock-byte page) generated once into
  `.zig-cache/ramus-fixtures/` (generation ~3 min the first time); ~7 min
  total in Debug (measured while test-tsan ran alongside).
- `zig build test-tsan`: `threads:` tests (page table + snapshot readers and
  registry churn) under TSan, Debug, libc malloc; `sqlite3.c` instrumented,
  compiled without `SQLITE_DEBUG` (L21). ~5 min incl. the TSan compile of
  SQLite (measured alongside test-long).
- `zig build lib`: `zig-out/lib/libramus.a` + `zig-out/include/{ramus,sqlite3}.h`.
- `zig build install`: also `zig-out/bin/{pagetable_bench,vfs_read_bench}`.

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
- Allocator: libc malloc (same as SQLite) by default for all handles and
  overlays; overlay pages/nodes go through the atomic `Counting`
  (`Db.stats().overlay_bytes`). Tests inject `std.testing.allocator`.
- `SQLITE_DEBUG` in `test`/`test-long` only, not under TSan (L21).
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

Known limitations: `LIMITATIONS.md` L1-L21 (VFS so far: L18 data size, L19 base
never written, L20 base requirements, L21 no SQLITE_DEBUG under TSan).

## Benchmark summary (page table only, step 4, macOS arm64; L3)
Not end-to-end. Full tables: `docs/pagetable.md`. 262144 x 4 KiB pages:
fork 0.6-1.7 ns; memory per fork ~k x 4.1 KB; first put after fork 97-119 ns;
get 1.2-3.5 ns; concurrent `Snapshot.fork` 53-69 ns on 4-8 threads (L15,
accepted; revisit if the end-to-end profile shows fork). L16: keep 64-way,
remedy is flattening. L17: rerun per-write rows before quoting externally.

## Read microbenchmark (VFS step 2; end-to-end SQLite reads, not step 6)
Files and method: `bench/results/vfs/`, `bench/results/README.md`. Tiny cache
(10 pages) and default cache, 4 runs total, BIRD copies in `bench/data/`.
- `ramus_empty` vs `unix_excl` (both pread, exclusive locking): lookups
  0.85-1.09x, scans 0.92-1.13x (mostly 0.99-1.07x); per-xRead difference on
  the large databases -60..+80 ns, i.e. within run-to-run noise.
- `unix_mmap` beats both: point lookups 2.2-3x faster, scans 1.04-1.9x
  (largest on codebase_community, 4 KiB pages). Above the 10-15% rule of the
  task prompt, so xFetch is a candidate next step; decision with the R
  workload in step 6.
- `ramus_loaded` (pages in the overlay, memcpy) is 1.6-1.9x faster than pread
  on lookups.
- `unix_normal` (stock locking) is 3-4.5x slower on lookups (change-counter
  check per statement); open question for the user: S4 baseline locking mode.

## Next
Step 2 review stop (agreed): show the read-overhead numbers and wait. Then
step 3 (write path, pragma enforcement, flatten, tests 3 and 6).
Open for the user: S4 baseline locking mode; access to the user's Linux VM
(4 CPU, 16 GB) for L2/L3 runs.
Follow-ups elsewhere: Linux re-run of benchmarks and TSan (L2, L3).
