# Linux stage (after VFS step 6)

The Mac has no reflink file system other than APFS, no overlayfs, and TSan on
macOS has gaps (LIMITATIONS.md L2). This stage runs, on a Linux VM, what the
Mac cannot: the final TSan run (L2), the page table and VFS benchmark re-runs
(L3), and the Linux-only cases of the end-to-end benchmark (reflink on
XFS/btrfs, full copy on ext4, overlayfs copy-up) for the S3 verdict.

Status: prepared (step 3), not run. The exact `vfs_bench` commands are added
in step 6, when the benchmark exists.

## Machine

A disposable sandbox with root access, safe to reconfigure:
Verda CPU.4V.16G, KVM, AMD EPYC 7B12 (Zen 2), 4 vCPU (1 thread per core),
15 GiB RAM, no swap, THP = madvise, 4 KiB pages, Ubuntu 26.04.1, kernel 7.0,
x86_64. Access: `ssh root@65.108.32.163` (key-based).

- Disk: 48 GB ext4 root, ~40 GB free. `/tmp` and `/dev/shm` are tmpfs (RAM).
- Prepared by the user: sparse 15 GB images `/srv/ramus-fs/{xfs,btrfs,ext4}.img`
  on loop devices with `--direct-io=on`, mounted at `/mnt/xfs`
  (`mkfs.xfs -m reflink=1`), `/mnt/btrfs`, `/mnt/ext4`. `cp --reflink=always`
  works on xfs and btrfs, not on ext4. overlayfs (lower/upper on `/mnt/ext4`):
  a 4 KB write into a 256 MB lower file copied the whole file to upper in 0.47 s.
- Noise: CPU steal 0-1% under full 4-core load; run-to-run spread of a
  CPU-bound loop ~12% at idle.

## Rules

1. **Setup is idempotent and survives reboots**: run `bench/linux/setup.sh`
   after every boot. It loads `xfs btrfs overlay`, re-attaches the existing
   images (`losetup --direct-io=on`) and mounts them. It never runs `mkfs` on
   an existing image (a missing image is an error).
2. **No fixtures, databases or clones in `/tmp` or `/dev/shm`**: tmpfs counts
   as RAM and would corrupt memory measurements. Use `/srv` (repository,
   databases) and the `/mnt/*` volumes (clones, copies, overlayfs).
3. **Memory cap 8 GiB**: there is no swap, so exceeding RAM means the OOM
   killer, not slowdown.
4. **Disk cap: keep >= 10 GB free on the root file system.** The loop images
   are sparse and grow on it, so check root's free space, not the loop file
   system's, before every clone/copy batch.
5. **Copy only the selected databases** (`superhero`, `formula_1`,
   `codebase_community`, `european_football_2`, plus the `card_games` WAL
   fixture if a test needs it), never the whole BIRD set.
6. **Zig exactly 0.17.1 from ziglang.org into `/opt`** (not apt), checked
   against the sha256 in ziglang.org's index. No gcc: Zig compiles the C code.
7. **Long runs inside tmux or nohup with logs on disk**; copy results back
   and commit from the Mac repository (the VM holds no commits).
8. **Record `vmstat 1` (including `st`, steal) during every benchmark run**,
   next to its log.
9. **Absolute timings from this VM are indicative.** Verdicts use interleaved
   runs (ABAB...), at least 21 runs per variant, and the 95% bootstrap
   confidence-interval rule (HANDOFF.md, "Stop criteria and verdict rule").
10. `perf` may have no hardware counters under KVM; do not rely on it.

## Commands

From the Mac (repository root):

    # code (no caches, no build output, no data)
    rsync -a --delete --exclude .git --exclude .zig-cache --exclude zig-out \
      --exclude zig-pkg --exclude bird_data --exclude bench/data \
      ./ root@65.108.32.163:/srv/ramuslite/
    # the selected databases
    ssh root@65.108.32.163 mkdir -p /srv/ramus-data
    rsync -a bench/data/{superhero,formula_1,codebase_community,european_football_2}.sqlite \
      root@65.108.32.163:/srv/ramus-data/

On the VM:

    bash /srv/ramuslite/bench/linux/setup.sh
    cd /srv/ramuslite
    tmux new -s ramus      # or nohup ... > /srv/logs/<name>.log 2>&1 &
    mkdir -p /srv/logs

    # tests: TSan is the point here (L2); the others confirm the platform
    zig build test        2>&1 | tee /srv/logs/test.log
    zig build test-tsan   2>&1 | tee /srv/logs/test-tsan.log
    zig build test-long   2>&1 | tee /srv/logs/test-long.log

    # benchmarks (ReleaseFast), each with vmstat alongside
    zig build install
    run() { name=$1; shift
      vmstat -t 1 > /srv/logs/$name.vmstat & vm=$!
      "$@" > /srv/logs/$name.txt 2>&1; kill $vm; }
    run pagetable-c   ./zig-out/bin/pagetable_bench --allocator c   --out bench/results
    run pagetable-smp ./zig-out/bin/pagetable_bench --allocator smp --out bench/results
    for cp in 10 -2000; do
      run read-micro-cache$cp ./zig-out/bin/vfs_read_bench --runs 21 --lookups 2000 \
        --cache-pages $cp --out bench/results/vfs \
        /srv/ramus-data/{superhero,formula_1,codebase_community,european_football_2}.sqlite
    done
    # end-to-end benchmark incl. Linux-only methods: commands added in step 6

Back on the Mac:

    rsync -a root@65.108.32.163:/srv/ramuslite/bench/results/ bench/results/
    rsync -a root@65.108.32.163:/srv/logs/ bench/results/linux-logs/
