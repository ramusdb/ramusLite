# Page table (overlay)

`src/pagetable.zig` is the persistent page table behind ramusLite's branches.
The VFS (not written yet) is meant to use it as follows:

* The base `.db` file is read-only and shared by every branch.
* A branch is an `Overlay`: the pages it has written, keyed by page number.
  A page it has not written is read from the base file.
* Forking a branch is O(1). Writing copies only the path to the written page.

This document covers the data structure, the ownership and copy-on-write
rules, the threading rules, the memory ordering of the reference counts, the
out-of-memory guarantees and the benchmark numbers. Known limitations are listed
in [`LIMITATIONS.md`](../LIMITATIONS.md); this document refers to them as `L<n>`.

## API at a glance

| Call | What it does |
|---|---|
| `Overlay.init(allocator, page_size, base_pages)` | Empty overlay over a base file of `base_pages` pages. Allocates nothing. |
| `ov.get(pgno) -> Lookup` | `.page` (the overlay holds it), `.base` (read it from the base file), `.zero` (a hole: return zeros), `.eof` (beyond the end). |
| `ov.put(pgno, data)` | Stores a copy of exactly `page_size` bytes. |
| `ov.getMut(pgno) -> MutPage` | A writable buffer for the page; `created` and `prior` say how to fill a new one. |
| `ov.truncate(page_count)` | Sets the database size in pages; drops pages beyond it. |
| `ov.fork() -> Overlay` | O(1) copy, owner thread only. |
| `ov.freeze() -> Snapshot` | Immutable handle that any thread may fork and read. |
| `Overlay.diff(a, b, ctx, onPage)` | Pages held by at least one overlay whose contents differ. |
| `ov.iterate()`, `ov.stats()`, `ov.bounds()` | Held pages in order; memory split into owned and shared bytes; size bounds. |
| `pagetable.verify(gpa, overlays)` | Checks reference counts and structure (tests, debugging). |

`page_size` is a power of two in 512..65536 and is fixed per overlay (L4).
Page numbers are 1..4294967294, SQLite's limit.

## Size bounds: `page_count` and `base_limit`

An overlay stores two numbers besides the tree:

* `page_count`: the branch's database size in pages (xFileSize). `put` and
  `getMut` raise it when they write past the end; `truncate` sets it.
* `base_limit`: how many leading pages may still be read from the base file.
  It starts at the base file's page count. Every truncation lowers it, and
  nothing raises it again. Without it, truncating and then growing the
  database would bring stale base pages back.

`get(pgno)` then returns:
* `.eof` if `pgno > page_count`;
* `.page` if the tree holds the page;
* `.base` if `pgno <= base_limit`;
* `.zero` otherwise (a hole left by truncating and then extending).

`base_limit <= page_count` always holds.

## Node structure

The tree is a bitmap-compressed radix tree: a hash array mapped trie (HAMT)
without the hashing, with 64-way nodes.

* **Key.** The key is `idx = pgno - 1`, consumed 6 bits per level starting from
  the most significant bits. Iteration therefore runs in page order, and two
  keys never collide.
* **Node.** A node is a 16-byte header (`refs: u32`, `cap: u32`, `bitmap: u64`)
  followed, in the same allocation, by `cap` child pointers.
  * Bit `d` of `bitmap` is set when the child for digit `d` exists.
  * Children are stored densely in digit order. The child for digit `d` is at
    index `popcount(bitmap & (bit_d - 1))`.
  * Capacity is exact: a new or copied node gets exactly the slots it needs,
    and inserting into a full node that the writer owns reallocates it one
    slot larger.
  * A full node is 16 + 64 × 8 = 528 bytes.
* **Height.** The height is dynamic, as in Clojure's persistent vector. The
  root's `shift` is the bit position of its digit.
  * Nodes at `shift == 0` hold pages; every other node holds nodes. All pages
    are at the same depth, so pointers need no type tags.
  * A 32-bit key needs at most 6 levels. A 1 GiB database of 4 KiB pages
    (2^18 pages) needs 3.
  * Writing past the current range adds levels at the top; truncating removes
    them again.
