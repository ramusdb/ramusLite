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
  (SHA3-256 checked, unpacked into gitignored `zig-pkg/`), bound with
  `addTranslateC`; "ramus" VFS registered via `SQLITE_EXTRA_INIT`, never
  default; test 1 (`smoke.zig`, strict C99 `tests/c_api_test.c`).
- step 2 `3666323`: read path. `src/ramus.zig` (Zig API, base identity
  re-checked at every connection open), `src/registry.zig` (names
  `/ramus/<db>/b|s<id>`), `src/vfs.zig` (`readView`), `src/os.c`. Tests 2, 7;
  `bench/vfs_read_bench.zig`.
- step 3 `95561fe`: write path (whole aligned pages only), pragma refusals on
  branches (L4), `Branch.snapshot`, `Snapshot.flatten` (L23). Tests 3 and 6:
  `differential_test.zig` with `sqlgen.zig` and the ddmin `minimize.zig`
  (scope L22; mutation-checked).
- step 4 STEP4_COMMIT: forks, full C API, diff, per-branch memory limit;
  tests 4, 5, 9, 11. Details in "Step 4". Review stop: API review pending.

## Step 4 (2026-12-03)
- C API complete: `ramus_branch_fork`, `ramus_branch_set_limit`,
  `ramus_branch_stats` (struct `ramus_branch_usage`), `ramus_diff`,
  `ramus_diff_tables`; `ramus_snapshot_branch` / `_fork` take
  `const ramus_branch_options *` (NULL = defaults); `ramus_stats` adds
  `branch_owned_bytes`, `poisoned_branches`; `RAMUS_CORRUPT = 6`.
- Fork guard: `sqlite3_txn_state` only (evidence for docs/vfs.md, step 7:
  1,850/1,850 sampled non-WRITE points byte-identical to the oracle's file; a
  PHASETWO dirty flag stayed set after 235/609 ROLLBACKs, 30 x 1000).
- Debug-only owner-thread check (L28).
- Memory limit (`Branch.vfsWrite`): only new pages count (`Overlay.owns`,
  approved); thread-local allocation estimate, exact re-measure before
  refusing; refusal = SQLITE_FULL, opens a rollback window ended by
  `FCNTL_SYNC` (sent in every `synchronous` mode), xSync, `COMMIT_PHASETWO`
  or xClose; inside it an unchanged rewrite of an unowned page is a no-op; a
  failing write inside it poisons the branch (RAMUS_CORRUPT; OOM coverage in
  step 5). Scope/overshoot L24, poisoned L25, SQLite facts L29.
- Diff (`src/diff.zig`): `pages` = exactly the bytes-differ pages of the
  flattened files; `tables` = dbstat on both sides + freelist + ptrmap;
  header-only page-1 changes are "other" (L27).
- Tests: `fork_test.zig` (test 4 + 11: random trees, an oracle per branch,
  files compared freelist-aware, L30; depth-100 chain; isolation; Busy;
  ROLLBACK page count; db on `testing.allocator`), `diff_test.zig` (test 5),
  `limit_test.zig` (differential under random limits, all `synchronous`
  modes, targeted cases, owner check); test 9 = read/pragma/busy tests + new
  Busy cases. `Env.deinit` asserts zero overlay bytes.
- Results: `bench/results/vfs/diff-Darwin-arm64.{txt,json}`: on
  european_football_2 (598 MB) `ramus_diff` 0.06 ms, `ramus_diff_tables`
  316 ms, about two dbstat scans (L27). Interior-page walker proposed, not
  built. Limit differential (test-long, 40 x 1500): 1,557 refusals, 3 ROLLBACK
  TO escalations, 121 refused COMMITs, 5 RELEASE quirks; max overshoot 23,872 B.
- test-long found L30 (free pages differ after a rolled-back spill; two
  plain unix connections differ the same way): 2 of 447 branches, rest exact.

Build steps (numbers at step 4):
- `zig build test`: 58 Zig tests (+1 skipped: the >1 GiB base) + the C API
  test, ~1m45s Debug. A passing run's stderr is labelled "failed command" by
  the build runner although the step succeeds (check the exit status).
- `zig build test-long`: model 40 x 2500, SQL 60 x 2000 (parallel seeds), fork
  trees 20 x 3000, limit 40 x 1500, 1.15 GB base (generated once into
  `.zig-cache/ramus-fixtures/`). 26 min Debug (step 4: all pass).
- `zig build test-tsan`: `threads:` tests under TSan (L21); ~3 min.
- `zig build test-soak`: SQL 150 x 3000. Options: `-Dtest-filter=TEXT`,
  `-Dsql-seed=N` (also fork trees), `-Dsql-seeds`, `-Dsql-ops`.
- `zig build lib` / `install`: `libramus.a`, headers,
  `zig-out/bin/{pagetable_bench,vfs_read_bench,diff_bench}`.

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
- Step 4 (user, 2026-12-03): fork guard `sqlite3_txn_state` only; memory
  limit per branch with `owns()`, content compare only on the refusal path,
  exact re-measure, poisoned -> RAMUS_CORRUPT, limit tests compare logical
  state.
- Benchmark data: BIRD dev set `bird_data/dev_20240627/` (gitignored):
  superhero, formula_1, codebase_community, european_football_2 (L18);
  `card_games` copy (WAL) = "reject a WAL base" fixture. Caps: 4 GiB memory,
  >= 20 GB disk free, 10 min per cell; `fork()` DNF at `kern.maxprocperuid`;
  system-wide memory delta next to `phys_footprint`; flag runs where
  compressions/swapouts changed.

Known limitations: `LIMITATIONS.md` L1-L30 (VFS: L18-L23 data, base, TSan,
test scope, flatten; step 4: L24 limit scope, L25 poisoned branch, L26 WAL
idea, L27 diff_tables cost, L28 owner check, L29 SQLITE_FULL, L30 freelist
leftovers).

## Earlier benchmarks
Page table (step 4, L3, L15-L17): `docs/pagetable.md`. Read microbenchmark
(VFS step 2): `bench/results/README.md`; ramus_empty vs unix_excl 0.85-1.13x
(noise), unix_mmap 2.2-3x faster on lookups (xFetch candidate, step 6),
unix_normal 3-4.5x slower (hence the S4 baseline uses exclusive locking).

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

## Next
Stop after step 4: API review by the user. Then step 5 (tests 8 and 10:
multithreading under TSan, OOM with a failing allocator, including an
allocation failing during the journal replay -> poisoned branch).
Linux stage (agreed): after step 6, not before. Machine, rules and commands:
`bench/linux/README.md`, setup `bench/linux/setup.sh` (prepared, not run).
Follow-ups elsewhere: Linux re-run of benchmarks and TSan (L2, L3).
