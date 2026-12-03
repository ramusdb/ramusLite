//! Persistent page table ("overlay") for a branching SQLite VFS.
//!
//! An `Overlay` maps SQLite page numbers to page buffers that a branch has written.
//! Pages the overlay does not hold are read from the shared, read-only base file.
//! Forking an overlay is O(1): the fork shares the whole tree and takes one
//! reference to its root. Writes copy only the path from the root to the page that
//! is not exclusively owned (path copying); everything else stays shared.
//!
//! ## Structure: a bitmap-compressed radix tree (a HAMT without hashing)
//! The key is `idx = pgno - 1`, consumed 6 bits per level from the most significant
//! level down, so iteration is in ascending page order and there are no collisions.
//!   * `Node` = `{refs, cap, bitmap: u64}` followed by `cap` child pointers in the
//!     same allocation. Bit `d` of `bitmap` set = the child for digit `d` exists;
//!     children are stored densely in digit order, child index =
//!     `@popCount(bitmap & (bit - 1))`. `cap >= @popCount(bitmap)` (truncation shrinks
//!     exclusively owned nodes in place and keeps their capacity).
//!   * The tree height is dynamic, as in Clojure's persistent vector: the root's
//!     `shift` is the bit position of its digit. Nodes with `shift == 0` hold
//!     `*Page` children; all other nodes hold `*Node` children. All pages are at
//!     the same depth, so no tagged pointers are needed. A 32-bit `idx` needs at
//!     most 6 levels (`shift` 30); 2^18 pages need 3.
//!   * `Page` = `{refs, data}`: a small header plus a separately allocated buffer of
//!     exactly `page_size` bytes, aligned to `min(page_size, 4096)`. A header placed
//!     in front of a 4096-aligned buffer would cost a whole extra page with most
//!     allocators.
//!
//! ## Canonical form (an invariant; `verify` checks it)
//!   * No node is empty (`bitmap != 0`); an empty tree is `root == null, shift == 0`.
//!   * The height is minimal: if `shift > 0` the root has a child with digit > 0.
//!   * Every page in the tree has `pgno <= page_count`.
//! So the shape is a function of the set of keys. `diff` relies on this when it
//! compares subtrees by pointer and aligns trees of different heights.
//!
//! ## Ownership and copy-on-write
//! `refs` of a node counts the parent slots pointing at it plus the overlays whose
//! root it is; `refs` of a page counts the leaf-node slots pointing at it. A writer
//! may modify a node in place iff every node from the root down to it has
//! `refs == 1` (checked top down, like RamusDB's `setConsuming`): the root with
//! `refs == 1` has no other overlay holding it, and a child with `refs == 1` has no
//! other parent, so nobody else can reach it. No separate "created after the last
//! fork" tag is needed: after `fork` the root has `refs == 2`, so the first write
//! copies the path; the copies have `refs == 1`, so later writes on that path copy
//! nothing. When a fork is released the remaining owner regains in-place ownership.
//! A page is overwritten in place iff its path is exclusive and its own `refs == 1`.
//!
//! From the first shared node down, the path is copied: the copy takes a reference
//! to every child except the one on the path (which is replaced by its own copy),
//! and the reference the parent held to the old shared node is dropped at the very
//! end, after all reading from the old subtree is done.
//!
//! ## Threads: single-owner overlays, shared snapshots
//! An `Overlay` is single-owner: one thread at a time may call any of its methods,
//! `fork` included (`fork` reads the root and, in Debug builds, the overlay's
//! guard state, and in-place writes rely on `refs == 1` meaning "nobody else can
//! reach this"). Different overlays, even ones that share structure, may be used
//! by different threads concurrently.
//! To fork one branch from many threads, publish it as a `Snapshot`
//! (`Overlay.freeze`): an immutable handle whose `fork` and `get` may be called
//! concurrently from any thread. `Snapshot.fork` is one atomic increment.
//! `Snapshot.deinit` must not race with the snapshot's own `fork`/`get` (the
//! caller ensures they are finished), but may race with anything done to the
//! overlays forked from it; the last reference to a node or page may be dropped
//! by any thread.
//!
//! ## Reference counts and memory ordering
//! Each branch has a single writer; different branches run in different threads.
//!   * retain: `fetchAdd(1, .monotonic)`. The caller already holds a reference, so
//!     the object is alive; no ordering is needed to publish anything.
//!   * release: `fetchSub(1, .release)`; if it was the last reference, an
//!     `.acquire` load of the same counter makes every other thread's earlier
//!     accesses (which happened before their release decrements) happen-before the
//!     free. Zig 0.17 has no `@fence`; this load is its documented replacement and
//!     ThreadSanitizer understands it.
//!   * uniqueness check: `load(.acquire) == 1`, as Rust's `Arc::get_mut`. It pairs
//!     with the release decrement of a thread that just dropped the other
//!     reference, so that thread's reads of the node happen-before our writes.
//!     A count of 1 cannot rise concurrently: only a holder can retain, and the
//!     only holder is the current writer. (A `Snapshot` retains concurrently, but
//!     it holds a reference itself, so a node it can reach never has `refs == 1`
//!     on any writer's exclusive path.)
//! Reads (`get`, iteration, `diff`) touch no reference counts.
//!
//! ## Truncation and what `get` returns
//! The overlay keeps two numbers besides the tree:
//!   * `page_count`: the branch's logical database size in pages (xFileSize).
//!   * `base_limit`: the number of leading pages that may still come from the base
//!     file: initially the base file's page count, lowered by every truncation and
//!     never raised. Without it, truncating and then growing again would make stale
//!     base pages visible again.
//! `get(pgno)` is then one of
//!   * `.page`: the overlay holds the page;
//!   * `.eof`:  `pgno > page_count` (the VFS reports a short read);
//!   * `.base`: `pgno <= base_limit` (read it from the base file);
//!   * `.zero`: a hole left by truncate-then-extend (the VFS returns zeros).
//! `base_limit <= page_count` always holds.
//!
//! ## Failure atomicity
//! Every mutating operation walks first (read-only), then makes all allocations,
//! then applies changes that cannot fail. On `error.OutOfMemory` the overlay is
//! unchanged and nothing leaks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

pub const Pgno = u32;

/// SQLite's largest page number.
pub const max_pgno: Pgno = 4294967294;
pub const min_page_size: u32 = 512;
pub const max_page_size: u32 = 65536;

pub const Error = Allocator.Error || error{
    /// `pgno` is 0 or greater than `max_pgno`.
    InvalidPgno,
    /// `put` was given a buffer whose length is not the page size.
    InvalidPageSize,
};

/// Debug-only guard against use of a `getMut` buffer after a fork (see `MutPage`).
const debug_checks = std.debug.runtime_safety;

