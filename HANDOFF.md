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
  S1-S4. Out of scope: Python, xFetch/mmap, WAL/shm, multi-process
  sharing of branches (only the step-5 addendum: processes on one base, fork
  child refusal), delta export, row-level diff, running Linux-only cases.

## Current state (verified 2026-12-06)
Zig 0.17.1 (pinned: `build.zig` rejects others; source `build.zig.zon`),
macOS 26 / Apple A18 Pro, 8 GiB, APFS. Page table: `0ddd507`..`23ef9b2`. VFS:
- step 0 (review only): API, picks, flags, layout agreed.
- step 1 `3a8a0c7`: SQLite 3.54.1 amalgamation pinned in `build.zig.zon`
  (SHA3-256, unpacked into gitignored `zig-pkg/`), "ramus" VFS registered via
  `SQLITE_EXTRA_INIT`, never default; test 1 (`tests/c_api_test.c`, C99).
- step 2 `3666323`: read path (`src/ramus.zig`, `registry.zig`, `vfs.zig`,
  `os.c`); tests 2, 7; `bench/vfs_read_bench.zig`.
- step 3 `95561fe`: write path, pragma refusals (L4), `Branch.snapshot`,
  `Snapshot.flatten` (L23); tests 3, 6 (`differential_test.zig`, `sqlgen.zig`,
  ddmin `minimize.zig`, scope L22).
- step 4 `a9a3a85`: forks, full C API (`RAMUS_CORRUPT = 6`), diff
  (`src/diff.zig`, L27; `bench/results/vfs/diff-Darwin-arm64.*`), per-branch
  memory limit (refusal = SQLITE_FULL + rollback window; poisoned branch;
  L24, L25, L29); fork guard `sqlite3_txn_state` only (evidence for
  docs/vfs.md: 1,850/1,850 sampled non-WRITE points byte-identical); Debug
  owner check (L28); tests 4, 5, 9, 11 (`fork_test.zig` with freelist-aware
  compare L30, `diff_test.zig`, `limit_test.zig`). The step-4 API review was
  approved by the user, before step 5.
- step 5 (this commit, `VFS step 5: ...`): tests 8 and 10 and the
  multi-process addendum. Details in "Step 5". Review stop: pending.

## Step 5 (2026-12-06)
- Processes: `Db.pid`; `Db.checkProcess` in every Zig/C entry point; the VFS
  refuses inherited connections (`inherited()` in `vfs.zig`); registry
  `pthread_atfork` (mutex held across fork; child gets new pid + nonce).
  Names `/ramus/<nonce:016x>/<db>/<b|s><id>`, nonce from `getentropy`
  (`ramus_os_random`). Guard cost not measurable (L31) -> implemented.
- API changes vs the approved step-4 API (in `ramus.h`): fork child ->
  RAMUS_MISUSE; `ramus_branch_set_limit` and `ramus_branch_stats` return
  RAMUS_CORRUPT on a poisoned branch (stats still fills `*out`); names carry
  the nonce; `ramus_db_close` may race with the last releases (L35); Zig
  `Branch.setLimit` returns `Error!void`; `Branch.fork` no longer changes the
  accounting when it fails.
- Tests: `thread_test.zig` (8), `oom_test.zig` (10), `process_test.zig`
  (posix_spawn helper `src/mp_helper.zig` x4, chmod 444, fork child 24
  checks, foreign names), `fault.zig`, `proc.c`. Guards mutation-checked.
- Findings: SQLite turns IOERR_NOMEM into SQLITE_NOMEM (L34); OOM in an
  ordinary ROLLBACK's replay never poisoned (needs no new page; 2164 armed,
  9 hit); poison only after a refusal (1 of 1596, pinned in `test`, L25);
  `PRAGMA auto_vacuum` survives a refusal via `nextAutovac` (L29).

