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
