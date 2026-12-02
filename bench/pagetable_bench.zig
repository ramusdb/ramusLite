//! Benchmark of the persistent page table (`src/pagetable.zig`), step 4.
//!
//!   zig build bench                  # both allocators, ReleaseFast, writes bench/results/*.json
//!   zig build bench -- --quick       # fewer samples (smoke test)
//!
//! One process measures one allocator (`--allocator c|smp`), so the allocators
//! do not share heap state or RSS. Conventions:
//!   * Times are nanoseconds per operation. A sample times `batch` operations
//!     and divides; median and p99 are over the samples, after warm-up samples
//!     that are discarded. The timer's own cost (one pair of reads) is reported
//!     as `timer overhead` and not subtracted.
//!   * Memory is logical bytes requested from the allocator (a counting wrapper),
//!     plus process RSS / physical footprint deltas where the OS reports them
//!     (on Apple Silicon the VM page is 16 KiB, so small deltas are coarse).
//!
//! Scenarios (page size 4096, database of 262144 pages = 1 GiB):
//!   * `loaded`: worst case, the base overlay itself holds all 262144 pages;
//!     forks share them.
//!   * `empty`: realistic, the base overlay is empty with page_count 262144
//!     (base pages live in the read-only file); forks hold only what they write.
//! Write patterns for k = 1, 10, 100, 1000 distinct pages per fork:
//!   * `uniform`: uniformly random pgno (worst case for path sharing);
//!   * `clustered`: SQLite-like: page 1, 3 random "inner" pages, and a contiguous
//!     run of the remaining k - 4 pages at a random position.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pt = @import("pagetable");
const Counting = @import("counting_allocator");
const Overlay = pt.Overlay;

const n_pages: u32 = 262144;
const page_size: u32 = 4096;
const ks = [_]u32{ 1, 10, 100, 1000 };
const forks_per_config = 32;

const Scenario = enum { loaded, empty };
const Pattern = enum { uniform, clustered };
const AllocatorKind = enum { c, smp };

// --- results ---------------------------------------------------------------------------

const Record = struct {
    section: []const u8,
    name: []const u8,
    scenario: ?Scenario = null,
    pattern: ?Pattern = null,
    k: ?u32 = null,
    threads: ?u32 = null,
    /// Operations in one timed sample (times are per operation).
    batch: ?u32 = null,
    samples: ?u32 = null,
    median_ns: ?f64 = null,
    p99_ns: ?f64 = null,
    min_ns: ?f64 = null,
    /// Wall time of the whole operation group (concurrent fork), median over repetitions.
    wall_ns: ?f64 = null,
    /// Logical bytes (allocator requests) per fork or per structure.
    bytes: ?f64 = null,
    node_bytes: ?f64 = null,
    page_bytes: ?f64 = null,
    /// Process RSS / physical footprint delta per fork or per structure.
    rss_bytes: ?f64 = null,
    footprint_bytes: ?f64 = null,
    count: ?u64 = null,
    note: ?[]const u8 = null,
};

const Summary = struct { median: f64, p99: f64, min: f64, n: u32 };

fn summarize(samples: []f64) Summary {
    std.debug.assert(samples.len > 0);
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const n = samples.len;
    const p99_index = @min(n - 1, (n * 99 + 99) / 100 - 1);
    return .{ .median = samples[n / 2], .p99 = samples[p99_index], .min = samples[0], .n = @intCast(n) };
}

// --- system information ----------------------------------------------------------------

const Rss = struct { resident: u64, footprint: u64 };

fn readRss(io: Io) ?Rss {
    switch (builtin.os.tag) {
        .macos => {
            var info: std.c.task_vm_info_data_t = undefined;
            var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
            const kr = std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count);
            if (kr != 0) return null;
            return .{ .resident = info.resident_size, .footprint = info.phys_footprint };
        },
        .linux => {
            var buf: [256]u8 = undefined;
            const text = Io.Dir.cwd().readFile(io, "/proc/self/statm", &buf) catch return null;
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            _ = it.next() orelse return null;
            const resident_pages = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
            const bytes = resident_pages * std.heap.pageSize();
            return .{ .resident = bytes, .footprint = bytes };
        },
        else => return null,
    }
}

const SysInfo = struct {
    cpu: []const u8,
    cores: usize,
    mem_total: u64,
    sysname: []const u8,
    release: []const u8,
    machine: []const u8,
    vm_page_size: usize,
};

