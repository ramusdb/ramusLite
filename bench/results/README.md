# Benchmark results

Raw output of `bench/pagetable_bench.zig` (step 4). One file per platform and
allocator: `pagetable-<os>-<arch>-<allocator>.json` (machine-readable, with zig
version, CPU, OS, RAM, VM page size, allocator, timer resolution in `meta`) and
the matching `.txt` log.

Reproduce:

    zig build install
    ./zig-out/bin/pagetable_bench --allocator c   --out bench/results > bench/results/pagetable-<os>-<arch>-c.txt
    ./zig-out/bin/pagetable_bench --allocator smp --out bench/results > bench/results/pagetable-<os>-<arch>-smp.txt

(`zig build bench` runs both, but its progress output can interleave with the
logs; the JSON files are written either way.) The binary is always ReleaseFast.

Units: times are ns per operation; `batch` is the number of operations in one
timed sample, `samples` the number of samples after warm-up; `median_ns`/`p99_ns`
are over samples. Memory is per fork (`bytes` = logical allocator bytes, `nodes`
/`pages` = the fork's exclusively owned bytes, `rss_bytes`/`footprint_bytes` =
process deltas) unless the record says otherwise. Caveats: LIMITATIONS.md L17.

Files:
- `pagetable-Darwin-arm64-{c,smp}.{json,txt}`: 2026-12-03, Apple A18 Pro, macOS 26 (Darwin 25.6.0), 8 GiB, Zig 0.17.1.

## VFS read microbenchmark (`vfs/`, VFS step 2)

**End-to-end SQLite reads on real databases, but not the full benchmark**
(that is `bench/vfs_bench.zig`, step 6). `bench/vfs_read_bench.zig` runs random
rowid lookups and a full scan of each database's largest rowid table, through
five connections on the same SQLite build: `unix_excl` (stock `unix` VFS,
locking_mode=EXCLUSIVE, mmap_size=0: the like-for-like baseline), `unix_mmap`
(same, mmap_size = file size), `unix_normal` (stock defaults, reference),
`ramus_empty` (branch with an empty overlay: reads are `pread`s of the base) and
`ramus_loaded` (branch whose overlay holds every page: reads are `memcpy`s).
Warm OS page cache, median of `--runs` runs. "ns/xRead over unix_excl" is
(ramus median - unix_excl median) / xRead calls; it assumes both VFSes see the
same xRead sequence (same SQLite, mmap off) and is noise when the xRead count
is small (superhero, the formula_1 scan).

Reproduce (databases: copies of BIRD dev files in `bench/data/`, gitignored):

    zig build install
    for cp in 10 -2000; do
      ./zig-out/bin/vfs_read_bench --runs 11 --lookups 2000 --cache-pages $cp --out bench/results/vfs \
        bench/data/{superhero,formula_1,codebase_community,european_football_2}.sqlite \
        > bench/results/vfs/read-micro-cache$cp-Darwin-arm64.txt
    done

Files: `read-micro-cache{10,-2000}-Darwin-arm64.{json,txt}`: 2026-12-03, Apple
A18 Pro, macOS 26, 8 GiB, APFS, Zig 0.17.1 ReleaseFast, SQLite 3.54.1.
`cache10` = 10-page cache (nearly every page access is an xRead), `cache-2000`
= SQLite's default (2 MB).

## Diff cost (`vfs/diff-*`, VFS step 4)

`bench/diff_bench.zig` (ReleaseFast): on each database a branch deletes 0.1%
of the rows of the largest rowid table (`rowid % 1000 = 0`); between the base
snapshot and the branch's snapshot it times `ramus_diff` (`diff.pages`),
`ramus_diff_tables` (`diff.tables`, dbstat on both snapshots) and one
`SELECT count(*) FROM dbstat` on one snapshot (the floor of a dbstat-based
mapping). Warm OS cache, one warm-up run, median of 5. The databases are
opened read-only.

    zig build install
    ./zig-out/bin/diff_bench --runs 5 --out bench/results/vfs bench/data/*.sqlite > bench/results/vfs/diff-<os>-<arch>.txt

Files:
- `vfs/diff-Darwin-arm64.{json,txt}`: 2026-12-03, Apple A18 Pro, macOS 26, Zig 0.17.1, SQLite 3.54.1.