Build steps (numbers at step 5):
- `zig build test`: 71 Zig tests (+1 skipped: the >1 GiB base) + the C API
  test, ~2 min Debug. A passing run's stderr is labelled "failed command" by
  the build runner although the step succeeds (check the exit status).
- `zig build test-long`: model 40 x 2500, SQL 60 x 2000 (parallel seeds), fork
  trees 20 x 3000, limit 40 x 1500, OOM full sweeps and 40 x 1500 poison
  seeds, threads x800, 1.15 GB base (generated once into
  `.zig-cache/ramus-fixtures/`). 37 min Debug (step 5: all pass).
- `zig build test-tsan`: page-table and VFS thread tests under TSan (L21),
  no suppressions; ~4 min.
- `zig build test-soak`: SQL 150 x 3000. Options: `-Dtest-filter=TEXT`,
  `-Dsql-seed=N` (also fork trees), `-Dsql-seeds`, `-Dsql-ops`.
- `zig build lib` / `install`: `libramus.a`, headers,
  `zig-out/bin/{pagetable_bench,vfs_read_bench,diff_bench}`. The tests also
  build `mp_helper` (not installed).

## Design decisions (agreed with the user)
Page table: see `docs/pagetable.md` (64-way radix tree, OOM-atomic,
single-owner `Overlay`, sharing only via `Snapshot`; `truncate` also grows).
VFS (step 0 review, 2026-12-03):
- SQLite flags: `THREADSAFE=2`, `ENABLE_DBSTAT_VTAB`, `DEFAULT_MEMSTATUS=0`,
  `DQS=0`, `OMIT_SHARED_CACHE`, `EXTRA_INIT`; `SQLITE_DEBUG` only in Debug
  tests; MEMSTATUS only in benchmark memory runs. UBSan: report, never disable.
- Snapshots ref-counted (connections and ATTACHes hold one). Allocator:
  libc malloc by default; overlay bytes via atomic `Counting`.
- Step 4 (user): fork guard `sqlite3_txn_state` only; limit per branch with
  `owns()`, exact re-measure, poisoned -> RAMUS_CORRUPT. API approved.
- Processes (step-5 prompt): nobody writes the base, `chmod 444`
  recommended, rename safe, in-place writes detected best-effort; fork child
  -> RAMUS_MISUSE; branches leave a process only via `ramus_flatten`.
- Benchmark data: BIRD dev set `bird_data/dev_20240627/` (gitignored):
  superhero, formula_1, codebase_community, european_football_2 (L18);
  `card_games` copy (WAL) = "reject a WAL base" fixture. Caps: 4 GiB memory,
  >= 20 GB disk free, 10 min per cell; `fork()` DNF at `kern.maxprocperuid`;
  system-wide memory delta next to `phys_footprint`; flag runs where
  compressions/swapouts changed.

Known limitations: `LIMITATIONS.md` L1-L35 (step 5: L31 fork child, L32
process-local names, L33 no transfer between processes, L34 NOMEM, L35).

## Earlier benchmarks
Page table: `docs/pagetable.md` (L3, L15-L17). Read microbenchmark (VFS step
2, `bench/results/README.md`): ramus_empty vs unix_excl 0.85-1.13x (noise),
unix_mmap 2.2-3x faster on lookups (xFetch candidate, step 6).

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
Stop after step 5: review by the user. Then step 6 (benchmark) under the
step-6 addendum of the step-5 session prompt: plan first, wait for OK;
S1-S4 fixed; A1-A3 (BIRD-RL training step, fork-per-step search, BIRD-CRITIC
overlay sizes) evidence only; A4 rules (xFetch if mmap > 15% faster; fast
diff_tables if p50 > 10% of a writing rollout); default `cache_size`; BIRD
train (Donor) Linux-only, never on the Mac; read BIRD-RL and CPython
`shutil.copyfile` first. Linux stage after step 6 (`bench/linux/README.md`,
`setup.sh` prepared, not run; re-run benchmarks and TSan there, L2, L3).