fn sysInfo(io: Io, arena: Allocator) !SysInfo {
    const uts = std.posix.uname();
    var info: SysInfo = .{
        .cpu = "unknown",
        .cores = std.Thread.getCpuCount() catch 0,
        .mem_total = 0,
        .sysname = try arena.dupe(u8, std.mem.sliceTo(&uts.sysname, 0)),
        .release = try arena.dupe(u8, std.mem.sliceTo(&uts.release, 0)),
        .machine = try arena.dupe(u8, std.mem.sliceTo(&uts.machine, 0)),
        .vm_page_size = std.heap.pageSize(),
    };
    switch (builtin.os.tag) {
        .macos => {
            var buf: [256]u8 = undefined;
            var len: usize = buf.len;
            if (std.c.sysctlbyname("machdep.cpu.brand_string", &buf, &len, null, 0) == 0 and len > 0)
                info.cpu = try arena.dupe(u8, std.mem.sliceTo(buf[0..len], 0));
            var mem: u64 = 0;
            var mem_len: usize = @sizeOf(u64);
            if (std.c.sysctlbyname("hw.memsize", &mem, &mem_len, null, 0) == 0) info.mem_total = mem;
        },
        .linux => {
            const cpuinfo = Io.Dir.cwd().readFileAlloc(io, "/proc/cpuinfo", arena, .limited(1 << 20)) catch "";
            var lines = std.mem.splitScalar(u8, cpuinfo, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "model name")) {
                    if (std.mem.indexOfScalar(u8, line, ':')) |c| info.cpu = std.mem.trim(u8, line[c + 1 ..], " \t");
                    break;
                }
            }
            const meminfo = Io.Dir.cwd().readFileAlloc(io, "/proc/meminfo", arena, .limited(1 << 20)) catch "";
            var mlines = std.mem.splitScalar(u8, meminfo, '\n');
            while (mlines.next()) |line| {
                if (std.mem.startsWith(u8, line, "MemTotal:")) {
                    var it = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \tkB");
                    if (it.next()) |v| info.mem_total = (std.fmt.parseInt(u64, v, 10) catch 0) * 1024;
                    break;
                }
            }
        },
        else => {},
    }
    return info;
}

// --- the benchmark -----------------------------------------------------------------------

