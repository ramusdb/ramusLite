# Limitations register

Known limitations, workarounds and assumptions of ramusLite. Entries are never
deleted: a resolved entry is closed with a pointer to the fix. Ids are `L<n>`.

| Id | Area | Status |
|----|------|--------|
| L1 | Fuzzing on macOS | closed (works) |
| L2 | ThreadSanitizer on macOS arm64 | mitigated (works, with gaps; re-run on Linux) |
| L3 | Benchmark platform | open (macOS numbers taken; Linux re-run pending) |
| L4 | `page_size` changes | by design (refused by the VFS since VFS step 3) |
| L5 | `getMut` lifetime checks are Debug-only and partial | open |
| L6 | Panics in the model test are not shrunk | open |
| L7 | Capacity slack after in-place truncation | accepted |
| L8 | 32-bit reference counts | accepted |
| L9 | `diff` does not list pages held by neither overlay | by design (`ramus_diff` derives them, VFS step 4) |
| L10 | Two allocations per new page | closed (measured in step 4: minor) |
| L11 | `stats` is a snapshot under concurrency | accepted |
| L12 | `get` / iterator slices are not lifetime-checked | open |
| L13 | Single-owner `Overlay` and `Snapshot` rules are not enforced | open (branches: Debug owner-thread check since VFS step 4, L28) |
| L14 | Freed memory is poisoned in safety builds | accepted |
| L15 | Concurrent `Snapshot.fork` contends on the root reference count | open (accepted for now; revisit if VFS profile shows it) |
| L16 | 64-way path copies are costly for sparse writes into a loaded tree | open (keep 64-way; remedy is flattening) |
| L17 | Benchmark measurement caveats (timer, RSS, sample counts) | accepted |
| L18 | No BIRD database near 1 GB; end-to-end benchmark tops out at 598 MB | accepted |
| L19 | The base must not be written by anyone; changes are detected only at connection open | by design (`chmod 444` recommended; multi-process tested in VFS step 5) |
| L20 | Base files: non-empty rollback-mode databases only; side files checked only at open | by design |
| L21 | `test-tsan` compiles SQLite without `SQLITE_DEBUG` | accepted |
| L22 | Scope of the differential SQL test (test 3) | open |
| L23 | `ramus_flatten` writes the whole file; a crash leaves a temporary file | accepted (error paths remove it, tested in VFS step 4) |
| L24 | The memory limit bounds one branch, not the process; it can be passed by one rollback | by design (db-wide cap: idea) |
| L25 | A write failing during SQLite's rollback poisons the branch | accepted (OOM-tested in VFS step 5; reachable only after a memory-limit refusal) |
| L26 | WAL-format bases are rejected even without a `-wal` file | idea (not implemented) |
| L27 | `ramus_diff_tables` reads every page of both snapshots (dbstat) | accepted (cost measured) |
| L28 | The owner-thread check is Debug-only | accepted |
| L29 | SQLite's own behavior after SQLITE_FULL from the VFS | accepted (documented in ramus.h) |
| L30 | Byte comparison with an oracle file holds only up to freelist leftovers after a rolled-back spill | accepted (fork test compares freelist-aware) |
| L31 | Handles inherited across `fork()` are refused in the child; detection relies on `pthread_atfork` | by design |
| L32 | Snapshot names are valid only in the process that made them | by design |
| L33 | Branches and snapshots cannot move between processes | by design (`ramus_flatten` is the way out) |
| L34 | SQLite reports a VFS out-of-memory error as SQLITE_NOMEM | accepted (SQLite behavior) |
| L35 | `ramus_db_close` may race only with the release of the last handles | by design |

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
VFS step 5 (2026-12-06): `test-tsan` also runs the VFS thread tests (test 8:
8 writer branches, snapshot churn, ATTACH/DETACH, stats readers, the
close-versus-last-release race, per-thread `ramus_errmsg`) with SQLite
compiled under the sanitizer (no `SQLITE_DEBUG`, L21); no report and no
suppression was needed (~4 min).

