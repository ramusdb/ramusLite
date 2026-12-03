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
8 GiB, APFS. Page table commits: `0ddd507`, `9c981c7`, `7acd53e`, `0420133`,
`23ef9b2`. VFS phase:
- step 0 (review only, no commit): API check, picks, flags, layout agreed.
- step 1 `3a8a0c7`: SQLite 3.54.1 amalgamation pinned in `build.zig.zon`
  (zip SHA3-256 `92281c86...df28e30`, checked; unpacked into gitignored
  `zig-pkg/`); `addSqlite` compiles `sqlite3.c` + `src/os.c` per module and
  binds with `addTranslateC` (import `sqlite_c`); "ramus" VFS registered via
  `SQLITE_EXTRA_INIT`, never default; test 1 (`smoke.zig`, strict C99
  `tests/c_api_test.c` against `libramus.a`).
- step 2 `3666323`: read path. `src/ramus.zig` (Zig API: `Db.open` with
  header/WAL/side-file checks, base identity re-checked at every connection
  open; ref-counted `Snapshot`; `Branch` with one read-write connection;
  per-thread `lastMessage`), `src/registry.zig` (names `/ramus/<db>/b|s<id>`,
  one pthread mutex), `src/vfs.zig` (`readView`: `.page` memcpy, `.base`
  pread, `.zero`, `.eof` -> SHORT_READ; iocaps as `unix`), `src/os.c`.
  Tests 2 and 7; read microbenchmark `bench/vfs_read_bench.zig`.
- step 3 (this commit, see `git log`): write path. `xWrite` (whole aligned
  pages only, else IOERR_WRITE) -> `overlay.put`; `xTruncate` -> `truncate`;
  `xSync` no-op; locks recorded, no-ops. `SQLITE_FCNTL_PRAGMA` on a branch
  refuses journal_mode != MEMORY, locking_mode != EXCLUSIVE and page_size !=
  the base's ("ramus: ..." error; L4). `Branch.snapshot` (BUSY in a write
  transaction, via `sqlite3_txn_state`), `Snapshot.flatten` (temp file, fsync,
  rename, dir fsync; refuses the base; L23). C API adds `ramus_flatten` and
  (early, needed to flatten a branch from C) `ramus_branch_snapshot`. Tests:
  `src/vfs_tests/differential_test.zig` (test 3 + test 6 + pragma test),
  generator `sqlgen.zig`, minimizer `minimize.zig` (ddmin); fixtures take an
  auto_vacuum mode. Scope and gaps: L22. Mutation check done: ignoring
  `xTruncate` or dropping some overwrites fails test 3 and minimizes to one
  statement. Also: TSan suppression tried and dropped (L21), `ramus_errmsg`
  lifetime documented, `bench/linux/{setup.sh,README.md}` prepared (not run).

Build steps (all verified passing at step 3):
- `zig build test`: 38 Zig tests (+1 skipped: the >1 GiB base) + the C API
  test, ~50 s Debug (test 3: 15 seeds x 400 statements, ~26 s). A passing run
  prints SQLite's version and compile options; the build runner labels that
  stderr with "failed command" although the step succeeds.
- `zig build test-long`: model test 40 x 2500, SQL test 60 x 2000, full-size
  thread tests and a 1.15 GB base (generated once into
  `.zig-cache/ramus-fixtures/`, ~3 min the first time). ~18 min in Debug
  (39/39 at step 3), mostly test 3; its 64 KiB-page seeds are the slowest.
- `zig build test-tsan`: `threads:` tests under TSan (Debug, libc malloc,
  `sqlite3.c` instrumented without `SQLITE_DEBUG`, L21); ~5 min.
- SQL test options: `-Dsql-seed=N` (one seed), `-Dsql-seeds`, `-Dsql-ops`.
- `zig build lib`: `zig-out/lib/libramus.a` + `zig-out/include/{ramus,sqlite3}.h`.
- `zig build install`: also `zig-out/bin/{pagetable_bench,vfs_read_bench}`.

## Design decisions (agreed with the user)
Page table: see `docs/pagetable.md` (64-way radix tree, OOM-atomic,
single-owner `Overlay`, sharing only via `Snapshot`; `truncate` also grows).
VFS (step 0 review, 2026-12-03):
- SQLite flags: `THREADSAFE=2`, `ENABLE_DBSTAT_VTAB`, `DEFAULT_MEMSTATUS=0`,
  `DQS=0`, `OMIT_SHARED_CACHE`, `EXTRA_INIT=ramus_extra_init`; `SQLITE_DEBUG`
  only in Debug test builds. Memory status is turned on with
  `sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1)` only in benchmark memory runs,
  for all methods alike. UBSan (Zig Debug default for C): report, never disable.