const Bench = struct {
    io: Io,
    /// Bookkeeping (samples, records, page lists): not counted, not the measured allocator.
    arena: Allocator,
    counting: *Counting,
    /// The measured allocator, wrapped by `counting`.
    alloc: Allocator,
    out: *Io.Writer,
    records: std.ArrayList(Record) = .empty,
    rng: std.Random.DefaultPrng,
    quick: bool,
    timer_overhead_ns: f64 = 0,
    timer_resolution_ns: f64 = 0,
    page: [page_size]u8 = undefined,
    sink: usize = 0,

    fn now(b: *const Bench) i96 {
        return Io.Timestamp.now(b.io, .awake).toNanoseconds();
    }

    fn elapsed(from: i96, to: i96) f64 {
        return @floatFromInt(@as(i64, @intCast(to - from)));
    }

    fn reps(b: *const Bench, full: usize) usize {
        return if (b.quick) @max(3, full / 10) else full;
    }

    fn emit(b: *Bench, r: Record) !void {
        try b.records.append(b.arena, r);
        const out = b.out;
        try out.print("{s:<9} {s:<38}", .{ r.section, r.name });
        var params: [64]u8 = undefined;
        var pw: Io.Writer = .fixed(&params);
        if (r.scenario) |s| try pw.print("{t} ", .{s});
        if (r.pattern) |p| try pw.print("{t} ", .{p});
        if (r.k) |k| try pw.print("k={d} ", .{k});
        if (r.threads) |t| try pw.print("T={d} ", .{t});
        if (r.batch) |n| try pw.print("x{d} ", .{n});
        try out.print(" {s:<28}", .{pw.buffered()});
        if (r.median_ns) |m| try out.print(" med {d:>10.1} ns  p99 {d:>10.1} ns", .{ m, r.p99_ns.? });
        if (r.wall_ns) |w| try out.print("  wall {d:.1} us", .{w / 1000.0});
        if (r.bytes) |v| try out.print(" {d:>10.0} B", .{v});
        if (r.node_bytes) |v| try out.print("  nodes {d:.0} B", .{v});
        if (r.page_bytes) |v| try out.print("  pages {d:.0} B", .{v});
        if (r.rss_bytes) |v| try out.print("  rss {d:.0} B", .{v});
        if (r.footprint_bytes) |v| try out.print("  footprint {d:.0} B", .{v});
        if (r.count) |c| try out.print("  n={d}", .{c});
        if (r.note) |n| try out.print("  ({s})", .{n});
        try out.writeByte('\n');
        try out.flush();
    }

    fn emitTimes(b: *Bench, base: Record, samples: []f64) !void {
        const s = summarize(samples);
        var r = base;
        r.samples = s.n;
        r.median_ns = s.median;
        r.p99_ns = s.p99;
        r.min_ns = s.min;
        try b.emit(r);
    }

    fn fillPage(b: *Bench, val: u32) void {
        std.mem.writeInt(u32, b.page[0..4], val, .little);
    }

    fn randomPgno(b: *Bench) u32 {
        return b.rng.random().intRangeAtMost(u32, 1, n_pages);
    }

    /// `k` distinct pages in write order for `pattern`.
    fn pagesFor(b: *Bench, pattern: Pattern, k: u32, out: *std.ArrayList(u32), seen: *std.AutoHashMapUnmanaged(u32, void)) !void {
        out.clearRetainingCapacity();
        seen.clearRetainingCapacity();
        const add = struct {
            fn f(bb: *Bench, o: *std.ArrayList(u32), s: *std.AutoHashMapUnmanaged(u32, void), p: u32) !bool {
                if ((try s.getOrPut(bb.arena, p)).found_existing) return false;
                try o.append(bb.arena, p);
                return true;
            }
        }.f;
        switch (pattern) {
            .uniform => while (out.items.len < k) {
                _ = try add(b, out, seen, b.randomPgno());
            },
            .clustered => {
                _ = try add(b, out, seen, 1);
                const run_len: u32 = if (k > 4) k - 4 else 0;
                const inner: u32 = k - 1 - run_len;
                // The run first (reserved), then inner pages outside it, then order.
                const start = b.rng.random().intRangeAtMost(u32, 2, n_pages - run_len);
                var run: std.ArrayList(u32) = .empty;
                for (0..run_len) |i| _ = try add(b, &run, seen, start + @as(u32, @intCast(i)));
                while (out.items.len < 1 + inner) _ = try add(b, out, seen, b.randomPgno());
                try out.appendSlice(b.arena, run.items);
                // The run may have collided with page 1 only if start <= 1, which it cannot.
                std.debug.assert(out.items.len == k);
            },
        }
    }

    // --- sections --------------------------------------------------------------------

    fn timerOverhead(b: *Bench) !void {
        const n = 10_000;
        const samples = try b.arena.alloc(f64, n);
        for (samples) |*s| {
            const t0 = b.now();
            const t1 = b.now();
            s.* = elapsed(t0, t1);
        }
        var resolution: f64 = std.math.inf(f64);
        for (samples) |s| if (s > 0) {
            resolution = @min(resolution, s);
        };
        b.timer_resolution_ns = if (std.math.isInf(resolution)) 0 else resolution;
        const s = summarize(samples);
        b.timer_overhead_ns = s.median;
        try b.emitTimes(.{ .section = "timer", .name = "timer overhead (pair of reads)", .batch = 1, .note = try std.fmt.allocPrint(b.arena, "resolution {d:.1} ns: smallest non-zero difference", .{b.timer_resolution_ns}) }, samples);
    }

    fn buildBase(b: *Bench, scenario: Scenario) !Overlay {
        var base = try Overlay.init(b.alloc, page_size, n_pages);
        if (scenario == .empty) return base;
        const live0 = b.counting.liveBytes();
        const rss0 = readRss(b.io);
        const t0 = b.now();
        for (1..n_pages + 1) |p| {
            b.fillPage(@intCast(p));
            try base.put(@intCast(p), &b.page);
        }
        const t1 = b.now();
        const st = base.stats();
        const rss1 = readRss(b.io);
        const total = b.counting.liveBytes() - live0;
        var samples = [_]f64{elapsed(t0, t1) / n_pages};
        try b.emitTimes(.{
            .section = "build",
            .name = "load all pages into base overlay",
            .scenario = scenario,
            .batch = n_pages,
            .bytes = @floatFromInt(total),
            .node_bytes = @floatFromInt(st.node_bytes_owned + st.node_bytes_shared),
            .page_bytes = @floatFromInt(st.page_bytes_owned + st.page_bytes_shared),
            .rss_bytes = if (rss0 != null and rss1 != null) @floatFromInt(rss1.?.resident -| rss0.?.resident) else null,
            .footprint_bytes = if (rss0 != null and rss1 != null) @floatFromInt(rss1.?.footprint -| rss0.?.footprint) else null,
            .count = st.nodes(),
            .note = "bytes for the whole structure; count = nodes",
        }, &samples);
        return base;
    }

    /// Overlay.fork from the owner thread: create `n` forks, then release them.
    fn forkTimes(b: *Bench, scenario: Scenario, base: *Overlay) !void {
        const forks = try b.arena.alloc(Overlay, 1000);
        for ([_]u32{ 1, 100, 1000 }) |n| {
            const samples = try b.arena.alloc(f64, b.reps(201));
            const rel = try b.arena.alloc(f64, samples.len);
            const warmup = 5;
            for (0..samples.len + warmup) |i| {
                const t0 = b.now();
                for (forks[0..n]) |*f| f.* = base.fork();
                const t1 = b.now();
                for (forks[0..n]) |*f| f.deinit();
                const t2 = b.now();
                if (i >= warmup) {
                    samples[i - warmup] = elapsed(t0, t1) / @as(f64, @floatFromInt(n));
                    rel[i - warmup] = elapsed(t1, t2) / @as(f64, @floatFromInt(n));
                }
            }
            try b.emitTimes(.{ .section = "fork", .name = "Overlay.fork (owner thread)", .scenario = scenario, .batch = n }, samples);
            try b.emitTimes(.{ .section = "fork", .name = "release fork (deinit, unwritten)", .scenario = scenario, .batch = n }, rel);
        }
    }

    /// First write to a page after a fork (path copy + new page) vs a repeated
    /// write to the same page (in place). A sample is `write_batch` forks of the
    /// snapshot (untimed), one first write into each at a random page (timed), then
    /// the same writes again (timed). The timer ticks in ~42 ns steps on macOS, so
    /// single operations are not timed one by one.
    fn writeTimes(b: *Bench, scenario: Scenario, snap: *const pt.Snapshot) !void {
        const batch = 100;
        const n = b.reps(201);
        const warmup = 5;
        const first = try b.arena.alloc(f64, n);
        const again = try b.arena.alloc(f64, n);
        const first_mut = try b.arena.alloc(f64, n);
        const again_mut = try b.arena.alloc(f64, n);
        var forks: [batch]Overlay = undefined;
        var pgnos: [batch]u32 = undefined;
        const per: f64 = batch;
        for (0..n + warmup) |i| {
            for (&pgnos) |*p| p.* = b.randomPgno();
            b.fillPage(@intCast(i | 0x8000_0000));
            for (&forks) |*f| f.* = snap.fork();
            const t0 = b.now();
            for (&forks, pgnos) |*f, p| try f.put(p, &b.page);
            const t1 = b.now();
            for (&forks, pgnos) |*f, p| try f.put(p, &b.page);
            const t2 = b.now();
            for (&forks) |*f| f.deinit();
            // getMut: a page the fork does not hold yet, then the same page again.
            for (&forks) |*f| f.* = snap.fork();
            var acc: usize = 0;
            const t3 = b.now();
            for (&forks, pgnos) |*f, p| {
                const m = try f.getMut(p);
                m.data[17] +%= 1;
            }
            const t4 = b.now();
            for (&forks, pgnos) |*f, p| {
                const m = try f.getMut(p);
                m.data[18] +%= 1;
                acc +%= @intFromPtr(m.data.ptr);
            }
            const t5 = b.now();
            std.mem.doNotOptimizeAway(acc);
            for (&forks) |*f| f.deinit();
            if (i >= warmup) {
                first[i - warmup] = elapsed(t0, t1) / per;
                again[i - warmup] = elapsed(t1, t2) / per;
                first_mut[i - warmup] = elapsed(t3, t4) / per;
                again_mut[i - warmup] = elapsed(t4, t5) / per;
            }
        }
        try b.emitTimes(.{ .section = "write", .name = "first put after fork", .scenario = scenario, .batch = batch, .note = "one page per fork, 100 forks per sample" }, first);
        try b.emitTimes(.{ .section = "write", .name = "repeated put, same page", .scenario = scenario, .batch = batch }, again);
        try b.emitTimes(.{ .section = "write", .name = "first getMut after fork", .scenario = scenario, .batch = batch, .note = "loaded: copies the 4 KiB page; empty: new page, caller fills" }, first_mut);
        try b.emitTimes(.{ .section = "write", .name = "repeated getMut, same page", .scenario = scenario, .batch = batch }, again_mut);
    }

    fn getTimes(b: *Bench, scenario: Scenario, name: []const u8, ov: *const Overlay, pgnos: []const u32, pattern: ?Pattern, k: ?u32) !void {
        const batch = pgnos.len;
        const samples = try b.arena.alloc(f64, b.reps(201));
        const warmup = 5;
        var acc: usize = 0;
        for (0..samples.len + warmup) |i| {
            const t0 = b.now();
            for (pgnos) |p| {
                switch (ov.get(p)) {
                    .page => |d| acc +%= @intFromPtr(d.ptr),
                    else => |tag| acc +%= @backingInt(tag),
                }
            }
            const t1 = b.now();
            std.mem.doNotOptimizeAway(acc);
            if (i >= warmup) samples[i - warmup] = elapsed(t0, t1) / @as(f64, @floatFromInt(batch));
        }
        b.sink +%= acc;
        try b.emitTimes(.{ .section = "get", .name = name, .scenario = scenario, .pattern = pattern, .k = k, .batch = @intCast(batch) }, samples);
    }

    const DiffCount = struct {
        fn onPage(n: *usize, _: pt.DiffEntry) anyerror!void {
            n.* += 1;
        }
    };

    fn diffTimes(b: *Bench, scenario: Scenario, pattern: Pattern, k: u32, name: []const u8, x: *const Overlay, y: *const Overlay) !void {
        const samples = try b.arena.alloc(f64, b.reps(51));
        const warmup = 3;
        var reported: usize = 0;
        for (0..samples.len + warmup) |i| {
            var n: usize = 0;
            const t0 = b.now();
            const summary = try Overlay.diff(x, y, &n, DiffCount.onPage);
            const t1 = b.now();
            std.mem.doNotOptimizeAway(summary.reported);
            reported = n;
            if (i >= warmup) samples[i - warmup] = elapsed(t0, t1);
        }
        try b.emitTimes(.{ .section = "diff", .name = name, .scenario = scenario, .pattern = pattern, .k = k, .batch = 1, .count = reported, .note = "count = pages reported" }, samples);
    }

    /// For each pattern and k: fork `forks_per_config` times, write k distinct
    /// pages into each; memory per fork, time per write, then diff and get.
    fn memoryAndDiff(b: *Bench, scenario: Scenario, snap: *const pt.Snapshot) !void {
        var pages: std.ArrayList(u32) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var forks: [forks_per_config]Overlay = undefined;
        var fork_pages: [forks_per_config][]u32 = undefined;
        for (std.enums.values(Pattern)) |pattern| {
            for (ks) |k| {
                const write_ns = try b.arena.alloc(f64, forks_per_config);
                const live0 = b.counting.liveBytes();
                const rss0 = readRss(b.io);
                for (&forks, &fork_pages, 0..) |*f, *fp, i| {
                    try b.pagesFor(pattern, k, &pages, &seen);
                    fp.* = try b.arena.dupe(u32, pages.items);
                    f.* = snap.fork();
                    const t0 = b.now();
                    // Content differs from the base and between forks, so diff reports them.
                    b.fillPage(0x4000_0000 | @as(u32, @intCast(i)));
                    for (pages.items) |p| try f.put(p, &b.page);
                    const t1 = b.now();
                    write_ns[i] = elapsed(t0, t1) / @as(f64, @floatFromInt(k));
                }
                const rss1 = readRss(b.io);
                const per_fork = @as(f64, @floatFromInt(b.counting.liveBytes() - live0)) / forks_per_config;
                // Exact split for one fork: everything it owns exclusively.
                var node_sum: usize = 0;
                var page_sum: usize = 0;
                for (&forks) |*f| {
                    const st = f.stats();
                    node_sum += st.node_bytes_owned;
                    page_sum += st.page_bytes_owned;
                }
                try b.emit(.{
                    .section = "memory",
                    .name = "per fork after k writes",
                    .scenario = scenario,
                    .pattern = pattern,
                    .k = k,
                    .bytes = per_fork,
                    .node_bytes = @as(f64, @floatFromInt(node_sum)) / forks_per_config,
                    .page_bytes = @as(f64, @floatFromInt(page_sum)) / forks_per_config,
                    .rss_bytes = if (rss0 != null and rss1 != null) @as(f64, @floatFromInt(rss1.?.resident -| rss0.?.resident)) / forks_per_config else null,
                    .footprint_bytes = if (rss0 != null and rss1 != null) @as(f64, @floatFromInt(rss1.?.footprint -| rss0.?.footprint)) / forks_per_config else null,
                    .count = forks_per_config,
                    .note = "count = forks averaged",
                });
                try b.emitTimes(.{ .section = "write", .name = "k distinct puts into a fresh fork", .scenario = scenario, .pattern = pattern, .k = k, .batch = k }, write_ns);

                if (k == 100 or k == 1000) {
                    try b.diffTimes(scenario, pattern, k, "diff(snapshot, fork)", snap.overlay(), &forks[0]);
                    try b.diffTimes(scenario, pattern, k, "diff(fork, fork), both written", &forks[0], &forks[1]);
                }
                if (k == 1000) {
                    // get on a fork with k written pages: hits on its pages, misses elsewhere.
                    const hits = try b.arena.alloc(u32, 1000);
                    const misses = try b.arena.alloc(u32, 1000);
                    for (hits) |*h| h.* = fork_pages[0][b.rng.random().uintLessThan(usize, k)];
                    for (misses) |*m| {
                        m.* = b.randomPgno();
                        while (std.mem.indexOfScalar(u32, fork_pages[0], m.*) != null) m.* = b.randomPgno();
                    }
                    try b.getTimes(scenario, "get hit (page written by the fork)", &forks[0], hits, pattern, k);
                    try b.getTimes(scenario, if (scenario == .loaded) "get hit (page shared from base)" else "get miss (served by base file)", &forks[0], misses, pattern, k);
                }
                for (&forks) |*f| f.deinit();
            }
        }
    }

    // --- concurrent fork of one snapshot ------------------------------------------------

    const ForkWorker = struct {
        b: *const Bench,
        snap: *const pt.Snapshot,
        go: *std.atomic.Value(u32),
        ready: *std.atomic.Value(u32),
        done: *std.atomic.Value(u32),
        forks: []Overlay,
        fork_lat: []f64,
        rel_lat: []f64,
        end_fork: i96 = 0,
        end_release: i96 = 0,

        const lat_batch = 100;

        fn waitGo(w: *ForkWorker, phase: u32) void {
            var spins: usize = 0;
            while (w.go.load(.acquire) < phase) {
                std.atomic.spinLoopHint();
                spins += 1;
                if (spins % 1024 == 0) std.Thread.yield() catch {};
            }
        }

        fn run(w: *ForkWorker) void {
            _ = w.ready.fetchAdd(1, .release);
            w.waitGo(1);
            var i: usize = 0;
            var bi: usize = 0;
            while (i < w.forks.len) : (bi += 1) {
                const end = @min(i + lat_batch, w.forks.len);
                const t0 = w.b.now();
                for (w.forks[i..end]) |*f| f.* = w.snap.fork();
                const t1 = w.b.now();
                w.fork_lat[bi] = elapsed(t0, t1) / @as(f64, @floatFromInt(end - i));
                i = end;
            }
            w.end_fork = w.b.now();
            _ = w.done.fetchAdd(1, .release);
            w.waitGo(2);
            i = 0;
            bi = 0;
            while (i < w.forks.len) : (bi += 1) {
                const end = @min(i + lat_batch, w.forks.len);
                const t0 = w.b.now();
                for (w.forks[i..end]) |*f| f.deinit();
                const t1 = w.b.now();
                w.rel_lat[bi] = elapsed(t0, t1) / @as(f64, @floatFromInt(end - i));
                i = end;
            }
            w.end_release = w.b.now();
        }
    };

    fn concurrentFork(b: *Bench, snap: *const pt.Snapshot) !void {
        for ([_]u32{ 1000, 100_000 }) |total| {
            for ([_]u32{ 1, 4, 8 }) |threads| {
                const rounds = b.reps(if (total <= 1000) 51 else 11);
                const per_thread = total / threads;
                const batches_per_thread = (per_thread + ForkWorker.lat_batch - 1) / ForkWorker.lat_batch;
                const forks = try b.arena.alloc(Overlay, per_thread * threads);
                const fork_lat = try b.arena.alloc(f64, batches_per_thread * threads * rounds);
                const rel_lat = try b.arena.alloc(f64, batches_per_thread * threads * rounds);
                const wall_fork = try b.arena.alloc(f64, rounds);
                const wall_rel = try b.arena.alloc(f64, rounds);
                for (0..rounds + 1) |round| {
                    const warm = round == 0;
                    var go: std.atomic.Value(u32) = .init(0);
                    var ready: std.atomic.Value(u32) = .init(0);
                    var done: std.atomic.Value(u32) = .init(0);
                    var workers: [8]ForkWorker = undefined;
                    var handles: [8]std.Thread = undefined;
                    const r = if (warm) 0 else round - 1;
                    for (0..threads) |t| {
                        const lat_off = (r * threads + t) * batches_per_thread;
                        workers[t] = .{
                            .b = b,
                            .snap = snap,
                            .go = &go,
                            .ready = &ready,
                            .done = &done,
                            .forks = forks[t * per_thread ..][0..per_thread],
                            .fork_lat = fork_lat[lat_off..][0..batches_per_thread],
                            .rel_lat = rel_lat[lat_off..][0..batches_per_thread],
                        };
                        handles[t] = try std.Thread.spawn(.{}, ForkWorker.run, .{&workers[t]});
                    }
                    while (ready.load(.acquire) < threads) std.Thread.yield() catch {};
                    const t_fork = b.now();
                    go.store(1, .release);
                    while (done.load(.acquire) < threads) std.Thread.yield() catch {};
                    const t_rel = b.now();
                    go.store(2, .release);
                    for (handles[0..threads]) |h| h.join();
                    if (warm) continue;
                    var end_fork: i96 = 0;
                    var end_rel: i96 = 0;
                    for (workers[0..threads]) |w| {
                        end_fork = @max(end_fork, w.end_fork);
                        end_rel = @max(end_rel, w.end_release);
                    }
                    wall_fork[r] = elapsed(t_fork, end_fork);
                    wall_rel[r] = elapsed(t_rel, end_rel);
                }
                const wf = summarize(wall_fork);
                const wr = summarize(wall_rel);
                var rec: Record = .{ .section = "mt-fork", .name = "Snapshot.fork, total forks over T threads", .threads = threads, .batch = ForkWorker.lat_batch, .count = total, .note = "per-fork latency from batches of 100 forks; wall = median over rounds; n = total forks" };
                rec.wall_ns = wf.median;
                try b.emitTimes(rec, fork_lat);
                rec.name = "release those forks concurrently";
                rec.wall_ns = wr.median;
                try b.emitTimes(rec, rel_lat);
            }
        }
    }

    // --- baselines ---------------------------------------------------------------------

    fn hashMapClone(b: *Bench, entries: u32, label: []const u8) !void {
        var map: std.AutoHashMap(u32, usize) = .init(b.alloc);
        defer map.deinit();
        try map.ensureTotalCapacity(entries);
        for (0..entries) |i| map.putAssumeCapacity(@intCast(i + 1), 0x1000 * (i + 1));
        const samples = try b.arena.alloc(f64, b.reps(31));
        const warmup = 2;
        var bytes: usize = 0;
        for (0..samples.len + warmup) |i| {
            const live0 = b.counting.liveBytes();
            const t0 = b.now();
            var copy = try map.clone();
            const t1 = b.now();
            bytes = b.counting.liveBytes() - live0;
            std.mem.doNotOptimizeAway(copy.count());
            copy.deinit();
            if (i >= warmup) samples[i - warmup] = elapsed(t0, t1);
        }
        try b.emitTimes(.{ .section = "baseline", .name = label, .batch = 1, .bytes = @floatFromInt(bytes), .count = entries, .note = "AutoHashMap(u32, usize).clone; pointers only, pages not copied or retained" }, samples);
    }

    fn memcpyBaseline(b: *Bench) !void {
        const size: usize = @as(usize, n_pages) * page_size;
        const src = try b.alloc.alloc(u8, size);
        defer b.alloc.free(src);
        @memset(src, 0x5a);
        {
            const dst = try b.alloc.alloc(u8, size);
            defer b.alloc.free(dst);
            @memset(dst, 0);
            const samples = try b.arena.alloc(f64, b.reps(11));
            for (0..samples.len + 1) |i| {
                const t0 = b.now();
                @memcpy(dst, src);
                const t1 = b.now();
                std.mem.doNotOptimizeAway(dst[size / 2]);
                if (i >= 1) samples[i - 1] = elapsed(t0, t1);
            }
            try b.emitTimes(.{ .section = "baseline", .name = "memcpy 1 GiB (pre-faulted target)", .batch = 1, .bytes = @floatFromInt(size) }, samples);
        }
        {
            const samples = try b.arena.alloc(f64, b.reps(5));
            for (0..samples.len + 1) |i| {
                const t0 = b.now();
                const dst = try b.alloc.alloc(u8, size);
                @memcpy(dst, src);
                const t1 = b.now();
                std.mem.doNotOptimizeAway(dst[size / 2]);
                b.alloc.free(dst);
                if (i >= 1) samples[i - 1] = elapsed(t0, t1);
            }
            try b.emitTimes(.{ .section = "baseline", .name = "alloc + memcpy 1 GiB (fresh target)", .batch = 1, .bytes = @floatFromInt(size), .note = "proxy for backup API / deserialize" }, samples);
        }
    }

    fn scenarioRun(b: *Bench, scenario: Scenario) !void {
        var base = try b.buildBase(scenario);
        try b.forkTimes(scenario, &base);
        var snap = base.freeze();
        defer snap.deinit();
        base.deinit();
        try b.writeTimes(scenario, &snap);
        if (scenario == .loaded) {
            const pg = try b.arena.alloc(u32, 1000);
            for (pg) |*p| p.* = b.randomPgno();
            try b.getTimes(scenario, "get hit (random page of 1 GiB tree)", snap.overlay(), pg, null, null);
        } else {
            const pg = try b.arena.alloc(u32, 1000);
            for (pg) |*p| p.* = b.randomPgno();
            try b.getTimes(scenario, "get miss (empty overlay)", snap.overlay(), pg, null, null);
        }
        try b.memoryAndDiff(scenario, &snap);
        if (scenario == .loaded) try b.concurrentFork(&snap);
    }
};