## L3. Benchmark platform
Benchmark numbers (step 4) were taken on macOS 26 / Apple A18 Pro (arm64, 6
cores, 8 GiB, 16 KiB VM pages): `bench/results/pagetable-Darwin-arm64-*.json`.
Final numbers will be re-run on Linux x86_64 with the same binary options and
compared file to file; allocator behavior and atomics costs differ between the
two. The benchmark cross-compiles for `x86_64-linux-gnu` (checked, not run); its
Linux code paths (`/proc/cpuinfo`, `/proc/meminfo`, `/proc/self/statm`) are
untested.

## L4. `page_size` changes are not supported
An overlay's page size is fixed by `Overlay.init`. A database whose page size
changes (e.g. `PRAGMA page_size` followed by `VACUUM`, which rewrites the file
with a new page size) cannot be represented by an existing overlay or its forks.
The VFS must refuse such a change, or rebuild the branch from scratch.
Since VFS step 3 the VFS refuses it: `PRAGMA page_size=N` with N different
from the base's page size fails on a branch with "ramus: ..." (via
`SQLITE_FCNTL_PRAGMA`), so a following `VACUUM` keeps the page size (test
"pragmas: ..." in `src/vfs_tests/differential_test.zig`). The same check
refuses `journal_mode` other than MEMORY and `locking_mode` other than
EXCLUSIVE.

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

VFS step 4: `ramus_diff` (`src/diff.zig`) is that caller. It adds the ranges
where the bounds alone make the views differ (between the two `base_limit`s
up to the shorter `page_count`, and past the shorter `page_count`) and checks
every candidate by content, so it reports exactly the pages whose bytes differ
in the flattened files. Its cost includes those ranges: proportional to the
size difference after a truncation, not only to the pages held.

## L10. Two allocations per new page
A page is a small header (`refs`, data pointer) plus a separately allocated
buffer of exactly `page_size` bytes aligned to `min(page_size, 4096)`. One
combined allocation would cost an extra page with most allocators.
Closed (step 4): the first `put` into an empty fork (path of new nodes, page
header and buffer) costs 97-119 ns median against 82 ns for overwriting a page
in place, both dominated by the 4 KiB copy; the extra allocation is not worth
a change. Memory cost: 16 B header per page (0.4% at 4 KiB pages).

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

VFS step 4: a `ramus_branch` with an open connection records the thread that
opened it; in Debug builds every owner call and VFS call from another thread
aborts with a message naming both threads (L28). The page table itself still
has no check.

## L14. Freed memory is poisoned in safety builds
With `std.debug.runtime_safety` on, every freed node and page (header and
buffer) is overwritten with `0xDD` words before `free`, except the word holding
its reference count. This makes use-after-free reads visible and gives TSan an
access to check the release ordering against (L2). Cost: one pass over the
memory per free, Debug/ReleaseSafe only; ReleaseFast does nothing.

