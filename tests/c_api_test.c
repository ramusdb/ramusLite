/*
 * The C ABI as a C program sees it: ramus.h compiles as strict C99, and a
 * program linked only against libramus.a gets our SQLite build with the
 * "ramus" VFS registered (not as the default), and the implemented part of
 * the C API works from C: db, snapshots, branches, connections, ATTACH by
 * name, busy cases, error messages, flatten (step 3), forks, diff,
 * diff_tables, the memory limit and stats (step 4). Run by `zig build test`.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ramus.h"

static int failures = 0;

#define CHECK(cond)                                                        \
  do {                                                                     \
    if (!(cond)) {                                                         \
      fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
      failures++;                                                          \
    }                                                                      \
  } while (0)

static long long scalar(sqlite3 *db, const char *sql) {
  sqlite3_stmt *st = NULL;
  long long v = -1;
  if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != SQLITE_OK) return -1;
  if (sqlite3_step(st) == SQLITE_ROW) v = sqlite3_column_int64(st, 0);
  sqlite3_finalize(st);
  return v;
}

/* Builds a small base with the stock unix VFS, then exercises the C API. */
static void api_round_trip(void) {
  char path[512];
  const char *dir = getenv("TMPDIR");
  sqlite3 *plain = NULL, *bconn = NULL, *sconn = NULL, *mem = NULL;
  ramus_db *db = NULL;
  ramus_snapshot *snap = NULL, *snap2 = NULL;
  ramus_branch *br = NULL;
  ramus_conn_options copts = {500};
  ramus_stats stats;
  char name[256], attach[300], flat[520];

  snprintf(path, sizeof path, "%s/ramus_c_api_test_%d.db", dir ? dir : "/tmp", (int)getpid());
  unlink(path);
  snprintf(flat, sizeof flat, "%s.flat", path);
  unlink(flat);
  CHECK(sqlite3_open_v2(path, &plain, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, "unix") == SQLITE_OK);
  CHECK(sqlite3_exec(plain,
                     "CREATE TABLE t(x INTEGER PRIMARY KEY, y TEXT);"
                     "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i<1000)"
                     " INSERT INTO t SELECT i, printf('row %d', i) FROM r;",
                     NULL, NULL, NULL) == SQLITE_OK);
  sqlite3_close(plain);

  CHECK(ramus_db_open(NULL, NULL, &db) == RAMUS_MISUSE);
  CHECK(strlen(ramus_errmsg()) > 0);
  CHECK(ramus_db_open(path, NULL, &db) == RAMUS_OK && db != NULL);
  if (!db) return;
  CHECK(ramus_db_snapshot(db, &snap) == RAMUS_OK);
  CHECK(ramus_snapshot_branch(snap, NULL, &br) == RAMUS_OK);
  CHECK(ramus_branch_open(br, &copts, &bconn) == RAMUS_OK);
  CHECK(scalar(bconn, "SELECT count(*) FROM t") == 1000);
  CHECK(scalar(bconn, "PRAGMA cache_size") == 500);
  CHECK(ramus_branch_open(br, NULL, &sconn) == RAMUS_BUSY && sconn == NULL);
  CHECK(ramus_branch_close(br) == RAMUS_BUSY);
  CHECK(ramus_db_close(db) == RAMUS_BUSY);
  CHECK(strstr(ramus_errmsg(), "still alive") != NULL);

  CHECK(ramus_snapshot_open(snap, &sconn) == RAMUS_OK);
  CHECK(scalar(sconn, "SELECT sum(x) FROM t") == 500500);
  CHECK(sqlite3_exec(sconn, "DELETE FROM t", NULL, NULL, NULL) == SQLITE_READONLY);

  CHECK(ramus_snapshot_name(snap, name, 4) == RAMUS_MISUSE);
  CHECK(ramus_snapshot_name(snap, name, sizeof name) == RAMUS_OK);
  snprintf(attach, sizeof attach, "ATTACH '%s' AS s", name);
  CHECK(sqlite3_open_v2(":memory:", &mem, SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI, NULL) == SQLITE_OK);
  CHECK(sqlite3_exec(mem, attach, NULL, NULL, NULL) == SQLITE_OK);
  CHECK(scalar(mem, "SELECT max(x) FROM s.t") == 1000);

  /* Write on the branch, snapshot it (refused inside a write transaction),
   * flatten the snapshot and read the file with stock SQLite. */
  CHECK(sqlite3_exec(bconn, "BEGIN; DELETE FROM t WHERE x > 600", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(ramus_branch_snapshot(br, &snap2) == RAMUS_BUSY && snap2 == NULL);
  CHECK(sqlite3_exec(bconn, "COMMIT", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(ramus_branch_snapshot(br, &snap2) == RAMUS_OK && snap2 != NULL);
  CHECK(ramus_flatten(snap2, path) == RAMUS_MISUSE); /* never over the base */
  CHECK(ramus_flatten(NULL, flat) == RAMUS_MISUSE);
  CHECK(ramus_flatten(snap2, NULL) == RAMUS_MISUSE);
  CHECK(ramus_flatten(snap2, flat) == RAMUS_OK);
  ramus_snapshot_release(snap2);
  CHECK(sqlite3_open_v2(flat, &plain, SQLITE_OPEN_READONLY, "unix") == SQLITE_OK);
  CHECK(scalar(plain, "SELECT count(*) FROM t") == 600);
  CHECK(scalar(plain, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check = 'ok'") == 1);
  sqlite3_close(plain);
  CHECK(scalar(sconn, "SELECT count(*) FROM t") == 1000); /* the base snapshot is unchanged */

  ramus_snapshot_release(snap); /* connections and the ATTACH keep it alive */
  CHECK(ramus_db_stats(db, &stats) == RAMUS_OK && stats.live_snapshots == 1 && stats.live_branches == 1);
  CHECK(scalar(sconn, "SELECT count(*) FROM t") == 1000);
  sqlite3_close(sconn);
  sqlite3_close(mem);
  sqlite3_close(bconn);
  CHECK(ramus_branch_close(br) == RAMUS_OK);
  CHECK(ramus_db_stats(db, &stats) == RAMUS_OK);
  CHECK(stats.live_snapshots == 0 && stats.live_branches == 0 && stats.overlay_bytes == 0);
  CHECK(ramus_db_close(db) == RAMUS_OK);
  unlink(path);
  unlink(flat);
}

static void count_page(void *ctx, uint32_t pgno) {
  (void)pgno;
  ++*(int *)ctx;
}

struct objects {
  int tables, other;
  char first[64];
};

static void on_object(void *ctx, const char *name, const char *type, uint32_t pages) {
  struct objects *o = ctx;
  if (strcmp(type, "table") == 0) {
    if (o->tables++ == 0) snprintf(o->first, sizeof o->first, "%s", name);
  } else {
    o->other++;
  }
  CHECK(pages > 0);
}

/* Forks, diff, diff_tables, the memory limit and stats through the C ABI. */
static void api_forks(void) {
  char path[512];
  const char *dir = getenv("TMPDIR");
  sqlite3 *plain = NULL, *pconn = NULL, *cconn = NULL;
  ramus_db *db = NULL;
  ramus_snapshot *base = NULL, *sp = NULL, *sc = NULL;
  ramus_branch *parent = NULL, *child = NULL;
  ramus_branch_options lim = {64 * 1024};
  ramus_branch_usage bst;
  ramus_stats stats;
  ramus_bounds bounds;
  struct objects objs;
  int n = 0, rc;

  snprintf(path, sizeof path, "%s/ramus_c_api_fork_%d.db", dir ? dir : "/tmp", (int)getpid());
  unlink(path);
  CHECK(sqlite3_open_v2(path, &plain, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, "unix") == SQLITE_OK);
  CHECK(sqlite3_exec(plain,
                     "CREATE TABLE a(x INTEGER PRIMARY KEY, y TEXT); CREATE TABLE b(z);"
                     "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i<2000)"
                     " INSERT INTO a SELECT i, printf('row %d', i) FROM r;",
                     NULL, NULL, NULL) == SQLITE_OK);
  sqlite3_close(plain);

  CHECK(ramus_db_open(path, NULL, &db) == RAMUS_OK);
  if (!db) return;
  CHECK(ramus_db_snapshot(db, &base) == RAMUS_OK);
  CHECK(ramus_snapshot_branch(base, NULL, &parent) == RAMUS_OK);
  CHECK(ramus_branch_open(parent, NULL, &pconn) == RAMUS_OK);
  CHECK(sqlite3_exec(pconn, "UPDATE a SET y = 'p' WHERE x <= 10", NULL, NULL, NULL) == SQLITE_OK);

  /* fork: the child sees the parent's committed state; writes stay apart */
  CHECK(sqlite3_exec(pconn, "BEGIN; INSERT INTO b VALUES (1)", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(ramus_branch_fork(parent, &lim, &child) == RAMUS_BUSY && child == NULL);
  CHECK(sqlite3_exec(pconn, "ROLLBACK", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(ramus_branch_fork(parent, &lim, &child) == RAMUS_OK && child != NULL);
  CHECK(ramus_branch_open(child, NULL, &cconn) == RAMUS_OK);
  CHECK(scalar(cconn, "SELECT count(*) FROM a WHERE y = 'p'") == 10);
  CHECK(sqlite3_exec(cconn, "INSERT INTO b VALUES (2)", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(scalar(pconn, "SELECT count(*) FROM b") == 0);

  /* diff and diff_tables: only table b changed */
  CHECK(ramus_branch_snapshot(parent, &sp) == RAMUS_OK);
  CHECK(ramus_branch_snapshot(child, &sc) == RAMUS_OK);
  CHECK(ramus_diff(sp, sc, NULL, NULL, NULL) == RAMUS_MISUSE);
  CHECK(ramus_diff(sp, sc, count_page, &n, &bounds) == RAMUS_OK);
  CHECK(n >= 1 && bounds.a_page_count == bounds.b_page_count);
  memset(&objs, 0, sizeof objs);
  CHECK(ramus_diff_tables(sp, sc, on_object, &objs) == RAMUS_OK);
  CHECK(objs.tables == 1 && strcmp(objs.first, "b") == 0);
  n = 0;
  CHECK(ramus_diff(sp, sp, count_page, &n, NULL) == RAMUS_OK && n == 0);

  /* memory limit: a big insert is refused with SQLITE_FULL, the branch is
   * unchanged and usable; raising the limit lets it through */
  rc = sqlite3_exec(cconn, "INSERT INTO b SELECT zeroblob(1000) FROM a", NULL, NULL, NULL);
  CHECK(rc == SQLITE_FULL);
  CHECK(scalar(cconn, "SELECT count(*) FROM b") == 1);
  CHECK(ramus_branch_stats(child, &bst) == RAMUS_OK);
  CHECK(bst.memory_limit == 64 * 1024 && bst.refusals >= 1 && !bst.poisoned);
  CHECK(bst.owned_bytes <= bst.memory_limit + 8 * 4096);
  CHECK(ramus_branch_set_limit(child, 0) == RAMUS_OK);
  CHECK(sqlite3_exec(cconn, "INSERT INTO b SELECT zeroblob(1000) FROM a", NULL, NULL, NULL) == SQLITE_OK);
  CHECK(scalar(cconn, "SELECT count(*) FROM b") == 2001);
  CHECK(ramus_branch_stats(child, &bst) == RAMUS_OK && bst.owned_bytes > 64 * 1024);
  CHECK(ramus_db_stats(db, &stats) == RAMUS_OK);
  CHECK(stats.branch_owned_bytes >= bst.owned_bytes && stats.poisoned_branches == 0);

  ramus_snapshot_release(sp);
  ramus_snapshot_release(sc);
  ramus_snapshot_release(base);
  sqlite3_close(cconn);
  sqlite3_close(pconn);
  CHECK(ramus_branch_close(child) == RAMUS_OK);
  CHECK(ramus_branch_close(parent) == RAMUS_OK);
  CHECK(ramus_db_stats(db, &stats) == RAMUS_OK);
  CHECK(stats.overlay_bytes == 0 && stats.branch_owned_bytes == 0 && stats.live_branches == 0);
  CHECK(ramus_db_close(db) == RAMUS_OK);
  unlink(path);
}

static int has_option(sqlite3 *db, const char *want) {
  sqlite3_stmt *st = NULL;
  int found = 0;
  if (sqlite3_prepare_v2(db, "PRAGMA compile_options", -1, &st, NULL) != SQLITE_OK) return 0;
  while (sqlite3_step(st) == SQLITE_ROW) {
    if (strcmp((const char *)sqlite3_column_text(st, 0), want) == 0) found = 1;
  }
  sqlite3_finalize(st);
  return found;
}

int main(void) {
  sqlite3 *db = NULL;
  sqlite3_vfs *ours, *dflt;

  CHECK(sqlite3_initialize() == SQLITE_OK);
  printf("c_api_test: SQLite %s (%s)\n", sqlite3_libversion(), sqlite3_sourceid());
  CHECK(strcmp(sqlite3_libversion(), SQLITE_VERSION) == 0);
  CHECK(sqlite3_threadsafe() == 2);

  ours = sqlite3_vfs_find(RAMUS_VFS_NAME);
  dflt = sqlite3_vfs_find(NULL);
  CHECK(ours != NULL);
  CHECK(dflt != NULL && ours != dflt);
  CHECK(dflt != NULL && strcmp(dflt->zName, "unix") == 0);

  CHECK(sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK);
  CHECK(has_option(db, "THREADSAFE=2"));
  CHECK(has_option(db, "ENABLE_DBSTAT_VTAB"));
  CHECK(has_option(db, "EXTRA_INIT=ramus_extra_init"));
  CHECK(!has_option(db, "DEBUG")); /* SQLITE_DEBUG never goes into the library */
  sqlite3_close(db);

  CHECK(strcmp(ramus_errstr(RAMUS_OK), "not an error") == 0);
  CHECK(strcmp(ramus_errstr(RAMUS_BUSY), ramus_errstr(RAMUS_FORMAT)) != 0);
  CHECK(strcmp(ramus_errstr(12345), "unknown ramus return code") == 0);
  CHECK(RAMUS_CORRUPT == 6 && strstr(ramus_errstr(RAMUS_CORRUPT), "poisoned") != NULL);

  api_round_trip();
  api_forks();

  if (failures) {
    fprintf(stderr, "c_api_test: %d failure(s)\n", failures);
    return 1;
  }
  printf("c_api_test: ok\n");
  return 0;
}