// --- JSON output ---------------------------------------------------------------------------

fn writeJsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeJson(w: *Io.Writer, meta: anytype, records: []const Record) !void {
    try w.writeAll("{\n  \"meta\": {");
    inline for (@typeInfo(@TypeOf(meta)).@"struct".field_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\n    \"{s}\": ", .{name});
        try writeValue(w, @field(meta, name));
    }
    try w.writeAll("\n  },\n  \"results\": [");
    for (records, 0..) |r, ri| {
        if (ri > 0) try w.writeAll(",");
        try w.writeAll("\n    {");
        var first = true;
        const info = @typeInfo(Record).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            const v = @field(r, name);
            const present = if (@typeInfo(T) == .optional) v != null else true;
            if (present) {
                if (!first) try w.writeAll(", ");
                first = false;
                try w.print("\"{s}\": ", .{name});
                if (@typeInfo(T) == .optional) try writeValue(w, v.?) else try writeValue(w, v);
            }
        }
        try w.writeAll("}");
    }
    try w.writeAll("\n  ]\n}\n");
}

fn writeValue(w: *Io.Writer, v: anytype) !void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .pointer => try writeJsonString(w, v),
        .@"enum" => try writeJsonString(w, @tagName(v)),
        .float => try w.print("{d:.3}", .{v}),
        .int, .comptime_int => try w.print("{d}", .{v}),
        .bool => try w.writeAll(if (v) "true" else "false"),
        else => @compileError("unsupported JSON value " ++ @typeName(T)),
    }
}

