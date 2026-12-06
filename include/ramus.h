/*
 * ramus.h: instant forks of one SQLite database inside one process.
 *
 * A ramus_db is a read-only base .db file. A ramus_branch is a writable copy of
 * it that stores only the pages it has changed; forking is O(1). A
 * ramus_snapshot is an immutable, thread-safe state that branches are forked
 * from and that read-only connections can open. Each branch and snapshot is
 * used through ordinary SQLite connections opened by this library on the
 * "ramus" VFS, which is registered at sqlite3_initialize() and is never the
 * default VFS.
 *
 * Link with libramus.a, which contains SQLite itself (see sqlite3.h installed
 * next to this header). Do not link another SQLite into the same program.
 *
 * Status (step 5): every function below is implemented.
 *
 * Threads, in the notes below:
 *   any thread  - may be called concurrently from any thread;
 *   owner       - the object has a single owner; calls on it must not overlap
 *                 (they may come from different threads one after another).
 * A branch whose connection is open belongs to the thread that opened it:
 * until sqlite3_close, the branch's owner calls and the connection's own
 * SQLite calls must come from that thread. Debug builds of the library check
 * this and abort with a message naming both threads. To hand a branch to
 * another thread, close its connection first.
 *
 * Processes. A ramus_db and everything made from it belong to the process
 * that opened it; branches and snapshots cannot move to another process
 * (ramus_flatten, which writes a regular .db file, is the only way out).
 *   - Several processes may open the same base at once, each with its own
 *     ramus_db: nobody writes the base (ramus opens it read-only).
 *   - The base must not be written by anyone while a ramus_db uses it; make
 *     it read-only (chmod 444). An in-place change is detected only
 *     best-effort, when a connection is opened (size, mtime, ctime, inode:
 *     RAMUS_FORMAT); a change while connections are open is undefined
 *     behavior. Replacing the file by rename is safe: an open ramus_db keeps
 *     reading the old file, a new ramus_db_open sees the new one.
 *   - After fork(), the child must not use the handles it inherited: every
 *     ramus_* call on them returns RAMUS_MISUSE (ramus_errmsg names fork())
 *     and changes nothing, and the file calls of inherited connections fail
 *     with an SQLITE_IOERR code (a statement can still return pages SQLite
 *     had cached before the fork); closing them in the child changes nothing
 *     of the parent's. The child may call ramus_db_open itself. Detection
 *     relies on pthread_atfork, so it covers fork() but not a raw clone().
 *   - Snapshot names (ramus_snapshot_name) are valid only in the process
 *     that made them: they contain a random per-process nonce, and opening a
 *     name that is not registered in this process (another process's, or a
 *     released snapshot's) fails with SQLITE_CANTOPEN without touching the
 *     disk.
 *
 * Out of memory. A ramus_* call that runs out of memory returns RAMUS_NOMEM
 * and changes nothing. If a branch's write runs out of memory, the statement
 * fails with SQLITE_NOMEM and SQLite rolls the transaction back; the branch
 * then shows its last committed state and stays usable.
 *
 * Memory limit (per branch). A branch can be given a limit in bytes on the
 * overlay memory it owns: pages and tree nodes that no other handle shares
 * (ramus_branch_options.memory_limit, or ramus_branch_set_limit; 0, the
 * default, is unlimited).
 *   - A write that would add a page past the limit fails: SQLite's xWrite
 *     gets SQLITE_FULL, so the statement fails with SQLITE_FULL ("database or
 *     disk is full") and SQLite rolls back. The process keeps running.
 *   - Rewriting a page the branch already owns always succeeds; so does a
 *     write that would not change the page's bytes.
 *   - SQLite answers SQLITE_FULL from the VFS by rolling back the whole
 *     transaction, not only the statement (the pager's error handling), also
 *     inside an explicit transaction. The same holds for ROLLBACK TO and for a
 *     statement rollback (a failing multi-row statement) that need a new page
 *     at the limit: they fail with SQLITE_FULL and the transaction is rolled
 *     back. COMMIT can fail this way too (the commit writes the pages a
 *     transaction kept in SQLite's cache); the transaction is then rolled
 *     back. Afterwards the branch shows its last committed state and stays
 *     usable. One SQLite quirk: a RELEASE that would commit the transaction
 *     and fails this way leaves the connection in a transaction (already
 *     rolled back, savepoints still listed), as on a full disk; issue
 *     ROLLBACK.
 *   - From a refused write until that rollback has finished, writes are not
 *     limited (a rollback can need pages that were truncated or added in the
 *     transaction), so a branch can end up above its limit by what one
 *     rollback restores. The next write past the limit is refused again.
 *   - The limit bounds what one branch adds, not the process total: after a
 *     fork the parent's pages are shared (owned by neither side), so parent
 *     and child can each allocate up to their limits again. Total overlay
 *     memory is roughly (sum of the limits of the branches that write) +
 *     shared pages; ramus_db_stats reports it.
 *   - The limit is checked against an exact re-measurement of what the branch
 *     owns before any refusal (pages it shared can become its own when
 *     another handle releases them). Tree nodes copied along the way are
 *     counted after the write, so the limit can be passed by a few hundred
 *     bytes.
 *
 * Poisoned branch. If a write fails while SQLite is rolling back after a
 * failed write (in practice: out of memory during a rollback that needs new
 * pages), the rollback is incomplete and the branch's contents can no longer
 * be trusted. The branch is then poisoned: every later file operation of its
 * connection fails with an SQLITE_IOERR code, every ramus_branch_* call
 * except ramus_branch_close returns RAMUS_CORRUPT (ramus_branch_stats still
 * fills in its numbers, with poisoned set), and ramus_db_stats counts it.
 * Only sqlite3_close and ramus_branch_close work. Its parent snapshot and
 * sibling branches are not affected.
 */