* **Page.** A page is a 16-byte header `{refs: u32, data: [*]u8}` plus a
  separately allocated buffer of exactly `page_size` bytes, aligned to
  `min(page_size, 4096)`. A header placed in front of a 4096-aligned buffer
  would waste a whole page with most allocators. The second allocation was
  measured and costs little (L10, closed).

### Canonical form

`verify` checks these invariants, and every mutating operation preserves them:

* no node is empty (`bitmap != 0`); an empty tree is `root == null, shift == 0`;
* the height is minimal: if `shift > 0`, the root has a child with a digit
  above 0;
* no page lies beyond `page_count`.

The shape of the tree therefore depends only on the set of keys it holds.
`diff` relies on this: it skips subtrees that two overlays share by comparing
node pointers, and it lines up trees of different heights along the digit-0
chain.

## Ownership and copy-on-write

Reference counts:

* A node's `refs` counts the parent slots pointing at it, plus the overlays
  and snapshots whose root it is.
* A page's `refs` counts the leaf slots pointing at it.

A writer may modify a node in place only if every node from its root down to
that node has `refs == 1`, checked top down; this is the same rule as RamusDB's
`setConsuming`. A root with `refs == 1` is held by no other overlay, and a child
with `refs == 1` has no other parent, so nobody else can reach the node. No
"created after the last fork" tag is needed:

1. After `fork`, the root has `refs == 2`, so the first write in either branch
   copies the path.
2. The copies have `refs == 1`, so later writes along that path copy nothing.
3. When one branch is released, the other regains in-place ownership.

A page is overwritten in place only if its path is exclusive and its own
`refs == 1`.

**Path copy.** From the first shared node downwards, every node on the path is
copied. A copy takes a reference to every child except the one on the path,
which is replaced by its own copy. The reference the parent held to the old
shared node is dropped at the very end, after all reads from the old subtree
are done.

A consequence that the allocation test asserts: after a plain `fork`, only the
branch that writes first copies the path. Its copy drops its reference to the
old path, so the other branch owns that path alone again and writes in place.
With a live `Snapshot`, both branches copy, because the snapshot still holds
the old path.

**Truncate.** Truncation walks the boundary path only.
* Subtrees entirely beyond the new size are released whole.
* Shared nodes on the boundary are copied (at most one per level).
* Nodes left empty are removed bottom-up.
* Finally the height is lowered while the root has only a digit-0 child.

## `getMut` and slice lifetimes

`getMut` returns a `MutPage`:

* `data`: the writable buffer.
* `created`: the overlay did not hold the page. The buffer is uninitialized
  (filled with 0xAA in Debug) and the caller must fill it.
* `prior` (only when `created`): what the page read as before the write. `.base`
  means copy it from the base file; `.zero` and `.eof` mean zeros.

A second `getMut` of the same page returns the same buffer and allocates
nothing.

**Lifetime rule.** `MutPage.data` is valid only until the next mutating call on
the same overlay: `fork`, `freeze`, `put`, `getMut`, `truncate` or `deinit`. In
particular, it must never be written after `fork`: the page is then shared, and
the write would change both branches. Debug builds enforce part of this (L5):

* `ov.checkMut(m)` panics if any mutating call happened since `m` was returned.
* `fork` records a checksum of the most recently returned page; the overlay's
  next operation panics if that page changed.

Slices from `get` and from the iterator follow the same rule (valid until the
next mutating call on that overlay), but nothing checks them (L12).

## Threads: single-owner `Overlay`, shared `Snapshot`

* **`Overlay` is single-owner.** One thread at a time may call any of its
  methods, `fork` included. In-place writes rely on `refs == 1` meaning that
  nobody else can reach a node, and `fork` updates the overlay's Debug guard
  state. Different overlays may be used from different threads concurrently,
  even when they share structure.
* **`Snapshot` is for cross-thread sharing.** `ov.freeze()` makes an
  immutable `Snapshot` holding its own reference to the root; `ov` stays
  valid and writable, and its next write copies the path. On a `Snapshot`:
  * `fork()`, `get()`, `bounds()` and `overlay()` may run concurrently from any
    thread. `fork` is one atomic increment and allocates nothing.
  * `overlay()` returns `*const Overlay` for read-only calls (`diff`, `iterate`,
    `stats`, `verify`).
  * `deinit()` must not overlap the snapshot's own calls. Forks made from it may
    outlive it, and may be used and released on any thread.
