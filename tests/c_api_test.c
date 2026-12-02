/*
 * The C ABI as a C program sees it: ramus.h compiles as strict C99, and a
 * program linked only against libramus.a gets our SQLite build with the
 * "ramus" VFS registered (not as the default). Run by `zig build test`.
 * Grows with the C API in later steps.
 */
#include <stdio.h>
#include <string.h>

#include "ramus.h"

static int failures = 0;

#define CHECK(cond)                                                        \
  do {                                                                     \
    if (!(cond)) {                                                         \
      fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
      failures++;                                                          \
    }                                                                      \
  } while (0)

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

  if (failures) {
    fprintf(stderr, "c_api_test: %d failure(s)\n", failures);
    return 1;
  }
  printf("c_api_test: ok\n");
  return 0;
}