#ifndef RAMUS_H
#define RAMUS_H

#include <stddef.h>
#include <stdint.h>

#include "sqlite3.h"

#ifdef __cplusplus
extern "C" {
#endif

#define RAMUS_VFS_NAME "ramus"

/* Return codes. */
#define RAMUS_OK     0
#define RAMUS_NOMEM  1 /* out of memory; nothing changed */
#define RAMUS_BUSY   2 /* handles still alive, connection open, or a write transaction in progress */
#define RAMUS_IOERR  3 /* the operating system reported an error */
#define RAMUS_FORMAT 4 /* the base file is not usable (WAL, hot journal, changed on disk, bad header) */
#define RAMUS_MISUSE 5 /* invalid argument or call sequence, or a handle inherited across fork() */
#define RAMUS_CORRUPT 6 /* the branch is poisoned (see above); only closing it works */

typedef struct ramus_db ramus_db;
typedef struct ramus_snapshot ramus_snapshot;
typedef struct ramus_branch ramus_branch;

/* Options for ramus_db_open. NULL means defaults. */
typedef struct ramus_db_options {
  uint32_t reserved; /* must be 0 */
} ramus_db_options;

/* Options for ramus_branch_open. NULL means defaults. */
typedef struct ramus_conn_options {
  /* Value for PRAGMA cache_size (pages if > 0, KiB if < 0); 0 keeps SQLite's
   * default. Matters for memory with many open connections. */
  int64_t cache_size;
} ramus_conn_options;

/* Options for ramus_snapshot_branch and ramus_branch_fork. NULL means
 * defaults. */
typedef struct ramus_branch_options {
  /* Limit in bytes on the overlay memory the branch owns; 0 = unlimited (the
   * default). See "Memory limit" above. */
  uint64_t memory_limit;
} ramus_branch_options;

/* Size of both sides of a diff, in pages: page_count is the database size;
 * pages 1..base_limit that the branch never wrote are read from the base,
 * pages above it as zeros (a truncated and regrown branch). */
typedef struct ramus_bounds {
  uint32_t a_page_count, a_base_limit;
  uint32_t b_page_count, b_base_limit;
} ramus_bounds;

typedef struct ramus_stats {
  uint64_t overlay_bytes;      /* bytes allocated for pages and tree nodes of all branches and snapshots */
  uint64_t live_snapshots;     /* ramus_snapshot handles not yet freed */
  uint64_t live_branches;      /* ramus_branch handles not yet closed */
  uint64_t branch_owned_bytes; /* sum of what live branches own (each branch's running
                                  count; exact per branch through ramus_branch_stats) */
  uint64_t poisoned_branches;  /* live branches that are poisoned */
} ramus_stats;

typedef struct ramus_branch_usage {
  uint64_t owned_bytes;  /* overlay bytes only this branch keeps alive (exact) */
  uint64_t memory_limit; /* 0 = unlimited */
  uint64_t refusals;     /* writes refused with SQLITE_FULL because of the limit */
  uint32_t page_count;   /* database size in pages */
  int poisoned;          /* nonzero if the branch is poisoned */
} ramus_branch_usage;

/* --- database ------------------------------------------------------------- */

/* Opens a base file read-only. Rejects WAL-format files and files with a
 * -wal or -journal file next to them (RAMUS_FORMAT). The base must not be
 * written by anyone while the ramus_db is open; a change detected when a
 * connection is opened gives RAMUS_FORMAT. Threads: any thread. */
int ramus_db_open(const char *path, const ramus_db_options *opts, ramus_db **out);

/* Closes the database. RAMUS_BUSY while any snapshot or branch of it is alive
 * (nothing is closed then). Threads: may run while other threads release the
 * last handles (ramus_snapshot_release, ramus_branch_close, sqlite3_close of
 * a snapshot connection): the result is then RAMUS_OK or RAMUS_BUSY; must not
 * overlap calls that create handles or use db otherwise. */
int ramus_db_close(ramus_db *db);

/* The snapshot of the unmodified base (a new reference; release it with
 * ramus_snapshot_release). Threads: any thread. */
int ramus_db_snapshot(ramus_db *db, ramus_snapshot **out);

/* Statistics. Under concurrent use the numbers are a moment's view. Threads:
 * any thread. */
int ramus_db_stats(ramus_db *db, ramus_stats *out);

/* --- snapshots (immutable, reference-counted) ------------------------------ */

/* A new branch with the snapshot's contents. O(1). It owns nothing yet: its
 * memory limit counts only what it adds. opts may be NULL. Threads: any
 * thread. */
int ramus_snapshot_branch(ramus_snapshot *s, const ramus_branch_options *opts, ramus_branch **out);

/* Drops the caller's reference. Read-only connections and ATTACHes hold their
 * own references, so the snapshot stays valid for them. Threads: any thread,
 * but not concurrently with another call that uses this same reference. */
void ramus_snapshot_release(ramus_snapshot *s);

/* Opens a read-only connection on the snapshot; any number, from any thread.
 * Close it with sqlite3_close. Threads: any thread. */
int ramus_snapshot_open(ramus_snapshot *s, sqlite3 **out);

/* Writes the snapshot's URI ("file:/ramus/<nonce>/...?vfs=ramus&mode=ro")
 * into buf for ATTACH (the attaching connection needs SQLITE_OPEN_URI). The
 * name is valid only in this process (see "Processes"). RAMUS_MISUSE if len
 * is too small. Threads: any thread. */
int ramus_snapshot_name(ramus_snapshot *s, char *buf, size_t len);

/* --- branches (single owner) ------------------------------------------------ */

/* Freezes the branch's committed state into a new snapshot. RAMUS_BUSY (and
 * nothing changes) while the branch's connection is in a write transaction
 * (sqlite3_txn_state is SQLITE_TXN_WRITE); allowed with read statements open.
 * Between write transactions the branch holds exactly its committed state.
 * Afterwards all of the branch's pages are shared with the snapshot, so its
 * owned bytes drop to 0. RAMUS_CORRUPT if the branch is poisoned. Threads:
 * owner. */
int ramus_branch_snapshot(ramus_branch *b, ramus_snapshot **out);

/* ramus_branch_snapshot + ramus_snapshot_branch + ramus_snapshot_release: the
 * new branch has b's committed state, its own accounting (it owns nothing yet)
 * and the limit from opts (NULL: unlimited; b's limit is not inherited).
 * RAMUS_BUSY in a write transaction, RAMUS_CORRUPT if b is poisoned. Threads:
 * owner (of b); the new branch has its own owner. */
int ramus_branch_fork(ramus_branch *b, const ramus_branch_options *opts, ramus_branch **out);

/* Sets the memory limit in bytes (0 = unlimited). Takes effect at the next
 * write; a limit below the current use frees nothing, it only refuses new
 * pages. RAMUS_CORRUPT (and no change) if the branch is poisoned. Threads:
 * owner. */
int ramus_branch_set_limit(ramus_branch *b, uint64_t bytes);

/* Exact accounting of the branch (walks its page tree: O(pages)). On a
 * poisoned branch *out is filled in (poisoned != 0) and the call returns
 * RAMUS_CORRUPT. Threads: owner. */
int ramus_branch_stats(ramus_branch *b, ramus_branch_usage *out);

/* Opens the branch's one read-write connection (locking_mode=EXCLUSIVE,
 * journal_mode=MEMORY, temp_store=MEMORY are set and enforced). RAMUS_BUSY if
 * it is already open, RAMUS_CORRUPT if the branch is poisoned. Close it with
 * sqlite3_close (or sqlite3_close_v2: the connection then closes when its
 * last statement is finalized). Closing with a transaction open rolls it
 * back. Threads: owner; the connection belongs to the calling thread until
 * it is closed (see "Threads" above). */
int ramus_branch_open(ramus_branch *b, const ramus_conn_options *opts, sqlite3 **out);

/* Frees the branch. RAMUS_BUSY while its connection is open (also a
 * connection closed with sqlite3_close_v2 whose statements are not yet
 * finalized). Works on a poisoned branch. Threads: owner. */
int ramus_branch_close(ramus_branch *b);

/* --- diff and flatten ------------------------------------------------------- */

/* Calls on_page in ascending order for every page whose bytes differ between
 * the two snapshots' flattened files: pages present in both whose contents
 * differ, and every page past the shorter side's end. A page rewritten with
 * its original bytes is not reported. Cost: proportional to the pages the two
 * snapshots do not share (shared subtrees are skipped), plus a base read per
 * candidate page held by only one side, plus the pages between the two
 * base_limits after a truncation. *out (if not NULL) receives both sides'
 * bounds. Both snapshots must come from the same ramus_db (RAMUS_MISUSE).
 * Threads: any thread. */
int ramus_diff(ramus_snapshot *a, ramus_snapshot *b,
               void (*on_page)(void *ctx, uint32_t pgno), void *ctx, ramus_bounds *out);

/* Maps the pages ramus_diff reports to schema objects, using the dbstat
 * virtual table on a read-only connection to each snapshot (a page can belong
 * to different objects on the two sides). on_object(name, type, pages) is
 * called once per object, sorted by type in the order below, then by name:
 *   "table", "index" - b-tree pages of the named table or index (a WITHOUT
 *                      ROWID table is a "table"; sqlite_schema is a table);
 *   "overflow"       - overflow pages of the named table or index;
 *   "freelist"       - freelist trunk and leaf pages (name "");
 *   "ptrmap"         - pointer-map pages of auto_vacuum databases (name "");
 *   "other"          - page 1 when only its 100-byte database header differs
 *                      (every commit bumps the change counter there), the
 *                      lock-byte page, or a page nothing claims (name "").
 * pages counts the differing pages that belong to the object on either side.
 * A table can be reported although its rows are equal (pages moved by the
 * freelist or by VACUUM). Cost: dbstat reads every page of both snapshots.
 * The strings are valid during the callback only. Threads: any thread. */
int ramus_diff_tables(ramus_snapshot *a, ramus_snapshot *b,
                      void (*on_object)(void *ctx, const char *name, const char *type, uint32_t pages),
                      void *ctx);

/* Writes the snapshot as a regular .db file at path: all pages into a
 * temporary file next to it, fsync, rename over path, fsync of the directory.
 * The result opens with stock SQLite and can be the base of a new ramus_db.
 * RAMUS_MISUSE if path is the base file itself. Threads: any thread. */
int ramus_flatten(ramus_snapshot *s, const char *path);

/* A static, English description of a return code. Threads: any thread. */
const char *ramus_errstr(int rc);

/* A description of the latest failure of a ramus_* call on the calling thread
 * (for example how to convert a WAL-format base), or "" if none was recorded.
 * The message is per thread: a failure on another thread never changes it.
 * The returned string is valid until the next ramus_* call on the same thread
 * (any call, successful or not, may overwrite it); copy it to keep it.
 * Threads: any thread. */
const char *ramus_errmsg(void);

#ifdef __cplusplus
}
#endif

#endif /* RAMUS_H */