* **Last references.** The last reference to a node or page may be dropped on
  any thread, not necessarily the one that allocated it.

None of these rules is checked at runtime (L13); breaking one is a data race,
which ThreadSanitizer can catch in tests.

Concurrent `Snapshot.fork` from several threads contends on the root's
reference count; this was measured and accepted (L15, see below).

## Memory ordering of the reference counts

Zig 0.17 has no `@fence`; the patterns below are the usual reference-count
rules expressed with atomic operations only.

| Operation | Code | Why |
|---|---|---|
| retain | `refs.fetchAdd(1, .monotonic)` | The caller already holds a reference, so the object is alive and nothing needs publishing. Overflow past `u32` panics (L8). |
| release | `refs.fetchSub(1, .release)`; if it returned 1, `refs.load(.acquire)`, then free | Each thread's earlier reads and writes of the object happen before its release decrement. The acquire load by the thread that drops the last reference makes all of them happen before the free. |
| uniqueness check | `refs.load(.acquire) == 1` (as Rust's `Arc::get_mut`) | Pairs with the release decrement of a thread that just dropped the other reference, so that thread's reads happen before our in-place write. A count of 1 cannot rise concurrently: only a holder can retain, and the only holder is the current writer. A `Snapshot` retains concurrently, but it holds a reference itself, so no node it can reach ever has `refs == 1` on a writer's exclusive path. |

Reads (`get`, iteration, `diff`) touch no reference counts.

### How this is tested

`zig build test-tsan` runs the multithreaded test under ThreadSanitizer.
* 8 threads fork one `Snapshot` and write their own branches, while the
  original overlay's owner keeps writing it.
* The snapshot and the original overlay are released while the forks are still
  alive.
* The forks are then read and released concurrently.

The run uses libc `malloc` and repeats 20 times. Three injected ordering bugs
each made it fail:
* a non-atomic increment;
* a relaxed last release;
* a relaxed uniqueness check.

On macOS, TSan needs two workarounds (L2): it does not treat `free` as a
conflicting access, and it misses some ranged writes. Safety builds therefore
overwrite freed nodes and pages with word-sized stores (L14), skipping the
word that holds `refs`, and the TSan step always builds Debug. The final TSan
run belongs on Linux.

## Out-of-memory guarantees

Every mutating operation (`put`, `getMut`, `truncate`) works in three phases:

1. a read-only walk that decides what to copy, insert or grow;
2. all allocations;
3. changes that cannot fail.

On `error.OutOfMemory`, phase 2 frees what it had allocated, so the overlay is
unchanged and nothing leaks. A test injects an allocation failure at every
allocation point of several operations and checks both properties. `fork`,
`freeze`, `Snapshot.fork`, `get`, `iterate` and `deinit` never allocate. `diff`
allocates nothing itself; it returns whatever error the callback returns.

## `diff`

`Overlay.diff(a, b, context, onPage)` calls `onPage` in ascending page order
for every page that at least one of `a`, `b` holds and whose views differ:
* different bytes, or
* a page on one side and `.base`, `.zero` or `.eof` on the other.

Subtrees that the two overlays share (the same node) are skipped without being
visited. When two different buffers hold equal bytes, the page is not
reported. Pages held by neither overlay can still differ through the size
bounds (one branch truncated, or extended with holes). Listing those could mean
billions of callbacks, so `diff` returns both overlays' bounds and the caller
derives those ranges from them (L9).

## Benchmark summary

**These are page-table microbenchmarks only.** They measure this module in
isolation and are **not** the end-to-end cost of forking a branch, which will
also include the VFS and SQLite connection setup (opening a connection, reading
the schema, cache warm-up). End-to-end numbers will come from the VFS
benchmark.

Setup:
* Apple A18 Pro (arm64, 6 cores, 8 GiB), macOS 26, Zig 0.17.1, ReleaseFast,
  c_allocator and smp_allocator (results are close).
* Database: 262144 pages × 4 KiB = 1 GiB.
* Medians in ns per operation.
* Raw data, method and how to reproduce:
  [`bench/results/`](../bench/results/README.md). Final numbers will be re-run
  on Linux x86_64 (L3). Measurement caveats: L17.

Two scenarios:
* **empty** (realistic): the base overlay is empty with 262144 pages in the
  base file; forks hold only what they write.
* **loaded** (worst case): the base overlay itself holds all 262144 pages.

| Operation | empty | loaded |
|---|---|---|
| `fork` (in batches of 100 / 1000) | 0.6–0.8 ns | 1.7–1.8 ns |
| first `put` after a fork | 97–119 ns | ~500 ns |
| repeated `put` to the same page (in place) | 82 ns | 92–97 ns |
| first / repeated `getMut` | 29–64 / 9 ns | ~710 / 15 ns |
| `get` (page held / not held) | 2.2 / 1.2 ns | 2.2–3.5 ns (all held) |
| `diff(snapshot, fork)`, 1000 pages written | 2–6 µs | 4–100 µs |

Memory per fork after writing k distinct pages. Each page costs 4112 bytes
(4096 + 16-byte header); the percentage is node bytes on top of page bytes.

| k | empty, uniform | empty, clustered | loaded, uniform | loaded, clustered |
|---|---|---|---|---|
| 1 | 4.2 KB (+1.7%) | 4.1 KB (+0.6%) | 5.7 KB (+38%) | 5.7 KB (+38%) |
| 10 | 41.7 KB (+1.4%) | 41.5 KB (+0.8%) | 51.8 KB (+26%) | 46.8 KB (+14%) |
| 100 | 416 KB (+1.1%) | 412 KB (+0.3%) | 491 KB (+19%) | 418 KB (+1.6%) |
| 1000 | 4.14 MB (+0.8%) | 4.12 MB (+0.2%) | 4.62 MB (+12%) | 4.13 MB (+0.3%) |

The write patterns:
* **uniform**: k random page numbers (worst case for sharing paths).
* **clustered**: SQLite-like: page 1, 3 random inner pages and a contiguous run
  of the remaining pages.

The realistic figure to quote is about k × 4.1 KB per fork. The loaded/uniform
overhead comes from copying full 64-way nodes (528 B per level). The decision
is to keep 64-way nodes; the remedy for a branch that has rewritten most of the
database is flattening it into a new base file (L16).

Concurrent `Snapshot.fork` of one snapshot:

| Threads | Per fork | 1000 forks, wall | 100 000 forks, wall |
|---|---|---|---|
| 1 | 2 ns | 2 µs | 228 µs |
| 4 | 53–55 ns | 17–18 µs | 1.8 ms |
| 8 | 57–69 ns | 34 µs | 2.1–2.3 ms |

All forks increment the root's reference count, whose cache line moves
between cores; releasing forks concurrently behaves the same way. This was
accepted: 34 µs for 1000 forks is negligible next to opening a SQLite
connection. Revisit only if the end-to-end VFS benchmark shows fork in the
profile (L15).

Baselines:

| Baseline | Time | Memory |
|---|---|---|
| copy of a full `AutoHashMap(u32, usize)` with 262144 entries (pointers only; pages neither copied nor reference-counted) | 2.2–2.4 ms | 6.8 MB |
| the same map with 1000 entries | 2.2 µs | 27 KB |
| `memcpy` of 1 GiB into an already-touched buffer | ~44 ms | 1 GiB |
| allocating a new 1 GiB buffer and copying into it (proxy for the backup API / deserialize) | 43–67 ms | 1 GiB |

## Tests

Overview only; details are in the header of `src/pagetable_test.zig`.

| Step | Contents | Time |
|---|---|---|
| `zig build test` | fast suite (17 tests) | ~5–7 s |
| `zig build test-long` | full runs: model test with 40 seeds × 2500 operations, full-size thread test | ~3 min in Debug |
| `zig build test-tsan` | thread test under ThreadSanitizer | ~7 s |
| `zig build test --fuzz` | the model test driven by the fuzzer | until stopped |

Coverage:
* a model-based random test against a naive hash map, with shrinking to a
  minimal failing sequence and structural coverage points;
* leak checks;
* isolation, including fork chains of depth 100;
* boundary page numbers, truncation, `diff`;
* out-of-memory atomicity;
* threads;
* allocation counting.
