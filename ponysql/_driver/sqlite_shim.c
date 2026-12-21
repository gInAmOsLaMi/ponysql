/*
 * ponysql C shim.
 *
 * Wraps the libsqlite3 C API in a flat ABI for the Pony FFI: opaque
 * handles as void*, result codes as int32, strings as NUL-terminated C
 * strings. The sqlite3 prototypes are declared here rather than included
 * from <sqlite3.h> so the package builds on boxes that have only the
 * runtime library (libsqlite3.so.0) and no development headers; the
 * prototypes mirror sqlite3.h and are stable across sqlite versions.
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;

/* sqlite3 result codes used by this shim (sqlite3.h values). */
#define SQ_OK 0
#define SQ_ERROR 1
#define SQ_ROW 100
#define SQ_DONE 101

/* sqlite3_open_v2 flags (sqlite3.h values). */
#define SQ_OPEN_READWRITE 0x00000002
#define SQ_OPEN_CREATE 0x00000004

/* SQLITE_TRANSIENT: sqlite copies the bound text immediately. */
typedef void (*sqlite3_destructor_type)(void*);
#define SQ_TRANSIENT ((sqlite3_destructor_type)(intptr_t)-1)

/* libsqlite3 API (prototypes from sqlite3.h; stable ABI). */
int sqlite3_open_v2(const char *filename, sqlite3 **ppDb, int flags,
                    const char *zVfs);
int sqlite3_busy_timeout(sqlite3 *db, int ms);
int sqlite3_close_v2(sqlite3 *db);
int sqlite3_exec(sqlite3 *db, const char *zSql,
                 int (*xCallback)(void*, int, char**, char**), void *pArg,
                 char **pzErrMsg);
int sqlite3_prepare_v2(sqlite3 *db, const char *zSql, int nByte,
                       sqlite3_stmt **ppStmt, const char **pzTail);
int sqlite3_bind_parameter_count(sqlite3_stmt *stmt);
int sqlite3_bind_text(sqlite3_stmt *stmt, int idx, const char *zText,
                      int nByte, sqlite3_destructor_type xDel);
int sqlite3_bind_int64(sqlite3_stmt *stmt, int idx, long long value);
int sqlite3_bind_double(sqlite3_stmt *stmt, int idx, double value);
int sqlite3_bind_null(sqlite3_stmt *stmt, int idx);
int sqlite3_step(sqlite3_stmt *stmt);
int sqlite3_finalize(sqlite3_stmt *stmt);
int sqlite3_column_count(sqlite3_stmt *stmt);
const char *sqlite3_column_name(sqlite3_stmt *stmt, int iCol);
int sqlite3_column_type(sqlite3_stmt *stmt, int iCol);
long long sqlite3_column_int64(sqlite3_stmt *stmt, int iCol);
double sqlite3_column_double(sqlite3_stmt *stmt, int iCol);
const void *sqlite3_column_blob(sqlite3_stmt *stmt, int iCol);
int sqlite3_column_bytes(sqlite3_stmt *stmt, int iCol);
const char *sqlite3_errmsg(sqlite3 *db);
void sqlite3_free(void *ptr);

/* --- Shim functions (called from Pony via FFI) --- */

int32_t ponysql_open(const char *path, void **out_db) {
  sqlite3 *db = NULL;
  int rc;
  if (!path || !out_db) return SQ_ERROR;
  *out_db = NULL;
  rc = sqlite3_open_v2(path, &db, SQ_OPEN_READWRITE | SQ_OPEN_CREATE, NULL);
  /* sqlite3_open_v2 sets *ppDb even on failure; the handle stays valid
     for errmsg/close. Only an out-of-memory failure leaves it NULL. */
  *out_db = (void *)db;
  return (int32_t)rc;
}

int32_t ponysql_busy_timeout(void *db, int32_t ms) {
  if (!db) return SQ_ERROR;
  return (int32_t)sqlite3_busy_timeout((sqlite3 *)db, (int)ms);
}