/// Test builds count which code paths ran, so the model test can assert that random
/// operations reach every structural case (see `pagetable_test.zig`).
pub const CoveragePoint = enum {
    write_page_in_place,
    write_slot_insert,
    write_node_grow,
    write_node_copy,
    write_shared_page_under_owned_leaf,
    write_fresh_tree,
    write_grow_height,
    cut_whole_tree,
    cut_owned_node,
    cut_copy_node,
    cut_copy_empty,
    cut_remove_empty_node,
    lower_height_owned_root,
    lower_height_shared_root,
};
pub var coverage: if (@import("builtin").is_test) std.EnumArray(CoveragePoint, std.atomic.Value(usize)) else void =
    if (@import("builtin").is_test) .initFill(.init(0)) else {};

inline fn cover(comptime point: CoveragePoint) void {
    if (@import("builtin").is_test) _ = coverage.getPtr(point).fetchAdd(1, .monotonic);
}

const level_bits = 6;
const max_levels = 6; // ceil(32 / 6)
const page_buffer_max_align = 4096;

// --- nodes and pages ---------------------------------------------------------------

const Node = struct {
    refs: std.atomic.Value(u32),
    /// Number of child slots allocated after the header.
    cap: u32,
    bitmap: u64,

    const header_size = @sizeOf(Node);
    comptime {
        assert(header_size % @alignOf(*anyopaque) == 0);
    }

    fn byteSize(cap: u32) usize {
        return header_size + @as(usize, cap) * @sizeOf(*anyopaque);
    }

    fn kids(node: *const Node) [*]*anyopaque {
        const base: [*]u8 = @ptrCast(@constCast(node));
        return @ptrCast(@alignCast(base + header_size));
    }

    fn count(node: *const Node) u32 {
        return @popCount(node.bitmap);
    }

    fn child(node: *const Node, pos: u32) *Node {
        return @ptrCast(@alignCast(node.kids()[pos]));
    }

    fn page(node: *const Node, pos: u32) *Page {
        return @ptrCast(@alignCast(node.kids()[pos]));
    }
};

const Page = struct {
    refs: std.atomic.Value(u32),
    data: [*]u8,
};

fn bitOf(d: u6) u64 {
    return @as(u64, 1) << d;
}

/// Bits of digits `0..d` inclusive.
fn maskUpTo(d: u6) u64 {
    return if (d == 63) std.math.maxInt(u64) else (@as(u64, 1) << (d + 1)) - 1;
}

fn digit(idx: u32, shift: u6) u6 {
    return @truncate(@as(u64, idx) >> shift);
}

/// True if a tree whose root has `shift` can hold `idx`.
fn fits(idx: u32, shift: u6) bool {
    return (@as(u64, idx) >> (shift + level_bits)) == 0;
}

/// The smallest root shift that can hold `idx`.
fn minShift(idx: u32) u6 {
    var s: u6 = 0;
    while (!fits(idx, s)) s += level_bits;
    return s;
}

fn refOverflow() noreturn {
    @panic("pagetable: reference count overflow");
}

fn retainNode(node: *Node) void {
    if (node.refs.fetchAdd(1, .monotonic) == std.math.maxInt(u32)) refOverflow();
}

fn retainPage(page: *Page) void {
    if (page.refs.fetchAdd(1, .monotonic) == std.math.maxInt(u32)) refOverflow();
}

/// Retains the child in slot `pos` of a node at `shift`.
fn retainKid(node: *const Node, pos: u32, shift: u6) void {
    if (shift == 0) retainPage(node.page(pos)) else retainNode(node.child(pos));
}

fn isExclusive(refs: *const std.atomic.Value(u32)) bool {
    return refs.load(.acquire) == 1;
}

// --- public types ------------------------------------------------------------------

