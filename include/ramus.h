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
 * Status (step 3): implemented are ramus_errstr, ramus_errmsg, ramus_db_open,
 * ramus_db_close, ramus_db_snapshot, ramus_db_stats, ramus_snapshot_branch,
 * ramus_snapshot_release, ramus_snapshot_open, ramus_snapshot_name,
 * ramus_branch_open, ramus_branch_close, ramus_branch_snapshot and
 * ramus_flatten. The other functions are declared to fix the API's shape;
 * names and fields may still be refined (step 4), their semantics will not.
 *
 * Threads, in the notes below:
 *   any thread  - may be called concurrently from any thread;
 *   owner       - the object has a single owner; calls on it must not overlap
 *                 (they may come from different threads one after another).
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
#define RAMUS_MISUSE 5 /* invalid argument or call sequence */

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

/* Database size of both sides of a diff, in pages. Pages held by neither side
 * may still differ through these: a page beyond one side's page_count, or
 * beyond its base_limit (a hole left by truncating and growing again). */
typedef struct ramus_bounds {
  uint32_t a_page_count, a_base_limit;
  uint32_t b_page_count, b_base_limit;
} ramus_bounds;

typedef struct ramus_stats {
  uint64_t overlay_bytes;   /* bytes allocated for pages and tree nodes of all branches and snapshots */
  uint64_t live_snapshots;  /* ramus_snapshot handles not yet freed */
  uint64_t live_branches;   /* ramus_branch handles not yet closed */
} ramus_stats;

/* --- database ------------------------------------------------------------- */

/* Opens a base file read-only. Rejects WAL-format files and files with a
 * -wal or -journal file next to them (RAMUS_FORMAT). The base must not be
 * written by anyone while the ramus_db is open; a change detected when a
 * connection is opened gives RAMUS_FORMAT. Threads: any thread. */
int ramus_db_open(const char *path, const ramus_db_options *opts, ramus_db **out);

/* Closes the database. RAMUS_BUSY while any snapshot or branch of it is alive
 * (nothing is closed then). Threads: must not overlap any other call on db or
 * its handles. */
int ramus_db_close(ramus_db *db);

/* The snapshot of the unmodified base (a new reference; release it with
 * ramus_snapshot_release). Threads: any thread. */
int ramus_db_snapshot(ramus_db *db, ramus_snapshot **out);

/* Statistics. Under concurrent use the numbers are a moment's view. Threads:
 * any thread. */
int ramus_db_stats(ramus_db *db, ramus_stats *out);

/* --- snapshots (immutable, reference-counted) ------------------------------ */

/* A new branch with the snapshot's contents. O(1). Threads: any thread. */
int ramus_snapshot_branch(ramus_snapshot *s, ramus_branch **out);

/* Drops the caller's reference. Read-only connections and ATTACHes hold their
 * own references, so the snapshot stays valid for them. Threads: any thread,
 * but not concurrently with another call that uses this same reference. */
void ramus_snapshot_release(ramus_snapshot *s);

/* Opens a read-only connection on the snapshot; any number, from any thread.
 * Close it with sqlite3_close. Threads: any thread. */
int ramus_snapshot_open(ramus_snapshot *s, sqlite3 **out);

/* Writes the snapshot's URI ("file:/ramus/...?vfs=ramus&mode=ro") into buf for
 * ATTACH (the attaching connection needs SQLITE_OPEN_URI). RAMUS_MISUSE if len
 * is too small. Threads: any thread. */
int ramus_snapshot_name(ramus_snapshot *s, char *buf, size_t len);

/* --- branches (single owner) ------------------------------------------------ */

/* Freezes the branch's committed state into a new snapshot. RAMUS_BUSY (and
 * nothing changes) while the branch's connection is in a write transaction;
 * allowed with read statements open. Threads: owner. */
int ramus_branch_snapshot(ramus_branch *b, ramus_snapshot **out);

/* ramus_branch_snapshot + ramus_snapshot_branch + ramus_snapshot_release.
 * Threads: owner (of b); the new branch has its own owner. */
int ramus_branch_fork(ramus_branch *b, ramus_branch **out);

/* Opens the branch's one read-write connection (locking_mode=EXCLUSIVE,
 * journal_mode=MEMORY, temp_store=MEMORY are set and enforced). RAMUS_BUSY if
 * it is already open. Close it with sqlite3_close. Threads: owner; the
 * connection belongs to the branch's owner. */
int ramus_branch_open(ramus_branch *b, const ramus_conn_options *opts, sqlite3 **out);

/* Frees the branch. RAMUS_BUSY while its connection is open. Threads: owner. */
int ramus_branch_close(ramus_branch *b);

/* --- diff and flatten ------------------------------------------------------- */

/* Calls on_page (ascending) for every page held by a or b's own changes whose
 * contents differ; *out (if not NULL) receives both sides' bounds. Threads:
 * any thread. */
int ramus_diff(ramus_snapshot *a, ramus_snapshot *b,
               void (*on_page)(void *ctx, uint32_t pgno), void *ctx, ramus_bounds *out);

/* Maps differing pages to schema objects: on_object(name, type, pages) per
 * table or index, with type "table", "index", "freelist", "overflow", "ptrmap"
 * or "other". Threads: any thread. */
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