- `ramus_snapshot` is ref-counted (connections and ATTACHes hold one; the
  tree is freed with the last). Its name is `file:/ramus/...?vfs=ramus&mode=ro`.
- Allocator: libc malloc (same as SQLite) by default for all handles and
  overlays; overlay pages/nodes go through the atomic `Counting`
  (`Db.stats().overlay_bytes`). Tests inject `std.testing.allocator`.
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

Known limitations: `LIMITATIONS.md` L1-L23 (VFS so far: L18 data size, L19 base
never written, L20 base requirements, L21 no SQLITE_DEBUG under TSan, L22
differential test scope, L23 flatten cost).

## Benchmark summary (page table only, step 4, macOS arm64; L3)
Not end-to-end. Full tables: `docs/pagetable.md`. 262144 x 4 KiB pages:
fork 0.6-1.7 ns; memory per fork ~k x 4.1 KB; first put after fork 97-119 ns;
get 1.2-3.5 ns; concurrent `Snapshot.fork` 53-69 ns on 4-8 threads (L15,
accepted; revisit if the end-to-end profile shows fork). L16: keep 64-way,
remedy is flattening. L17: rerun per-write rows before quoting externally.

## Stop criteria and verdict rule (task prompt; rule fixed 2026-12-03, before any step-6 numbers)
Verdict table in the final report and here: criterion | measured | threshold |
PASS / FAIL / INCONCLUSIVE / NOT CHECKED | evidence. Thresholds never change
after numbers exist; a disagreement with a threshold is stated separately.
- S1 in-process (C `fork()` = lower bound for `os.fork()`, backup API,
  deserialize): ramus >= 3x better in memory per fork at N = 100 and 1000 (dbs
  >= median size), or in time to a ready fork. Threads/torch convenience:
  NOT CHECKED until the Python stage.
- S2 offshoot/reflink (proxy: clonefile on APFS): FAIL if clonefile is within
  2x of ramus on both fork latency and memory at N = 100/1000.
- S3 overlayfs / no cloning (ext4): ramus first-write cost vs full file copy;
  verdict needs Linux (NOT CHECKED on the Mac; plan in bench/linux/README.md).
- S4 Chronos query tax: ramus query time / stock SQLite, geometric mean over
  R, must be <= 1.10x ("partially checked": Chronos itself is not run).
  Baseline (user, 2026-12-03): stock `unix` VFS with locking_mode=EXCLUSIVE
  and mmap_size=0. Stock default locking and mmap_size = file size are
  reported next to it as references only.
- Measurement and verdict rule for S4 (user, 2026-12-03): variants
  interleaved (ABAB...), >= 21 runs per variant, 95% bootstrap confidence
  interval of the geometric-mean ratio. PASS if the upper bound <= 1.10; FAIL
  if the lower bound > 1.10; otherwise INCONCLUSIVE. The same reporting (point
  estimate + 95% CI) applies to the other ratio-based criteria (S1 3x, S2 2x),
  each judged against its own threshold the same way.
- Step-6 report wording: "no query overhead" holds against stock SQLite
  without mmap; give the mmap ratio next to it.
- xFetch: decide in step 6 on R; not started. If proposed, its design must pin
  overlay pages (refcount) between xFetch and xUnfetch, since a write after a
  fork replaces the page.

## Read microbenchmark (VFS step 2; end-to-end SQLite reads, not step 6)
Files and method: `bench/results/vfs/`, `bench/results/README.md` (tiny and
default cache, 4 runs, BIRD copies in `bench/data/`). `ramus_empty` vs
`unix_excl` (both pread, exclusive locking): lookups 0.85-1.09x, scans
0.92-1.13x (noise). `unix_mmap` is 2.2-3x faster on point lookups (xFetch
candidate, decide in step 6). `ramus_loaded` (overlay memcpy) 1.6-1.9x faster
than pread on lookups. `unix_normal` 3-4.5x slower on lookups (hence the S4
baseline uses exclusive locking).

## Next
Step 4 (agreed order; review stop after it): forks (`ramus_branch_fork`), the
rest of the C API, the fork-between-transactions guard decision (above),
`ramus_diff` / `ramus_diff_tables`, tests 4, 5, 9, 11. No review stop after
step 3 (per the task prompt).
Linux stage (agreed): after step 6, not before. Machine, rules and commands:
`bench/linux/README.md`, setup `bench/linux/setup.sh` (prepared, not run).
Follow-ups elsewhere: Linux re-run of benchmarks and TSan (L2, L3).
