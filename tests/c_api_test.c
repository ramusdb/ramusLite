/*
 * The C ABI as a C program sees it: ramus.h compiles as strict C99, and a
 * program linked only against libramus.a gets our SQLite build with the
 * "ramus" VFS registered (not as the default), and the implemented part of
 * the C API works from C (step 2: db, snapshots, branches, connections,
 * ATTACH by name, busy cases, error messages). Run by `zig build test`.
 * Grows with the C API in later steps.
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
  CHECK(ramus_snapshot_branch(snap, &br) == RAMUS_OK);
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

  api_round_trip();

  if (failures) {
    fprintf(stderr, "c_api_test: %d failure(s)\n", failures);
    return 1;
  }
  printf("c_api_test: ok\n");
  return 0;
}