/// What `get` found. See the module documentation.
pub const Lookup = union(enum) {
    page: []const u8,
    base,
    zero,
    eof,

    pub fn eql(a: Lookup, b: Lookup) bool {
        return switch (a) {
            .page => |pa| switch (b) {
                .page => |pb| pa.ptr == pb.ptr or std.mem.eql(u8, pa, pb),
                else => false,
            },
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }
};

/// What a page that `getMut` had to create would have read as before the write:
/// the caller fills the new buffer accordingly (`base`: copy from the base file,
/// `zero`/`eof`: zeros, or whatever the caller is about to overwrite it with).
pub const Prior = enum { base, zero, eof };

/// A writable page returned by `getMut`.
///
/// Lifetime rule: `data` is valid only until the next operation on the same
/// overlay that changes anything: `fork`, `put`, `getMut`, `truncate`, `deinit`.
/// In particular it must never be written after `fork`: the page is then shared
/// with the fork, and a write through `data` would change both branches. Call
/// `getMut` again instead (it copies the page once, then hands out the copy).
///
/// Debug builds enforce this: `Overlay.checkMut` asserts that no such operation
/// has happened since this `MutPage` was returned, and `fork` records a checksum
/// of the most recently handed-out page, which the overlay's next operation (or
/// `deinit`) verifies, panicking if the page was written through a stale slice.
pub const MutPage = struct {
    data: []u8,
    /// The page was not in the overlay: `data` is uninitialized (0xAA in Debug)
    /// and `prior` says what it read as before.
    created: bool,
    prior: ?Prior,
    gen: if (debug_checks) u64 else void,
};

pub const Stats = struct {
    /// Root to leaf, number of node levels (0 for an empty overlay).
    height: u32 = 0,
    /// Nodes and pages reachable only through nodes that this overlay owns
    /// exclusively (`refs == 1` all the way from the root), and the rest.
    nodes_owned: usize = 0,
    nodes_shared: usize = 0,
    node_bytes_owned: usize = 0,
    node_bytes_shared: usize = 0,
    pages_owned: usize = 0,
    pages_shared: usize = 0,
    /// Page header plus buffer.
    page_bytes_owned: usize = 0,
    page_bytes_shared: usize = 0,

    pub fn pages(s: Stats) usize {
        return s.pages_owned + s.pages_shared;
    }
    pub fn nodes(s: Stats) usize {
        return s.nodes_owned + s.nodes_shared;
    }
};

pub const DiffEntry = struct {
    pgno: Pgno,
    a: Lookup,
    b: Lookup,
};

pub const Bounds = struct {
    page_count: u32,
    base_limit: u32,
};

/// `diff` lists only pages that at least one overlay holds. Pages held by
/// neither may still differ because of the bounds (one branch truncated, or grew
/// with holes); the caller derives those ranges from these.
pub const DiffSummary = struct {
    a: Bounds,
    b: Bounds,
    /// Pages reported to the callback.
    reported: usize,
};

pub const IterEntry = struct {
    pgno: Pgno,
    data: []const u8,
};

const DebugState = if (debug_checks) struct {
    /// Bumped by every mutating operation; `MutPage.gen` must match it.
    gen: u64 = 0,
    /// The page handed out by the latest `getMut`, while no other operation has
    /// happened since.
    last_mut: ?*Page = null,
    /// Set by `fork` from `last_mut`: that page is now shared and must not
    /// change before this overlay's next operation verifies it.
    frozen: ?*Page = null,
    frozen_hash: u64 = 0,
} else struct {};

// --- the overlay ---------------------------------------------------------------------

pub const Overlay = struct {
    allocator: Allocator,
    page_size: u32,
    root: ?*Node,
    shift: u6,
    page_count: u32,
    base_limit: u32,
    debug: DebugState,

    /// An empty overlay over a base file of `base_pages` pages. `page_size` must be
    /// a power of two in 512...65536. Allocates nothing.
    pub fn init(allocator: Allocator, page_size: u32, base_pages: u32) Error!Overlay {
        if (page_size < min_page_size or page_size > max_page_size or !std.math.isPowerOfTwo(page_size))
            return error.InvalidPageSize;
        if (base_pages > max_pgno) return error.InvalidPgno;
        return .{
            .allocator = allocator,
            .page_size = page_size,
            .root = null,
            .shift = 0,
            .page_count = base_pages,
            .base_limit = base_pages,
            .debug = .{},
        };
    }

    /// Releases this overlay's reference to its tree. Everything no other overlay
    /// shares is freed now.
    pub fn deinit(self: *Overlay) void {
        _ = self.debugBeginOp();
        if (self.root) |r| self.releaseNode(r, self.shift);
        self.* = undefined;
    }

    /// A new overlay with exactly this overlay's contents. O(1): one reference count
    /// increment and no allocation. Both overlays may then be written independently
    /// (each by its own single writer, possibly in different threads).
    ///
    /// Only the overlay's owner thread may call this (an `Overlay` is single-owner).
    /// To fork from several threads, `freeze` the overlay into a `Snapshot`.
    ///
    /// Takes `*Overlay` (not `*const`) because forking ends the validity of any
    /// `MutPage` of this overlay (checked in Debug builds).
    pub fn fork(self: *Overlay) Overlay {
        const borrowed = self.debugBeginOp();
        if (debug_checks) {
            // The page of the latest getMut is shared from now on: freeze it.
            if (borrowed) |p| {
                self.debug.frozen = p;
                self.debug.frozen_hash = std.hash.Wyhash.hash(0, p.data[0..self.page_size]);
            }
        }
        if (self.root) |r| retainNode(r);
        var child = self.*;
        child.debug = .{};
        return child;
    }

    /// An immutable snapshot of this overlay's current contents, for forking it
    /// from several threads (see `Snapshot`). O(1), like `fork`: the snapshot holds
    /// its own reference, so this overlay stays valid and writable (its next
    /// write copies the path, as after `fork`). If the overlay is not needed any
    /// more, `deinit` it after freezing.
    pub fn freeze(self: *Overlay) Snapshot {
        return .{ .tree = self.fork() };
    }

    pub fn bounds(self: *const Overlay) Bounds {
        return .{ .page_count = self.page_count, .base_limit = self.base_limit };
    }

    /// The branch's current page. The slice is valid until the next mutating
    /// operation on this overlay. Allocates nothing and touches no reference count.
    pub fn get(self: *const Overlay, pgno: Pgno) Lookup {
        assert(pgno != 0);
        if (pgno > self.page_count) return .eof;
        if (self.find(pgno - 1)) |p| return .{ .page = p.data[0..self.page_size] };
        return if (pgno <= self.base_limit) .base else .zero;
    }

    /// True iff this overlay holds page `pgno` and owns it exclusively: the
    /// page and every node on its path have `refs == 1`, so `put`/`getMut` of
    /// it allocates nothing and frees nothing. Read-only, O(tree height), no
    /// allocation. Owner thread only (as every `Overlay` method). The answer
    /// may turn from false to true at any time (another holder releases its
    /// reference), never from true to false without an operation on this
    /// overlay.
    pub fn owns(self: *const Overlay, pgno: Pgno) bool {
        assert(pgno != 0);
        if (pgno > self.page_count) return false;
        const idx = pgno - 1;
        var node = self.root orelse return false;
        var s = self.shift;
        if (!fits(idx, s)) return false;
        while (true) {
            if (!isExclusive(&node.refs)) return false;
            const bit = bitOf(digit(idx, s));
            if (node.bitmap & bit == 0) return false;
            const pos: u32 = @popCount(node.bitmap & (bit - 1));
            if (s == 0) return isExclusive(&node.page(pos).refs);
            node = node.child(pos);
            s -= level_bits;
        }
    }

    /// The view of a page the tree does not hold.
    fn classify(self: *const Overlay, pgno: Pgno) Lookup {
        if (pgno > self.page_count) return .eof;
        return if (pgno <= self.base_limit) .base else .zero;
    }

    fn priorOf(self: *const Overlay, pgno: Pgno) Prior {
        return switch (self.classify(pgno)) {
            .eof => .eof,
            .base => .base,
            .zero => .zero,
            .page => unreachable,
        };
    }

    fn find(self: *const Overlay, idx: u32) ?*Page {
        var node = self.root orelse return null;
        var s = self.shift;
        if (!fits(idx, s)) return null;
        while (true) {
            const bit = bitOf(digit(idx, s));
            if (node.bitmap & bit == 0) return null;
            const pos: u32 = @popCount(node.bitmap & (bit - 1));
            if (s == 0) return node.page(pos);
            node = node.child(pos);
            s -= level_bits;
        }
    }

    /// A writable buffer for page `pgno`. If the overlay holds the page, it is made
    /// exclusive (copying the shared part of the path and, if shared, the page
    /// once) and its current contents are returned. Otherwise a new page is added
    /// whose contents the caller must fill (`created`, `prior`). Grows
    /// `page_count` to `pgno` if needed. See `MutPage` for how long `data` stays
    /// valid. A second `getMut` of the same page allocates nothing.
    pub fn getMut(self: *Overlay, pgno: Pgno) Error!MutPage {
        if (pgno == 0 or pgno > max_pgno) return error.InvalidPgno;
        _ = self.debugBeginOp();
        const prior = self.priorOf(pgno);
        var created = false;
        const page = try self.writablePage(pgno - 1, .preserve, &created);
        if (pgno > self.page_count) self.page_count = pgno;
        const data = page.data[0..self.page_size];
        if (debug_checks) {
            if (created) @memset(data, 0xAA);
            self.debug.last_mut = page;
        }
        return .{
            .data = data,
            .created = created,
            .prior = if (created) prior else null,
            .gen = if (debug_checks) self.debug.gen else {},
        };
    }

    /// Debug builds: asserts that `m` is still valid (see `MutPage`).
    pub fn checkMut(self: *const Overlay, m: MutPage) void {
        if (debug_checks) {
            if (m.gen != self.debug.gen) @panic("pagetable: MutPage used after a later operation on its overlay");
        }
    }

    /// Stores a copy of `data` (exactly `page_size` bytes) as page `pgno`. Grows
    /// `page_count` to `pgno` if needed. Overwriting a page the branch already owns
    /// allocates nothing.
    pub fn put(self: *Overlay, pgno: Pgno, data: []const u8) Error!void {
        if (data.len != self.page_size) return error.InvalidPageSize;
        if (pgno == 0 or pgno > max_pgno) return error.InvalidPgno;
        _ = self.debugBeginOp();
        var created = false;
        _ = try self.writablePage(pgno - 1, .{ .overwrite = data }, &created);
        if (pgno > self.page_count) self.page_count = pgno;
    }

    /// Sets the branch's size to `page_count` pages (xTruncate). Pages beyond it
    /// are dropped: whole subtrees are released without being walked (a shared
    /// subtree only loses a reference). Shrinking also lowers `base_limit`; growing
    /// leaves holes that read as `.zero`.
    pub fn truncate(self: *Overlay, page_count: u32) Error!void {
        if (page_count > max_pgno) return error.InvalidPgno;
        _ = self.debugBeginOp();
        if (page_count >= self.page_count) {
            self.page_count = page_count;
            return;
        }
        try self.cutAbove(page_count);
        self.page_count = page_count;
        self.base_limit = @min(self.base_limit, page_count);
    }

    // --- writing --------------------------------------------------------------------

    const WriteMode = union(enum) {
        /// Keep the page's current contents (copy them if the page is copied).
        preserve,
        /// The page's contents become these bytes.
        overwrite: []const u8,
    };

    const Action = enum {
        /// Exclusive node, the path's slot exists: nothing to change here.
        reuse,
        /// Exclusive node with spare capacity: the slot is inserted in place.
        insert,
        /// Exclusive node without spare capacity: moved into a node one slot bigger.
        grow,
        /// Shared node: copied (one slot bigger if the slot is missing).
        copy,
    };

    const Step = struct {
        node: *Node,
        shift: u6,
        n: u32,
        pos: u32,
        bit: u64,
        has: bool,
        action: Action,
        new: *Node = undefined,
    };

    /// Returns the page for `idx`, exclusively owned by this overlay and reachable
    /// through an exclusively owned path, after applying `mode` to its contents.
    fn writablePage(self: *Overlay, idx: u32, mode: WriteMode, created: *bool) Allocator.Error!*Page {
        const root = self.root orelse return self.writeFresh(idx, mode, created);
        if (!fits(idx, self.shift)) return self.writeGrow(idx, mode, created);

        // Phase 1 (read-only): walk down, deciding what happens at every level.
        var steps: [max_levels]Step = undefined;
        var depth: usize = 0;
        var exclusive = true;
        var node = root;
        var s = self.shift;
        var old_page: ?*Page = null;
        var page_exclusive = false;
        while (true) {
            if (exclusive and !isExclusive(&node.refs)) exclusive = false;
            const bit = bitOf(digit(idx, s));
            const has = node.bitmap & bit != 0;
            const n = node.count();
            const action: Action = if (!exclusive) .copy else if (has) .reuse else if (node.cap > n) .insert else .grow;
            steps[depth] = .{
                .node = node,
                .shift = s,
                .n = n,
                .pos = @popCount(node.bitmap & (bit - 1)),
                .bit = bit,
                .has = has,
                .action = action,
            };
            depth += 1;
            if (!has) break;
            if (s == 0) {
                const p = node.page(steps[depth - 1].pos);
                old_page = p;
                page_exclusive = exclusive and isExclusive(&p.refs);
                break;
            }
            node = node.child(steps[depth - 1].pos);
            s -= level_bits;
        }

        if (page_exclusive) {
            // The whole path and the page are ours: no allocation, no copy.
            cover(.write_page_in_place);
            const p = old_page.?;
            switch (mode) {
                .preserve => {},
                .overwrite => |src| if (src.ptr != p.data) @memmove(p.data[0..self.page_size], src),
            }
            created.* = false;
            return p;
        }

        const last = &steps[depth - 1];
        // Levels to create below the last step when the path's slot is missing there.
        const fresh_levels: usize = if (last.has) 0 else last.shift / level_bits;

        // Phase 2: every allocation, before anything is written.
        var planned: usize = 0;
        errdefer for (steps[0..planned]) |st| switch (st.action) {
            .grow, .copy => self.freeNode(st.new),
            else => {},
        };
        while (planned < depth) : (planned += 1) {
            const st = &steps[planned];
            switch (st.action) {
                .grow => st.new = try self.allocNode(st.n + 1),
                .copy => st.new = try self.allocNode(if (st.has) st.n else st.n + 1),
                else => {},
            }
        }
        var fresh: [max_levels]*Node = undefined;
        var n_fresh: usize = 0;
        errdefer for (fresh[0..n_fresh]) |f| self.freeNode(f);
        while (n_fresh < fresh_levels) : (n_fresh += 1) fresh[n_fresh] = try self.allocNode(1);
        const page = try self.allocPage();

        // Phase 3 (infallible): fill the page, rebuild the path, release what it replaced.
        const dst = page.data[0..self.page_size];
        switch (mode) {
            .preserve => if (old_page) |op| @memcpy(dst, op.data[0..self.page_size]),
            .overwrite => |src| @memcpy(dst, src),
        }

        var top_shared: ?*Node = null;
        var top_shared_shift: u6 = 0;
        var parent: ?*Node = null;
        var parent_pos: u32 = 0;
        for (steps[0..depth]) |*st| {
            const old = st.node;
            const cur: *Node = switch (st.action) {
                .reuse => old,
                .insert => blk: {
                    cover(.write_slot_insert);
                    const k = old.kids();
                    var i = st.n;
                    while (i > st.pos) : (i -= 1) k[i] = k[i - 1];
                    old.bitmap |= st.bit;
                    break :blk old;
                },
                .grow => blk: {
                    cover(.write_node_grow);
                    const nw = st.new;
                    nw.bitmap = old.bitmap | st.bit;
                    const src = old.kids();
                    const d = nw.kids();
                    @memcpy(d[0..st.pos], src[0..st.pos]);
                    @memcpy(d[st.pos + 1 .. st.n + 1], src[st.pos..st.n]);
                    self.freeNode(old); // children were moved, not released
                    break :blk nw;
                },
                .copy => blk: {
                    cover(.write_node_copy);
                    const nw = st.new;
                    nw.bitmap = old.bitmap | st.bit;
                    const src = old.kids();
                    const d = nw.kids();
                    for (0..st.pos) |i| {
                        retainKid(old, @intCast(i), st.shift);
                        d[i] = src[i];
                    }
                    // The path's child itself is not retained: the new node gets its copy.
                    const after: u32 = if (st.has) st.pos + 1 else st.pos;
                    const shift_by: u32 = if (st.has) 0 else 1;
                    for (after..st.n) |i| {
                        retainKid(old, @intCast(i), st.shift);
                        d[i + shift_by] = src[i];
                    }
                    if (top_shared == null) {
                        top_shared = old;
                        top_shared_shift = st.shift;
                    }
                    break :blk nw;
                },
            };
            if (cur != old) self.link(parent, parent_pos, cur);
            parent = cur;
            parent_pos = st.pos;
        }

        var below: *anyopaque = page;
        var sh: u6 = 0;
        for (fresh[0..fresh_levels]) |f| {
            f.bitmap = bitOf(digit(idx, sh));
            f.kids()[0] = below;
            below = f;
            sh += level_bits;
        }
        parent.?.kids()[parent_pos] = below;

        // The old page lost the slot that held it, unless that slot belongs to an
        // old shared leaf node, which keeps it.
        if (old_page) |op| {
            if (last.action != .copy) {
                cover(.write_shared_page_under_owned_leaf);
                self.releasePage(op);
            }
        }
        if (top_shared) |ts| self.releaseNode(ts, top_shared_shift);
        created.* = old_page == null;
        return page;
    }

    fn link(self: *Overlay, parent: ?*Node, pos: u32, node: *Node) void {
        if (parent) |p| p.kids()[pos] = node else self.root = node;
    }

    /// Fills a new page per `mode` (no previous page exists).
    fn fillNew(self: *Overlay, page: *Page, mode: WriteMode) void {
        switch (mode) {
            .preserve => {},
            .overwrite => |src| @memcpy(page.data[0..self.page_size], src),
        }
    }

    /// Builds the single-child chain for `idx` from `top_shift` down to `page`,
    /// using the preallocated `nodes` (bottom first). Returns its top node.
    fn buildChain(nodes: []const *Node, idx: u32, page: *Page) *Node {
        var below: *anyopaque = page;
        var sh: u6 = 0;
        for (nodes) |f| {
            f.bitmap = bitOf(digit(idx, sh));
            f.kids()[0] = below;
            below = f;
            sh += level_bits;
        }
        return @ptrCast(@alignCast(below));
    }

    /// Empty tree: a chain of single-child nodes becomes the root.
    fn writeFresh(self: *Overlay, idx: u32, mode: WriteMode, created: *bool) Allocator.Error!*Page {
        const shift = minShift(idx);
        const levels: usize = shift / level_bits + 1;
        var nodes: [max_levels]*Node = undefined;
        var n: usize = 0;
        errdefer for (nodes[0..n]) |f| self.freeNode(f);
        while (n < levels) : (n += 1) nodes[n] = try self.allocNode(1);
        const page = try self.allocPage();
        self.fillNew(page, mode);
        self.root = buildChain(nodes[0..levels], idx, page);
        cover(.write_fresh_tree);
        self.shift = shift;
        created.* = true;
        return page;
    }

    /// `idx` does not fit under the current root: the tree grows upward. The new
    /// root has two children: digit 0 leads (through single-child nodes for the
    /// levels in between) to the old root, which keeps the reference the overlay
    /// held; the key's digit at the new root is non-zero (the height is minimal),
    /// and below it the key's path is entirely new. Nothing old is modified.
    fn writeGrow(self: *Overlay, idx: u32, mode: WriteMode, created: *bool) Allocator.Error!*Page {
        const old_root = self.root.?;
        const new_shift = minShift(idx);
        const top_digit = digit(idx, new_shift);
        assert(top_digit != 0);
        const between: usize = (new_shift - self.shift) / level_bits - 1;
        const path_levels: usize = new_shift / level_bits;

        var nodes: [2 * max_levels]*Node = undefined;
        var n: usize = 0;
        errdefer for (nodes[0..n]) |f| self.freeNode(f);
        while (n < between + path_levels) : (n += 1) nodes[n] = try self.allocNode(1);
        const root = try self.allocNode(2);
        errdefer self.freeNode(root);
        const page = try self.allocPage();
        self.fillNew(page, mode);

        var chain: *Node = old_root;
        for (nodes[0..between]) |f| {
            f.bitmap = 1;
            f.kids()[0] = chain;
            chain = f;
        }
        const path = buildChain(nodes[between .. between + path_levels], idx, page);
        root.bitmap = 1 | bitOf(top_digit);
        root.kids()[0] = chain;
        root.kids()[1] = path;
        self.root = root;
        self.shift = new_shift;
        cover(.write_grow_height);
        created.* = true;
        return page;
    }

    // --- truncation -----------------------------------------------------------------

    const CutStep = struct {
        node: *Node,
        shift: u6,
        d: u6,
        exclusive: bool,
        /// Result of applying the cut at this level (null: the copy is empty).
        cur: ?*Node = null,
        new: ?*Node = null,
    };

    /// Drops every page with `pgno > keep`. Only the boundary path (the path of
    /// `idx = keep - 1`) is walked; subtrees entirely beyond it are released whole.
    fn cutAbove(self: *Overlay, keep: u32) Allocator.Error!void {
        const root = self.root orelse return;
        if (keep == 0) {
            cover(.cut_whole_tree);
            self.releaseNode(root, self.shift);
            self.root = null;
            self.shift = 0;
            return;
        }
        const idx_max = keep - 1;
        if (!fits(idx_max, self.shift)) return; // the whole tree is below the boundary

        // Phase 1 (read-only): the boundary path and the deepest level with a cut.
        var steps: [max_levels]CutStep = undefined;
        var depth: usize = 0;
        var deepest: ?usize = null;
        var exclusive = true;
        var node = root;
        var s = self.shift;
        while (true) {
            if (exclusive and !isExclusive(&node.refs)) exclusive = false;
            const d = digit(idx_max, s);
            if (node.bitmap & ~maskUpTo(d) != 0) deepest = depth;
            steps[depth] = .{ .node = node, .shift = s, .d = d, .exclusive = exclusive };
            depth += 1;
            if (node.bitmap & bitOf(d) == 0 or s == 0) break;
            node = node.child(@popCount(node.bitmap & (bitOf(d) - 1)));
            s -= level_bits;
        }
        const last = deepest orelse return; // nothing beyond the boundary

        // Phase 2: copies of the shared nodes on the path down to the deepest cut.
        var planned: usize = 0;
        errdefer for (steps[0..planned]) |st| if (st.new) |nw| self.freeNode(nw);
        while (planned <= last) : (planned += 1) {
            const st = &steps[planned];
            const kept: u32 = @popCount(st.node.bitmap & maskUpTo(st.d));
            if (!st.exclusive and kept > 0) st.new = try self.allocNode(kept);
        }

        // Phase 3 (infallible): cut top-down.
        var top_shared: ?*Node = null;
        var top_shared_shift: u6 = 0;
        for (steps[0 .. last + 1], 0..) |*st, i| {
            const old = st.node;
            const keep_bits = old.bitmap & maskUpTo(st.d);
            const kept: u32 = @popCount(keep_bits);
            const n = old.count();
            if (st.exclusive) {
                // Above `last` nothing is beyond the boundary (kept == n).
                cover(.cut_owned_node);
                for (kept..n) |j| self.releaseKid(old, @intCast(j), st.shift);
                old.bitmap = keep_bits;
                st.cur = old;
            } else {
                if (top_shared == null) {
                    top_shared = old;
                    top_shared_shift = st.shift;
                }
                if (st.new) |nw| {
                    cover(.cut_copy_node);
                    nw.bitmap = keep_bits;
                    // Above `last` the boundary child (the last kept one) is replaced
                    // by the next level's result, so it is not retained.
                    const retained = if (i < last) kept - 1 else kept;
                    for (0..retained) |j| {
                        retainKid(old, @intCast(j), st.shift);
                        nw.kids()[j] = old.kids()[j];
                    }
                    st.cur = nw;
                } else {
                    cover(.cut_copy_empty);
                    st.cur = null;
                }
            }
            if (st.cur != old) {
                if (i == 0) {
                    self.root = st.cur;
                } else if (st.cur) |c| {
                    const p = steps[i - 1].cur.?;
                    p.kids()[p.count() - 1] = c;
                }
            }
        }

        // Remove nodes the cut left empty, bottom-up. Each is the boundary child,
        // i.e. the last child, of its parent.
        var i = last;
        while (true) {
            const st = &steps[i];
            if (st.cur) |c| {
                if (c.bitmap != 0) break;
                cover(.cut_remove_empty_node);
                self.freeNode(c); // empty: no children left to release
            }
            if (i == 0) {
                self.root = null;
                self.shift = 0;
                break;
            }
            // If the parent is exclusive and this level was a shared node, the
            // parent's reference to the old node is dropped through `top_shared`.
            const p = steps[i - 1].cur.?;
            p.bitmap &= ~bitOf(steps[i - 1].d);
            i -= 1;
        }

        if (top_shared) |ts| self.releaseNode(ts, top_shared_shift);
        self.lowerHeight();
    }

    /// Restores minimal height: while the root's only child is digit 0, that child
    /// becomes the root.
    fn lowerHeight(self: *Overlay) void {
        while (self.root) |r| {
            if (self.shift == 0 or r.bitmap != 1) break;
            const c = r.child(0);
            if (isExclusive(&r.refs)) {
                cover(.lower_height_owned_root);
                self.freeNode(r); // the child's reference moves to the overlay
            } else {
                cover(.lower_height_shared_root);
                retainNode(c);
                self.releaseNode(r, self.shift);
            }
            self.root = c;
            self.shift -= level_bits;
        }
    }

    // --- allocation and release ---------------------------------------------------

    fn allocNode(self: *Overlay, cap: u32) Allocator.Error!*Node {
        const mem = try self.allocator.alignedAlloc(u8, .of(Node), Node.byteSize(cap));
        const node: *Node = @ptrCast(mem.ptr);
        node.* = .{ .refs = .init(1), .cap = cap, .bitmap = 0 };
        return node;
    }

    /// Frees a node's memory without touching its children.
    fn freeNode(self: *Overlay, node: *Node) void {
        const base: [*]align(@alignOf(Node)) u8 = @ptrCast(node);
        const mem = base[0..Node.byteSize(node.cap)];
        poisonFreed(mem, @offsetOf(Node, "refs"));
        self.allocator.free(mem);
    }

    fn bufferAlign(self: *const Overlay) Alignment {
        return .fromByteUnits(@min(self.page_size, page_buffer_max_align));
    }

    /// A page with `refs == 1` and uninitialized contents.
    fn allocPage(self: *Overlay) Allocator.Error!*Page {
        const page = try self.allocator.create(Page);
        errdefer self.allocator.destroy(page);
        const data = self.allocator.rawAlloc(self.page_size, self.bufferAlign(), @returnAddress()) orelse
            return error.OutOfMemory;
        page.* = .{ .refs = .init(1), .data = data };
        return page;
    }

    fn freePage(self: *Overlay, page: *Page) void {
        const data = page.data[0..self.page_size];
        poisonFreed(data, null);
        poisonFreed(std.mem.asBytes(page), @offsetOf(Page, "refs"));
        self.allocator.rawFree(data, self.bufferAlign(), @returnAddress());
        self.allocator.destroy(page);
    }

    /// Safety builds overwrite memory before freeing it. Besides making a use
    /// after free visible, this plain write lets ThreadSanitizer check the
    /// reference counts' ordering: it does not treat `free` as a conflicting
    /// access on macOS (LIMITATIONS.md L2), so without this write a missing
    /// release/acquire on the last drop would go unreported. Word-sized volatile
    /// stores, because TSan there misses races with a ranged `@memset`, and the
    /// 8-byte word holding the atomic `refs` (at `refs_offset`) is left alone.
    fn poisonFreed(mem: []u8, refs_offset: ?usize) void {
        if (!debug_checks) return;
        assert(mem.len % 8 == 0 and @intFromPtr(mem.ptr) % 8 == 0);
        const words = @as([*]volatile u64, @ptrCast(@alignCast(mem.ptr)))[0 .. mem.len / 8];
        const skip: usize = if (refs_offset) |r| r / 8 else std.math.maxInt(usize);
        for (words, 0..) |*w, i| {
            if (i != skip) w.* = 0xDDDD_DDDD_DDDD_DDDD;
        }
    }

    fn releasePage(self: *Overlay, page: *Page) void {
        if (page.refs.fetchSub(1, .release) != 1) return;
        _ = page.refs.load(.acquire);
        self.freePage(page);
    }

    /// Drops one reference to `node` (at `shift`); at zero frees it and releases its
    /// children. Recursion depth is at most the tree height.
    fn releaseNode(self: *Overlay, node: *Node, shift: u6) void {
        if (node.refs.fetchSub(1, .release) != 1) return;
        _ = node.refs.load(.acquire);
        for (0..node.count()) |i| self.releaseKid(node, @intCast(i), shift);
        self.freeNode(node);
    }

    fn releaseKid(self: *Overlay, node: *Node, pos: u32, shift: u6) void {
        if (shift == 0) self.releasePage(node.page(pos)) else self.releaseNode(node.child(pos), shift - level_bits);
    }

    // --- debug guard ------------------------------------------------------------------

    /// Start of every mutating operation: verify a page frozen by `fork`, end the
    /// validity of outstanding `MutPage`s. Returns the page of the latest `getMut`
    /// if no operation happened since (Debug builds only; null otherwise).
    fn debugBeginOp(self: *Overlay) ?*Page {
        if (!debug_checks) return null;
        if (self.debug.frozen) |p| {
            if (std.hash.Wyhash.hash(0, p.data[0..self.page_size]) != self.debug.frozen_hash)
                @panic("pagetable: a page was written through a getMut slice after fork()");
            self.debug.frozen = null;
        }
        const borrowed = self.debug.last_mut;
        self.debug.last_mut = null;
        self.debug.gen += 1;
        return borrowed;
    }

    // --- iteration --------------------------------------------------------------------

    /// Pages held by the overlay in ascending `pgno` order. Invalidated by any
    /// mutating operation on the overlay.
    pub fn iterate(self: *const Overlay) Iterator {
        var it: Iterator = .{ .page_size = self.page_size };
        if (self.root) |r| {
            it.stack[0] = .{ .node = r, .rest = r.bitmap, .base = 0, .shift = self.shift };
            it.depth = 1;
        }
        return it;
    }

    pub const Iterator = struct {
        const Frame = struct { node: *Node, rest: u64, base: u32, shift: u6 };

        stack: [max_levels]Frame = undefined,
        depth: usize = 0,
        page_size: u32,

        pub fn next(it: *Iterator) ?IterEntry {
            while (it.depth > 0) {
                const f = &it.stack[it.depth - 1];
                if (f.rest == 0) {
                    it.depth -= 1;
                    continue;
                }
                const d: u6 = @intCast(@ctz(f.rest));
                f.rest &= f.rest - 1;
                const pos: u32 = @popCount(f.node.bitmap & (bitOf(d) - 1));
                const idx: u32 = f.base | (@as(u32, d) << @intCast(f.shift));
                if (f.shift == 0) {
                    return .{ .pgno = idx + 1, .data = f.node.page(pos).data[0..it.page_size] };
                }
                const c = f.node.child(pos);
                it.stack[it.depth] = .{ .node = c, .rest = c.bitmap, .base = idx, .shift = f.shift - level_bits };
                it.depth += 1;
            }
            return null;
        }
    };

    // --- diff ---------------------------------------------------------------------------

    /// Calls `onPage(context, entry)` in ascending `pgno` order for every page that
    /// at least one of `a`, `b` holds and whose views differ: different contents,
    /// or a page on one side and `.base`/`.zero`/`.eof` on the other. Subtrees the
    /// two overlays share (the same node) are skipped without being visited; two
    /// different page buffers with equal bytes are not reported. Pages that
    /// neither overlay holds are not listed; they differ only through the bounds
    /// returned in the summary.
    pub fn diff(
        a: *const Overlay,
        b: *const Overlay,
        context: anytype,
        comptime onPage: fn (@TypeOf(context), DiffEntry) anyerror!void,
    ) anyerror!DiffSummary {
        assert(a.page_size == b.page_size);
        var w: DiffWalker(@TypeOf(context), onPage) = .{ .a = a, .b = b, .context = context };
        try w.top(a.root, a.shift, b.root, b.shift);
        return .{ .a = a.bounds(), .b = b.bounds(), .reported = w.reported };
    }

    fn DiffWalker(comptime Context: type, comptime onPage: fn (Context, DiffEntry) anyerror!void) type {
        return struct {
            const W = @This();
            a: *const Overlay,
            b: *const Overlay,
            context: Context,
            reported: usize = 0,

            /// Aligns trees of different heights: the taller one's digit-0 chain
            /// corresponds to the shorter one's root.
            /// Digit 0 covers the lower keys, so it is compared first; recursion
            /// depth is at most the height difference.
            fn top(w: *W, an: ?*Node, as: u6, bn: ?*Node, bs: u6) anyerror!void {
                if (an != null and bn != null and as != bs) {
                    if (as > bs) {
                        const x = an.?;
                        try w.top(if (x.bitmap & 1 != 0) x.child(0) else null, as - level_bits, bn, bs);
                        try w.nodes(x, null, as, 0, bitOf(0));
                    } else {
                        const y = bn.?;
                        try w.top(an, as, if (y.bitmap & 1 != 0) y.child(0) else null, bs - level_bits);
                        try w.nodes(null, y, bs, 0, bitOf(0));
                    }
                    return;
                }
                try w.nodes(an, bn, if (an == null) bs else as, 0, 0);
            }

            /// Compares two subtrees at `shift` covering keys from `base`, skipping
            /// the digits in `skip`.
            fn nodes(w: *W, x: ?*Node, y: ?*Node, shift: u6, base: u32, skip: u64) anyerror!void {
                if (x == y) return;
                const xb: u64 = if (x) |n| n.bitmap else 0;
                const yb: u64 = if (y) |n| n.bitmap else 0;
                var all = (xb | yb) & ~skip;
                while (all != 0) : (all &= all - 1) {
                    const d: u6 = @intCast(@ctz(all));
                    const bit = bitOf(d);
                    const idx = base | (@as(u32, d) << @intCast(shift));
                    const xi: ?u32 = if (xb & bit != 0) @popCount(xb & (bit - 1)) else null;
                    const yi: ?u32 = if (yb & bit != 0) @popCount(yb & (bit - 1)) else null;
                    if (shift == 0) {
                        const pgno = idx + 1;
                        const xp: ?*Page = if (xi) |i| x.?.page(i) else null;
                        const yp: ?*Page = if (yi) |i| y.?.page(i) else null;
                        if (xp == yp) continue;
                        const la: Lookup = if (xp) |p| .{ .page = p.data[0..w.a.page_size] } else w.a.classify(pgno);
                        const lb: Lookup = if (yp) |p| .{ .page = p.data[0..w.b.page_size] } else w.b.classify(pgno);
                        if (la.eql(lb)) continue;
                        w.reported += 1;
                        try onPage(w.context, .{ .pgno = pgno, .a = la, .b = lb });
                    } else {
                        const xc: ?*Node = if (xi) |i| x.?.child(i) else null;
                        const yc: ?*Node = if (yi) |i| y.?.child(i) else null;
                        try w.nodes(xc, yc, shift - level_bits, idx, 0);
                    }
                }
            }
        };
    }

    // --- statistics -----------------------------------------------------------------

    /// Walks the whole tree (O(pages)). Reads reference counts, so in the presence
    /// of concurrent forks/releases of *other* branches the owned/shared split is a
    /// snapshot.
    pub fn stats(self: *const Overlay) Stats {
        var st: Stats = .{};
        if (self.root) |r| {
            st.height = self.shift / level_bits + 1;
            self.statsNode(r, self.shift, true, &st);
        }
        return st;
    }

    fn statsNode(self: *const Overlay, node: *Node, shift: u6, parent_owned: bool, st: *Stats) void {
        const owned = parent_owned and node.refs.load(.monotonic) == 1;
        const bytes = Node.byteSize(node.cap);
        if (owned) {
            st.nodes_owned += 1;
            st.node_bytes_owned += bytes;
        } else {
            st.nodes_shared += 1;
            st.node_bytes_shared += bytes;
        }
        const n = node.count();
        if (shift == 0) {
            const page_bytes = self.page_size + @sizeOf(Page);
            for (0..n) |i| {
                const p = node.page(@intCast(i));
                if (owned and p.refs.load(.monotonic) == 1) {
                    st.pages_owned += 1;
                    st.page_bytes_owned += page_bytes;
                } else {
                    st.pages_shared += 1;
                    st.page_bytes_shared += page_bytes;
                }
            }
        } else {
            for (0..n) |i| self.statsNode(node.child(@intCast(i)), shift - level_bits, owned, st);
        }
    }

    // --- verification (tests and debugging) ---------------------------------------

    /// 64-bit digest of the physical state of the overlay: bounds, height, the
    /// address and bitmap of every node, every child pointer and the bytes of every
    /// page. Reference counts are excluded (they legitimately change when others
    /// fork or copy next to this overlay). A branch nobody writes to must keep its
    /// digest while other branches are written.
    pub fn physicalDigest(self: *const Overlay) u64 {
        var h = std.hash.Wyhash.init(0x5047_5442);
        hashInt(&h, self.page_count);
        hashInt(&h, self.base_limit);
        hashInt(&h, self.shift);
        if (self.root) |r| {
            hashInt(&h, @intFromPtr(r));
            self.digestNode(&h, r, self.shift);
        } else hashInt(&h, 0);
        return h.final();
    }

    fn digestNode(self: *const Overlay, h: *std.hash.Wyhash, node: *Node, shift: u6) void {
        hashInt(h, node.bitmap);
        const n = node.count();
        for (0..n) |i| {
            const raw = node.kids()[i];
            hashInt(h, @intFromPtr(raw));
            if (shift == 0) {
                h.update(node.page(@intCast(i)).data[0..self.page_size]);
            } else {
                self.digestNode(h, node.child(@intCast(i)), shift - level_bits);
            }
        }
    }
};

// --- snapshots ---------------------------------------------------------------------------

/// An immutable branch that any number of threads may fork and read concurrently.
/// Made by `Overlay.freeze`. A mutable `Overlay` is single-owner; sharing a branch
/// across threads goes through a `Snapshot`.
///
/// Thread safety: `fork`, `get`, `bounds` and `overlay` (with the read-only
/// `Overlay` methods called on its result) may run concurrently from any threads.
/// `deinit` must happen after all of them have returned, but the overlays forked
/// from the snapshot may outlive it and be used and released on any thread.
pub const Snapshot = struct {
    /// Never mutated until `deinit`, so concurrent readers need no synchronization
    /// beyond having received the snapshot.
    tree: Overlay,

    /// A new, writable overlay with the snapshot's contents, owned by the caller.
    /// O(1) and thread-safe: one atomic increment of the root's reference count,
    /// no allocation.
    pub fn fork(self: *const Snapshot) Overlay {
        if (self.tree.root) |r| retainNode(r);
        var child = self.tree;
        child.debug = .{};
        return child;
    }

    pub fn get(self: *const Snapshot, pgno: Pgno) Lookup {
        return self.tree.get(pgno);
    }

    pub fn bounds(self: *const Snapshot) Bounds {
        return self.tree.bounds();
    }

    /// The snapshot as a read-only overlay, for `Overlay.diff`, `iterate`,
    /// `stats` and `verify`. Never call a mutating method through a cast of it.
    pub fn overlay(self: *const Snapshot) *const Overlay {
        return &self.tree;
    }

    /// Drops the snapshot's reference. Must not race with this snapshot's own
    /// methods; overlays forked from it stay valid.
    pub fn deinit(self: *Snapshot) void {
        self.tree.deinit();
        self.* = undefined;
    }
};

fn hashInt(h: *std.hash.Wyhash, v: u64) void {
    h.update(std.mem.asBytes(&v));
}

// --- whole-structure verification ---------------------------------------------------

pub const VerifyError = Allocator.Error || error{
    /// A stored reference count differs from the number of references found.
    RefcountMismatch,
    /// A reachable node or page has a zero reference count.
    DeadReachable,
    /// A node with no children.
    EmptyNode,
    /// `shift > 0` but the root has no child with a digit above 0.
    NonMinimalHeight,
    /// `root == null` with `shift != 0`, or a shift that is not a multiple of 6.
    BadRoot,
    /// A node's capacity is below its child count.
    BadCapacity,
    /// The tree holds a page beyond `page_count`.
    PageBeyondEof,
    /// `base_limit > page_count` or `page_count > max_pgno`.
    BadBounds,
};

pub const VerifyReport = struct {
    nodes: usize = 0,
    pages: usize = 0,
    /// Bytes of every distinct node, page header and page buffer reachable from
    /// the overlays, as requested from the allocator.
    reachable_bytes: usize = 0,
};

const Tally = struct { expected: u32, actual: u32 };

/// Verifies `overlays`, which must be every live overlay sharing structure (one
/// element per overlay): every reference count equals the number of references
/// found (overlay roots plus parent slots), every overlay is canonical (no empty
/// node, minimal height, no page beyond `page_count`, valid bounds). The caller
/// compares `reachable_bytes` with what its allocator has outstanding to prove
/// that nothing leaked. O(reachable size); allocates.
pub fn verify(gpa: Allocator, overlays: []const *const Overlay) VerifyError!VerifyReport {
    var map: std.AutoHashMapUnmanaged(usize, Tally) = .empty;
    defer map.deinit(gpa);
    var report: VerifyReport = .{};
    for (overlays) |ov| {
        if (ov.page_count > max_pgno or ov.base_limit > ov.page_count) return error.BadBounds;
        if (ov.shift % level_bits != 0 or ov.shift > 30) return error.BadRoot;
        const r = ov.root orelse {
            if (ov.shift != 0) return error.BadRoot;
            continue;
        };
        if (ov.shift > 0 and r.bitmap & ~@as(u64, 1) == 0) return error.NonMinimalHeight;
        // The largest key is at the end of the rightmost path.
        var node = r;
        var s = ov.shift;
        var idx: u64 = 0;
        while (true) {
            if (node.bitmap == 0) return error.EmptyNode;
            const d: u6 = @intCast(63 - @clz(node.bitmap));
            idx |= @as(u64, d) << s;
            if (s == 0) break;
            node = node.child(node.count() - 1);
            s -= level_bits;
        }
        if (idx + 1 > ov.page_count) return error.PageBeyondEof;
        try visitNode(gpa, &map, &report, ov, r, ov.shift);
    }
    var it = map.valueIterator();
    while (it.next()) |t| {
        if (t.actual == 0) return error.DeadReachable;
        if (t.expected != t.actual) return error.RefcountMismatch;
    }
    return report;
}

fn visitNode(
    gpa: Allocator,
    map: *std.AutoHashMapUnmanaged(usize, Tally),
    report: *VerifyReport,
    ov: *const Overlay,
    node: *Node,
    shift: u6,
) VerifyError!void {
    const gop = try map.getOrPut(gpa, @intFromPtr(node));
    if (gop.found_existing) {
        gop.value_ptr.expected += 1;
        return;
    }
    gop.value_ptr.* = .{ .expected = 1, .actual = node.refs.load(.acquire) };
    if (node.bitmap == 0) return error.EmptyNode;
    if (node.cap < node.count()) return error.BadCapacity;
    report.nodes += 1;
    report.reachable_bytes += Node.byteSize(node.cap);
    for (0..node.count()) |i| {
        if (shift == 0) {
            const p = node.page(@intCast(i));
            const pg = try map.getOrPut(gpa, @intFromPtr(p));
            if (pg.found_existing) {
                pg.value_ptr.expected += 1;
            } else {
                pg.value_ptr.* = .{ .expected = 1, .actual = p.refs.load(.acquire) };
                report.pages += 1;
                report.reachable_bytes += @sizeOf(Page) + ov.page_size;
            }
        } else {
            try visitNode(gpa, map, report, ov, node.child(@intCast(i)), shift - level_bits);
        }
    }
}