## L15. Concurrent `Snapshot.fork` contends on the root reference count
Every `Snapshot.fork` increments the same counter (the root node's `refs`).
Step 4, 100 000 forks of one snapshot (`mt-fork` rows): one thread 2.1 ns per
fork (228 us total); 4 threads 53-55 ns per fork, 1.77 ms wall; 8 threads
66-69 ns per fork, 2.1-2.3 ms wall. Spreading the forks over threads is slower
in total than one thread, because the counter's cache line moves between
cores on every fork; releasing forks concurrently behaves the same way.
In absolute terms 1000 forks from 8 threads take 34 us. Whether this matters
depends on the VFS fork rate; options (not implemented): batch retain
(`Snapshot.forkMany`), per-thread replicas of the snapshot root, or accept.
Decision (2026-12-03, user): accepted as is, because 34 us for 1000 forks is
negligible next to opening a SQLite connection. No `forkMany`, no per-thread
roots. Revisit only if the end-to-end VFS benchmark shows fork in the profile.

## L16. 64-way path copies are costly for sparse writes into a loaded tree
A write that copies a path copies every node on it with its whole child array:
up to 16 + 64 x 8 = 528 B per level, 3 levels for 2^18 pages. When the
overlay itself holds a full database (step 4 `loaded` scenario: 262144 pages)
and forks write uniformly random pages, node bytes per fork are 1584 B for 1
page (38% of the 4112 B page), 10.7 KB for 10 pages (26%), 80 KB for 100
(19%), 503 KB for 1000 (12%). Clustered writes: 14 KB for 1000 pages (0.3%).
In the realistic `empty` scenario (base pages in the file) node bytes are 0.2-1.7%
of page bytes for every k and pattern. Options (not implemented): accept; a
smaller fanout (32-way: 4 levels x 272 B; 16-way: 5 x 144 B, at one or two more
pointer hops per lookup).
Decision (2026-12-03, user): keep 64-way, because SQLite-like clustered writes
cost 0.3% and the realistic case 0.2-1.7%. The intended remedy for a branch that
has rewritten most of the database is flattening: exporting the branch into a
new base file (a planned feature), so its forks start from an empty overlay
again; not a smaller fan-out. Stays open until flattening exists.

## L17. Benchmark measurement caveats
* macOS timer (`Io.Timestamp` with `.awake`) ticks in ~41.7 ns steps; rows with
  `batch` 1 below that (e.g. a single `fork`) only show 0 or 42 ns. Timed
  operations are batched (100 or 1000 per sample) where they are cheap.
* RSS/footprint deltas per fork are lower bounds: the allocator reuses memory
  freed by earlier configurations, and the VM page is 16 KiB on Apple Silicon.
  They match logical bytes only where fresh memory is needed (e.g. `loaded
  uniform k=1000`: 4.25-4.53 MB RSS vs 4.62 MB logical). Quote logical bytes.
* "k distinct puts into a fresh fork" has 32 samples (one per fork) and moves
  by up to ~2x between runs; other medians agree within 10% between two runs.
  Before any of these numbers is quoted externally, rerun those rows with more
  samples (more forks per configuration).

## L18. No BIRD database near 1 GB
The data available for the end-to-end benchmark is the BIRD **dev** set
(`bird_data/dev_20240627/`, 11 databases, gitignored). The largest is
`european_football_2` at 597.8 MB (1 KiB pages, 583745 pages); nothing is near
1 GB or larger. Picked for the benchmark (user, 2026-12-03): `superhero`
(0.2 MB, smallest), `formula_1` (22.4 MB, median), `codebase_community`
(481.4 MB, 4 KiB pages) and `european_football_2` (597.8 MB, largest and
closest to 1 GB; it also stands in for the "closest to 1 GB" sensitivity runs).
Consequences: end-to-end numbers cover bases up to 0.6 GB only; any statement
about multi-GB bases is an extrapolation and must be labeled as one. A base
larger than 1 GiB (lock-byte page at offset 2^30) is exercised only by the
generated fixture in `test-long` (step 2), not benchmarked. Options if it
matters: the BIRD train set, or a generated multi-GB database with generated
queries. `card_games` (261.8 MB) is in WAL format (header bytes 18-19 = 2); a
copy of it serves as the real-world fixture for the "reject a WAL base" test.

## L19. The base must not be written by anyone
`ramus_db_open` opens the base `O_RDONLY` and ramus never writes it. Every
branch and snapshot reads unmodified pages straight from it, so a write by
anyone else (another process, stock sqlite3, an editor) silently changes what
every branch reads. Detection: the db records device, inode, size, mtime and
ctime at open and compares them (`fstat` of its descriptor) at every new
connection open, including ATTACH; a change gives `RAMUS_FORMAT` (C API) /
`error.Format` and the connection is not opened. Not detected: a write while
connections stay open (their reads then return the new bytes, so caches and
pages can disagree: corruption). Replacing the file by rename is harmless (the
db keeps reading the old inode through its descriptor) and also not detected.
Rule for users: treat a base as immutable for the whole life of its
`ramus_db`; make it read-only (`chmod 444`); to change it, flatten a branch
into a new file, or replace the base by rename.
Several processes may share one base, each with its own `ramus_db`. Tested in
VFS step 5 (`process_test.zig`): 4 helper processes started with
`posix_spawn` run forks and random writes on one base, twice (writable and
`chmod 444`); content hash, size, inode, device and mtime of the base are
unchanged and no side file appears (ctime is compared only in the writable
round, since `chmod` itself changes it). See also L31-L33.

## L20. Base file requirements
* A base must be a non-empty SQLite database in rollback mode: header string,
  file format bytes 18-19 = 1/1, page size 512-65536, size a multiple of the
  page size. A WAL-format file (18-19 = 2) is refused with a message saying
  how to convert a copy (`PRAGMA journal_mode=DELETE`). Creating a database
  from an empty file is not supported.
* A `-wal` or `-journal` file next to the base is refused (it could be a hot
  journal that stock SQLite would roll back and ramus would ignore). Checked
  only at `ramus_db_open`; a side file created later is not looked at (ramus
  never reads side files).
* The base's page size is fixed for every branch (L4); a `PRAGMA page_size` +
  `VACUUM` in a branch is refused (VFS step 3).

## L21. `test-tsan` compiles SQLite without `SQLITE_DEBUG`
Debug test builds define `SQLITE_DEBUG` so SQLite's internal asserts check how
it uses our VFS. Under ThreadSanitizer this is turned off: with `SQLITE_DEBUG`
SQLite's `testcase()` macro increments the global `sqlite3CoverageCounter`
without synchronization (deliberately: it only defeats optimization), which
TSan reports as a data race (seen in VFS step 2). A suppression file for that
one symbol was tried in step 3 (user's request): TSan then reports a second
debug-only global, written by `sqlite3ParserTrace` on every parse, so
suppressing symbol by symbol is not a single, stable exception and was
dropped. `test-tsan` therefore checks SQLite's production code paths plus our
code; `test` and `test-long` keep `SQLITE_DEBUG`.

## L22. Scope of the differential SQL test (test 3)
`src/vfs_tests/differential_test.zig` compares a branch with a stock `unix`
copy of the same fixture under the same pragmas, statement by statement and
byte by byte at the end. What it does not cover:
* SQLite itself: both sides run the same SQLite build, so a SQLite bug that
  behaves the same on both is invisible (by design: the test checks the VFS).
* SQL features outside the generator: triggers, views, foreign keys,
  AUTOINCREMENT, generated columns, FTS/R-tree, ATTACH inside the script,
  `VACUUM INTO`, `PRAGMA writable_schema`. auto_vacuum, incremental_vacuum,
  VACUUM, savepoints, conflict clauses and cache spills are covered.
* Size: fixtures are small (about 0.3 to 10 MB depending on page size;
  scripts grow them further). The > 1 GiB case is covered by the read test
  only (test 2, `test-long`).
* One connection per branch, one thread. Forks between transactions are
  covered by test 4 (`src/vfs_tests/fork_test.zig`: random trees of branches,
  each against its own oracle, byte-identical at the end up to freelist
  leftovers, L30); the memory limit
  by its own differential test (`limit_test.zig`, logical comparison, L24).
* Runs: `test` 15 seeds x 400 statements (every page size x auto_vacuum pair
  once, cache sizes 10 / 100 / default); `test-long` 60 x 2000. A seed is
  re-run with `-Dsql-seed=N -Dsql-ops=M`; a failure prints a minimized script
  (ddmin, at most 3000 re-runs; a failure that needs the periodic state
  checks to show is printed unminimized).
* Checked by mutation during step 3: ignoring `xTruncate`, and dropping
  overwrites of some pages, both fail the test and minimize to one statement
  (`VACUUM`; a `DELETE`).

## L23. `ramus_flatten` writes the whole file; a crash leaves a temporary file
`ramus_flatten` writes every page 1..page_count (overlay, base or zeros) to
`<path>.ramus-tmp-<id>`, fsyncs it (`F_FULLFSYNC` on macOS), renames it over
`<path>` and fsyncs the directory. Cost is O(database size), not O(changes);
unchanged base pages are copied with `pread`/`pwrite` (no reflink or
`copy_file_range`). Free space is not checked in advance (a full disk gives
`RAMUS_IOERR` and the temporary file is removed). If the process dies while
writing, the temporary file stays behind; `path` itself is either the old file
or the complete new one. Flattening over the base is refused
(`RAMUS_MISUSE`, compared by device and inode).

VFS step 4: every error path (a write error, a failed fsync, a failed rename,
a base changed on disk) removes the temporary file and leaves `path` as it
was; tested with an injected write failure, a rename onto a directory and a
rewritten base (`differential_test.zig`, "flatten: error paths ..."). Only a
crash leaves the temporary file.

## L24. The memory limit bounds one branch, not the process
`ramus_branch_options.memory_limit` / `ramus_branch_set_limit` limit the
overlay bytes a branch owns (pages and nodes no other handle shares). Limits:
* It bounds what one branch adds, not the process total. After a fork the
  parent's pages are shared, owned by neither side, so parent and child can
  each allocate up to their limits again. Total overlay memory is roughly
  (sum of the limits of branches that write) + shared pages
  (`ramus_db_stats().overlay_bytes`).
* Overshoot: from a refused write until SQLite's rollback has finished, writes
  are not limited, because a rollback can need new pages (pages truncated or
  added in the transaction). Inside that window a rewrite of an unowned page
  with unchanged bytes is a no-op, so only real restorations allocate. Tree
  nodes copied by a write are counted after it (a few hundred bytes). In the
  differential limit test the largest excess over the limit was 192 bytes
  after a refusal and 0 without one (`test`, 8 seeds x 300).
* The check before a refusal re-measures exactly (walks the branch's tree,
  O(pages)); measure before caching (agreed).
* Idea, not implemented: a db-wide cap (on `ramus_db`) on total overlay bytes,
  checked against the shared `Counting` total, for a process-level bound.

## L25. A write failing during SQLite's rollback poisons the branch
After a refused or failed write the branch is in the rollback window; if a
write fails inside it (in practice: out of memory while SQLite replays its
in-memory journal, which ignores errors on that path), the rollback is
incomplete. The branch is then poisoned: its connection's file operations
fail with SQLITE_IOERR_*, `ramus_branch_snapshot` / `_fork` / `_open` return
RAMUS_CORRUPT, stats report it, only closing works. SQLITE_IOERR was chosen
over SQLITE_CORRUPT because the pager answers VFS I/O errors by entering its
error state, and SQLITE_CORRUPT is not a VFS method result in SQLite's
contract.
OOM coverage (VFS step 5, `oom_test.zig`, failing allocator on the db and on
SQLite's malloc):
* An ordinary ROLLBACK whose replay runs out of memory does not poison in
  practice: SQLite replays its in-memory journal (`pagerUnlockAndRollback`)
  into pages the branch already owns, and pages it never changed are a
  no-op in the window, so the replay needs no new page. Targeted test: both
  allocation points recover (fail once and sticky); `test-long`: 2164
  armed ROLLBACKs, 9 hit an allocation, all recovered, none poisoned.
* Poisoning needs a rollback that allocates, which happens in the window
  after a memory-limit refusal (a spill that freed owned pages before the
  refusal). `test-long`: 1596 armed rollbacks after refusals, 1 poisoned
  (seed 15, statement 163, 512-byte pages); that case is pinned in `test`.
  The poison contract is checked there: every `ramus_*` call except close
  returns RAMUS_CORRUPT, SQL fails, close works with no leak, the parent
  snapshot and a sibling branch still equal their oracles.
* Write-path allocation failures without a rollback in progress never
  poison: every allocation point of four write scenarios (spills in a
  transaction, commit-time writes, auto_vacuum truncation, incremental
  vacuum with growth: 180, 346, 623 and 1442 points) fails the statement
  with SQLITE_NOMEM; after ROLLBACK the branch equals its oracle (all points
  in `test-long`, 24 spread points each in `test`).

## L26. WAL-format bases are rejected even without a `-wal` file
A base whose header says WAL (bytes 18-19 = 2) is refused with RAMUS_FORMAT
(L20). Idea, not implemented (user, 2026-12-03): accept it when no `-wal` file
exists or it is empty, by presenting header bytes 18-19 as 1 in the page-1
view; the base file itself stays untouched.

## L27. `ramus_diff_tables` reads every page of both snapshots
The first version maps pages to objects with `dbstat` on a read-only
connection to each snapshot, so its cost is two full reads of the database
whatever the size of the change. Measured (`bench/diff_bench.zig`,
ReleaseFast, macOS arm64, warm cache, median of 5; a branch deleting 0.1% of
the largest table's rows; `bench/results/vfs/diff-Darwin-arm64.json`):
european_football_2 (598 MB, 583,745 pages of 1 KiB, the largest database):
`ramus_diff` 0.06 ms, `ramus_diff_tables` 316 ms (one dbstat scan: 144 ms);
codebase_community (481 MB, 4 KiB pages): 0.5 ms / 194 ms (91 ms);
formula_1 (22 MB): 0.5 ms / 16 ms (7 ms). Classification: b-tree pages by owner,
overflow pages as (owner, "overflow"), freelist pages by walking the trunk
chain, pointer-map pages by position, and "other" for the lock-byte page,
unclaimed pages and page 1 when only its 100-byte header differs (every
commit bumps the change counter). If the cost matters, the remedy is a walker
that reads only interior pages, with `dbstat` kept as the test oracle.

## L28. The owner-thread check is Debug-only
A branch with an open connection belongs to the thread that opened it (the
fork guard relies on single ownership). Debug builds check it in every owner
call and VFS call and abort with a clear message; release builds do not
check (a violation is a data race). Tested with a hook that counts instead of
aborting (`limit_test.zig`, "owner thread").

## L29. SQLite's own behavior after SQLITE_FULL from the VFS
Facts from SQLite 3.54.1 that the memory limit relies on or exposes:
* SQLITE_FULL from xWrite always ends in a rollback of the whole transaction:
  a failed spill puts the pager in its error state (a statement rollback then
  fails and escalates), a failed commit rolls back, a failed savepoint
  playback (ROLLBACK TO, statement rollback) escalates through
  `sqlite3RollbackAll`. The rollback runs at the end of the statement, or
  when the last statement holding pages ends (with `sqlite3_close_v2`: when
  the zombie connection really closes). Every rollback ends with
  SQLITE_FCNTL_SYNC, sent whatever `synchronous` is (only xSync is skipped
  with `synchronous=OFF`), which closes the window; tested under OFF, NORMAL,
  FULL and EXTRA.
* COMMIT can fail with SQLITE_FULL at the limit; the transaction is then
  rolled back. A RELEASE that would commit and fails leaves the connection in
  a transaction that is already rolled back (OP_Savepoint restores
  autocommit=0), as on a full disk; the caller issues ROLLBACK.
* After such an error SQLite may reload the connection's schema, and ANALYZE
  writes `sqlite_stat1` rows in the in-memory schema's hash order: rowids in
  `sqlite_stat1` can then differ from a connection that took another path.
  The tests compare `sqlite_stat1` as a set.
* `PRAGMA auto_vacuum=X` on a database with tables stores X in the
  connection (`db->nextAutovac`) when it is prepared; a rollback of that
  statement (here: refused with SQLITE_FULL) does not reset it, and a later
  VACUUM applies it. Found by the step-5 OOM test (seed 8); not a VFS bug.
  The tests mirror it on the oracle (`mirrorFailedStatement` in
  `differential_test.zig`: run the failed pragma inside a rolled-back
  transaction).

## L30. Byte comparison with an oracle file holds only up to freelist leftovers after a rolled-back spill
Found by `test-long` in VFS step 4 (fork tree seed 3: page size 16384, no
auto_vacuum, cache_size 100). Branch 100 ended with a transaction open
(`SAVEPOINT` at statement 15, writes at 16 to 18); after the final ROLLBACK
the logical state matched the oracle, but the flattened file differed from the
oracle file in 5 freelist pages.
* Verified: the branch never wrote those pages; the oracle connection did
  (it spilled pages the branch's connection kept in cache), and the rollback
  returned them to the freelist with the spilled bytes in them. A second
  stock `unix` connection running the same statements on another copy of the
  same oracle file also differed from the first one (first difference at byte
  1,474,560, inside the free pages). So two plain SQLite connections disagree
  too: this is not a VFS difference.
* Not traced: why two connections with the same statements and cache_size
  spill different pages (cache state at fork time; pcache internals).
* What it means: the content of a freelist leaf page, and the tail of a trunk
  page past its leaf list, are undefined in SQLite's file format; a file
  compare that includes them can fail without any bug.
* Handling: the fork test compares files freelist-aware (`compareFiles` in
  `src/vfs_tests/fork_test.zig`): page 1, the trunk chain and the leaf lists
  must be identical, every used page byte-identical, and only freelist page
  bodies may differ; the run reports how many branches needed this
  (`test-long`, 20 seeds x 3000 actions: 2 of 447 branches, seed 3 with 5
  pages and seed 14 with 7; the other 445 byte-identical). Unit-tested. The single-branch differential
  test (test 3) keeps its strict byte compare: it has never hit this (60 x
  2000 in `test-long`).

## L31. Handles inherited across `fork()` are refused in the child
A `ramus_db` records the pid of the process that opened it. After `fork()`
the child must not use inherited handles: every `ramus_*` call on them
returns RAMUS_MISUSE with an errmsg naming `fork()` and touches no shared
state (`ramus_snapshot_release` and `ramus_branch_close` do nothing, reference
counts and the registry stay as the parent left them), and the VFS methods of
inherited connections fail with SQLITE_IOERR_* (close does nothing, so
closing them in the child is safe). A statement on an inherited connection
can still return pages SQLite had cached before the fork. The child may open
the base again with `ramus_db_open`. Tested (`process_test.zig`, 24 checks in
the child, which reports the first failure in its exit status; the parent's
state is checked afterwards).
How: `pthread_atfork` locks the registry mutex around `fork()` (so the child
never inherits it locked) and gives the child a new pid and name nonce
(L32); each check compares `db.pid` with that cached pid, one load. Not
covered: a raw `clone()` / `vfork()` that skips the atfork handlers. Cost:
interleaved A/B on `vfs_read_bench` (formula_1, cache 10, 6 x 21 runs): 10.36
vs 10.36 ms for 20,000 lookups, 21.78 vs 21.84 ms per scan, within noise, so
the guard is on.

## L32. Snapshot names are valid only in the process that made them
Names are `/ramus/<nonce>/<db>/<b|s><id>`, where the nonce is 64 random bits
per process (`getentropy`; the fork child gets a new one). The VFS opens only
names registered in this process with this nonce; anything else (another
process's name, a released snapshot, a closed branch, a forged id, the old
nonce-free format) gives SQLITE_CANTOPEN and creates no file (tested: the
path, its parent and the cwd are unchanged). Without the nonce a name passed
to another process could alias that process's own snapshot with the same ids.

## L33. Branches and snapshots cannot move between processes
All state lives in the memory of the process that opened the `ramus_db`.
There is no way to hand a branch or snapshot to another process except
`ramus_flatten`, which writes a regular `.db` file that the other process can
open (also as a base). Several processes may each open the same base (L19).

## L34. SQLite reports a VFS out-of-memory error as SQLITE_NOMEM
The VFS returns SQLITE_IOERR_NOMEM when it cannot allocate a page; SQLite
3.54.1 converts it, and in every injected failure of the step-5 OOM test
(all write-path allocation points, see L25) the statement returned
SQLITE_NOMEM, never SQLITE_IOERR_NOMEM. Callers should treat both alike. An
out-of-memory error in `ramus_branch_open` / `ramus_snapshot_open` (SQLite's
own malloc: 102 and 23 allocation points) returns RAMUS_NOMEM with nothing
changed; so do failures in `ramus_db_open`, `_db_snapshot`, `_snapshot_branch`,
`_branch_snapshot`, `_branch_fork` and the registry (every point tested).

## L35. `ramus_db_close` may race only with the release of the last handles
`ramus_db_close` returns RAMUS_OK or RAMUS_BUSY when it overlaps
`ramus_snapshot_release`, `ramus_branch_close` or `sqlite3_close` of a
snapshot connection on another thread (tested, 3000 rounds in `test-long`,
and under TSan); after OK the db is gone. It must not overlap calls that
create handles from the db (`ramus_db_snapshot`, `_snapshot_branch`, opens):
those would use a freed db, and ramus does not detect it.

## Log
* 2026-12-02, step 2 (page table module and tests 1-4): L1-L12 added.
* 2026-12-02, step 3 (threads and allocation tests): L2 changed (TSan works
  with gaps, mitigated); L13 (single-owner rules, `Snapshot`) and L14 (freed
  memory poisoned in safety builds) added.
* 2026-12-03, step 4 (benchmark): L3 updated (macOS numbers recorded, Linux
  pending), L10 closed (measured), L15 (root refcount contention), L16 (64-way
  path copy overhead on loaded trees) and L17 (measurement caveats) added.
* 2026-12-03, step 4 review: L15 accepted for now (revisit if the VFS profile
  shows fork), L16 kept 64-way with flattening as the remedy, L17 notes the
  rerun needed before quoting the per-write rows. Step 5: no new entries.
* 2026-12-03, VFS step 1 (SQLite 3.54.1 build, "ramus" VFS registration, C API
  skeleton, test 1): L18 (no BIRD database near 1 GB) added.
* 2026-12-03, VFS step 2 (read path, snapshots, tests 2 and 7, read
  microbenchmark): L19 (base never written; detection at connection open),
  L20 (base file requirements) and L21 (no `SQLITE_DEBUG` under TSan) added.
* 2026-12-03, VFS step 3 (write path, pragma enforcement, `ramus_flatten`,
  tests 3 and 6): L4 changed (page size changes are now refused by the VFS),
  L20 updated (refusal implemented), L21 updated (TSan suppression tried and
  dropped), L22 (scope of the differential SQL test) and L23 (flatten cost and
  the leftover temporary file on a crash) added.
* 2026-12-03, VFS step 4 (forks, full C API, diff, memory limit, tests 4, 5,
  9, 11): L24 (memory limit scope and overshoot; db-wide cap idea), L25
  (poisoned branch), L26 (WAL-base idea), L27 (diff_tables cost), L28
  (Debug-only owner check), L29 (SQLite behavior after SQLITE_FULL) and L30
  (freelist leftovers in byte comparisons, found by `test-long`) added;
  L9 (handled by `ramus_diff`), L13 (owner check for branches), L22 (forks
  now covered) and L23 (error paths tested) changed.
* 2026-12-06, VFS step 5 (tests 8 and 10, multi-process): L31 (fork child
  refusal), L32 (process-local names), L33 (no branch transfer between
  processes), L34 (SQLITE_NOMEM for VFS out-of-memory) and L35 (close racing
  with the last release) added; L2 (VFS thread tests under TSan, no
  suppression), L19 (`chmod 444`, rename, multi-process test), L25 (OOM
  coverage; poison only after a refusal; status accepted) and L29
  (`nextAutovac` survives a refused pragma) changed.