int32_t ponysql_close_v2(void *db) {
  if (!db) return SQ_OK;
  return (int32_t)sqlite3_close_v2((sqlite3 *)db);
}

/* Returns the sqlite3_exec result. On failure *err_out points to a
   malloc'd error message the caller must release with ponysql_free; on
   success *err_out is NULL. */
int32_t ponysql_exec(void *db, const char *sql, char **err_out) {
  int rc;
  if (!db) return SQ_ERROR;
  if (err_out) *err_out = NULL;
  rc = sqlite3_exec((sqlite3 *)db, sql, NULL, NULL, err_out);
  return (int32_t)rc;
}

int32_t ponysql_prepare(void *db, const char *sql, int32_t sql_len,
                        void **out_stmt) {
  sqlite3_stmt *stmt = NULL;
  int rc;
  if (!db || !sql || !out_stmt) return SQ_ERROR;
  *out_stmt = NULL;
  rc = sqlite3_prepare_v2((sqlite3 *)db, sql, (int)sql_len, &stmt, NULL);
  *out_stmt = (void *)stmt;
  return (int32_t)rc;
}

int32_t ponysql_step(void *stmt) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_step((sqlite3_stmt *)stmt);
}

int32_t ponysql_finalize(void *stmt) {
  if (!stmt) return SQ_OK;
  return (int32_t)sqlite3_finalize((sqlite3_stmt *)stmt);
}

int32_t ponysql_bind_parameter_count(void *stmt) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_bind_parameter_count((sqlite3_stmt *)stmt);
}

int32_t ponysql_bind_text(void *stmt, int32_t idx, const char *text,
                          int32_t len) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_bind_text((sqlite3_stmt *)stmt, (int)idx, text,
                                    (int)len, SQ_TRANSIENT);
}

int32_t ponysql_bind_int64(void *stmt, int32_t idx, int64_t value) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_bind_int64((sqlite3_stmt *)stmt, (int)idx,
                                     (long long)value);
}

int32_t ponysql_bind_double(void *stmt, int32_t idx, double value) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_bind_double((sqlite3_stmt *)stmt, (int)idx, value);
}

int32_t ponysql_bind_null(void *stmt, int32_t idx) {
  if (!stmt) return SQ_ERROR;
  return (int32_t)sqlite3_bind_null((sqlite3_stmt *)stmt, (int)idx);
}

int32_t ponysql_column_count(void *stmt) {
  if (!stmt) return 0;
  return (int32_t)sqlite3_column_count((sqlite3_stmt *)stmt);
}

const char *ponysql_column_name(void *stmt, int32_t col) {
  const char *name;
  if (!stmt) return "";
  name = sqlite3_column_name((sqlite3_stmt *)stmt, (int)col);
  return name ? name : "";
}

int32_t ponysql_column_type(void *stmt, int32_t col) {
  if (!stmt) return 5; /* SQLITE_NULL */
  return (int32_t)sqlite3_column_type((sqlite3_stmt *)stmt, (int)col);
}

int64_t ponysql_column_int64(void *stmt, int32_t col) {
  if (!stmt) return 0;
  return (int64_t)sqlite3_column_int64((sqlite3_stmt *)stmt, (int)col);
}

double ponysql_column_double(void *stmt, int32_t col) {
  if (!stmt) return 0.0;
  return sqlite3_column_double((sqlite3_stmt *)stmt, (int)col);
}

const void *ponysql_column_blob(void *stmt, int32_t col) {
  if (!stmt) return NULL;
  return sqlite3_column_blob((sqlite3_stmt *)stmt, (int)col);
}

int32_t ponysql_column_bytes(void *stmt, int32_t col) {
  if (!stmt) return 0;
  return (int32_t)sqlite3_column_bytes((sqlite3_stmt *)stmt, (int)col);
}

const char *ponysql_errmsg(void *db) {
  if (!db) return "invalid database handle";
  return sqlite3_errmsg((sqlite3 *)db);
}

void ponysql_free(void *ptr) {
  sqlite3_free(ptr);
}