// --- main ----------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var kind: AllocatorKind = .c;
    var out_dir: ?[]const u8 = null;
    var quick = false;
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--quick")) {
            quick = true;
        } else if (std.mem.eql(u8, arg, "--allocator")) {
            const v = args.next() orelse return error.MissingAllocator;
            kind = std.meta.stringToEnum(AllocatorKind, v) orelse return error.UnknownAllocator;
        } else if (std.mem.eql(u8, arg, "--out")) {
            out_dir = args.next() orelse return error.MissingOutDir;
        } else return error.UnknownArgument;
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const backing: Allocator = switch (kind) {
        .c => std.heap.c_allocator,
        .smp => std.heap.smp_allocator,
    };
    const allocator_name: []const u8 = switch (kind) {
        .c => "c_allocator",
        .smp => "smp_allocator",
    };
    var counting: Counting = .init(backing);
    const sys = try sysInfo(io, arena);
    const started = Io.Timestamp.now(io, .real).toNanoseconds();

    try out.print(
        \\pagetable benchmark: zig {s}, {s} {s} {s}, {s} ({d} cores, {d} MiB RAM, VM page {d} B)
        \\allocator: {s} (wrapped by a counting allocator), mode {t}{s}
        \\database: {d} pages x {d} B = {d} MiB; {d} forks per memory config
        \\
    , .{
        builtin.zig_version_string, sys.sysname,               sys.release,                   sys.machine,
        sys.cpu,                    sys.cores,                 sys.mem_total / (1024 * 1024), sys.vm_page_size,
        allocator_name,             builtin.mode,              if (quick) ", QUICK" else "",  n_pages,
        page_size,                  n_pages * page_size >> 20, forks_per_config,
    });

    var b: Bench = .{
        .io = io,
        .arena = arena,
        .counting = &counting,
        .alloc = counting.allocator(),
        .out = out,
        .rng = .init(0x7061_6765_7461_626c),
        .quick = quick,
    };
    @memset(&b.page, 0x42);

    try b.timerOverhead();
    try b.scenarioRun(.loaded);
    try b.scenarioRun(.empty);
    try b.hashMapClone(n_pages, "full map copy, 262144 entries (loaded)");
    try b.hashMapClone(1000, "full map copy, 1000 entries (k=1000)");
    try b.memcpyBaseline();
    if (counting.liveBytes() != 0) {
        try out.print("LEAK: {d} bytes still allocated\n", .{counting.liveBytes()});
        return error.Leak;
    }
    std.mem.doNotOptimizeAway(b.sink);

    if (out_dir) |dir_path| {
        const meta = .{
            .zig_version = builtin.zig_version_string,
            .os = sys.sysname,
            .os_release = sys.release,
            .arch = sys.machine,
            .cpu = sys.cpu,
            .cores = sys.cores,
            .mem_total_bytes = sys.mem_total,
            .vm_page_size = sys.vm_page_size,
            .allocator = allocator_name,
            .build_mode = @tagName(builtin.mode),
            .quick = quick,
            .db_pages = n_pages,
            .page_size = page_size,
            .forks_per_memory_config = @as(u32, forks_per_config),
            .timer_overhead_ns = b.timer_overhead_ns,
            .timer_resolution_ns = b.timer_resolution_ns,
            .unix_time_ns = started,
            .units = "times: ns per operation (batch = operations per timed sample); bytes: per fork unless noted",
        };
        var json: Io.Writer.Allocating = .init(arena);
        try writeJson(&json.writer, meta, b.records.items);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, dir_path);
        const name = try std.fmt.allocPrint(arena, "{s}/pagetable-{s}-{s}-{s}{s}.json", .{
            dir_path, sys.sysname, sys.machine, @tagName(kind), if (quick) "-quick" else "",
        });
        try cwd.writeFile(io, .{ .sub_path = name, .data = json.written() });
        try out.print("results written to {s}\n", .{name});
    }
    try out.flush();
}
