"""
Driver subpackage: all libsqlite3 FFI declarations and the Database worker
actor live here. sqlite is a synchronous in-process library — there is no
socket to poll — so this is a worker-actor wrapper, not an async driver:
one actor owns one sqlite3* connection, messages go in, results come back
as data. No ASIO event registration anywhere.

The C shim (sqlite_shim.c in this directory) wraps the sqlite3 C API in a
flat ABI: opaque handles as void*, result codes as int32, strings as
NUL-terminated C strings. The sqlite3 prototypes are declared in the shim
itself, so the package builds without libsqlite3-dev — the runtime library
libsqlite3.so.0 is enough (see README "Linking").
"""

use "lib:sqlite3"

// Linker search path for the libsqlite3.so development symlink. On a box
// with libsqlite3-dev installed this directory does not exist and the
// linker ignores it. On a runtime-only box (Debian 13 ships
// libsqlite3.so.0 but not the .so symlink) point it at a directory
// holding:
//   ln -s /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 <dir>/libsqlite3.so
// See README "Linking".
use "path:/home/eplok/sqlite-link"

// --- FFI declarations (implemented by sqlite_shim.c) ---

// Connection lifecycle
use @ponysql_open[I32](path: Pointer[U8] tag, out_db: Pointer[Pointer[None]])
use @ponysql_busy_timeout[I32](db: Pointer[None], ms: I32)
use @ponysql_close_v2[I32](db: Pointer[None])

// Statement execution
use @ponysql_exec[I32](
  db: Pointer[None], sql: Pointer[U8] tag, err_out: Pointer[Pointer[U8]])
use @ponysql_prepare[I32](
  db: Pointer[None],
  sql: Pointer[U8] tag,
  sql_len: I32,
  out_stmt: Pointer[Pointer[None]])
use @ponysql_step[I32](stmt: Pointer[None])
use @ponysql_finalize[I32](stmt: Pointer[None])

// Parameter binding (indices are 1-based)
use @ponysql_bind_parameter_count[I32](stmt: Pointer[None])
use @ponysql_bind_text[I32](
  stmt: Pointer[None], idx: I32, text: Pointer[U8] tag, len: I32)
use @ponysql_bind_int64[I32](stmt: Pointer[None], idx: I32, value: I64)
use @ponysql_bind_double[I32](stmt: Pointer[None], idx: I32, value: F64)
use @ponysql_bind_null[I32](stmt: Pointer[None], idx: I32)

// Column access. Pointers returned by column_name/column_blob are
// borrowed: valid until the next step (or finalize), so copy before
// stepping further.
use @ponysql_column_count[I32](stmt: Pointer[None])
use @ponysql_column_name[Pointer[U8]](stmt: Pointer[None], col: I32)
use @ponysql_column_type[I32](stmt: Pointer[None], col: I32)
use @ponysql_column_int64[I64](stmt: Pointer[None], col: I32)
use @ponysql_column_double[F64](stmt: Pointer[None], col: I32)
use @ponysql_column_blob[Pointer[U8]](stmt: Pointer[None], col: I32)
use @ponysql_column_bytes[I32](stmt: Pointer[None], col: I32)

// Error reporting and memory
use @ponysql_errmsg[Pointer[U8]](db: Pointer[None])
use @ponysql_free[None](ptr: Pointer[U8] tag)

// libc helpers for copying C buffers into Pony-owned strings
use @strlen[USize](s: Pointer[U8] tag)
use @memcpy[Pointer[None]](
  dst: Pointer[None] tag, src: Pointer[None] tag, n: USize)

// sqlite result codes and column types this wrapper surfaces.
primitive _Sqlite
  fun ok(): I32 => 0
  fun err(): I32 => 1
  fun busy(): I32 => 5
  fun row(): I32 => 100
  fun done(): I32 => 101

  fun col_integer(): I32 => 1
  fun col_float(): I32 => 2
  fun col_text(): I32 => 3
  fun col_blob(): I32 => 4
  fun col_null(): I32 => 5

// Copies len bytes from a C buffer into a new Pony String, or a
// NUL-terminated C string. A primitive so it is sendable and usable
// inside recover blocks.
primitive _Bytes
  fun copy(ptr: Pointer[U8], len: USize): String =>
    if ptr.is_null() or (len == USize(0)) then
      return ""
    end
    let bytes = recover iso Array[U8].init(0, len) end
    @memcpy(bytes.cpointer(), ptr, len)
    String.from_iso_array(consume bytes)

  fun copy_cstring(ptr: Pointer[U8]): String =>
    if ptr.is_null() then
      return ""
    end
    copy(ptr, @strlen(ptr))

// A value that round-trips through sqlite: bound as a parameter, delivered
// as a column. BLOB columns are delivered as String (0.1 limitation:
// binary round-trips are not supported).
type DBValue is (String val | I64 | F64 | None)

// One row of a query result: the cells in column order.
class val Row
  let _cells: Array[DBValue] val

  new val create(cells': Array[DBValue] val) =>
    _cells = cells'

  // The number of columns in this row.
  fun box count(): USize =>
    _cells.size()

  // The cell at idx. Raises if idx is out of range.
  fun box cell(idx: USize): DBValue ? =>
    _cells(idx)?

// A query result: the column names and the rows.
class val Rows
  let _columns: Array[String val] val
  let _rows: Array[Row] val

  new val create(columns': Array[String val] val, rows': Array[Row] val) =>
    _columns = columns'
    _rows = rows'

  // The column names, in order.
  fun box columns(): Array[String val] val =>
    _columns

  // The rows, in order.
  fun box rows(): Array[Row] val =>
    _rows

  // The number of rows.
  fun box row_count(): USize =>
    _rows.size()

// Notified of operation results. on_rows delivers success (empty for
// exec); on_query_error delivers a failure as data: the sqlite result code
// and the sqlite error message. Errors are values; nothing crashes.
interface tag DBNotify
  be on_rows(rows: Rows val)
  be on_query_error(code: I32, message: String)

// The database: one actor per sqlite3* connection. open is idempotent (a
// second open while open is a no-op); close on a closed or never-opened
// database is a no-op; close followed by open reopens. Every open sets
// busy_timeout (default 5000 ms), journal_mode=WAL and synchronous=NORMAL.
// Open failures are stored and delivered by the next exec/query as
// on_query_error. Messages to one Database are processed in order, so
// open/exec/query sequences sent together run in that order.
actor Database
  var _db: Pointer[None] = Pointer[None]
  var _open: Bool = false
  var _open_err_code: I32 = 0
  var _open_err_msg: String = ""

  new create() =>
    None

  // Open (or create) the database file at path. Idempotent: opening an
  // already-open database is a no-op. Failures are reported by the next
  // exec/query. The busy timeout is in milliseconds: while it is set,
  // sqlite retries a locked database before returning SQLITE_BUSY; 0
  // makes locking errors immediate.
  be open(path: String, busy_timeout_ms: U64 = 5000) =>
    _open_impl(path, busy_timeout_ms)

  fun ref _open_impl(path: String, busy_timeout_ms: U64) =>
    if _open then
      return
    end
    var handle: Pointer[None] = Pointer[None]
    let rc = @ponysql_open(path.cstring(), addressof handle)
    if rc != 0 then
      // sqlite3_open_v2 documents that the handle is set even on failure
      // and remains valid for errmsg/close; only a NULL handle (out of
      // memory) carries no message.
      _open_err_code = rc
      _open_err_msg = _errmsg(handle)
      if not handle.is_null() then
        @ponysql_close_v2(handle)
      end
      return
    end
    @ponysql_busy_timeout(handle, busy_timeout_ms.i32())
    // WAL + synchronous=NORMAL on every open (design rule). A pragma
    // failure here is not fatal: a filesystem without WAL support keeps
    // the default journal mode.
    _exec_pragma(handle, "PRAGMA journal_mode=WAL")
    _exec_pragma(handle, "PRAGMA synchronous=NORMAL")
    _open_err_code = 0
    _open_err_msg = ""
    _db = handle
    _open = true

  fun ref _exec_pragma(db: Pointer[None], sql: String) =>
    var err: Pointer[U8] = Pointer[U8]
    // The pragma result is discarded: a pragma failure (e.g. a filesystem
    // without WAL support) is not fatal for the open.
    @ponysql_exec(db, sql.cstring(), addressof err)
    if not err.is_null() then
      @ponysql_free(err)
    end

  // Execute one or more statements (sqlite3_exec). Success delivers empty
  // rows; failure delivers the sqlite code and message.
  be exec(sql: String, notify: DBNotify tag) =>
    if not _open then
      _deliver_not_open(notify)
      return
    end
    var err: Pointer[U8] = Pointer[U8]
    let rc = @ponysql_exec(_db, sql.cstring(), addressof err)
    if rc != 0 then
      let msg = _take_error(err)
      notify.on_query_error(rc, msg)
      return
    end
    notify.on_rows(_empty_rows())

  // Execute one statement with bound parameters (? placeholders). Rows,
  // if any, are discarded; this is exec for parameterized writes.
  be exec_params(
    sql: String,
    params: Array[DBValue] val,
    notify: DBNotify tag)
    =>
    _prepare_run(sql, params, notify, false)

  // Run one statement, collecting rows.
  be query(sql: String, notify: DBNotify tag) =>
    _prepare_run(sql, None, notify, true)

  // Run one statement with bound parameters (? placeholders), collecting
  // rows.
  be query_params(
    sql: String,
    params: Array[DBValue] val,
    notify: DBNotify tag)
    =>
    _prepare_run(sql, params, notify, true)

  // Close the connection. Idempotent; safe on a never-opened database.
  be close() =>
    if _open and (not _db.is_null()) then
      @ponysql_close_v2(_db)
    end
    _db = Pointer[None]
    _open = false
    _open_err_code = 0
    _open_err_msg = ""

  fun ref _deliver_not_open(notify: DBNotify tag) =>
    if _open_err_code != 0 then
      notify.on_query_error(_open_err_code, _open_err_msg)
    else
      notify.on_query_error(_Sqlite.err(), "database not open")
    end

  fun ref _take_error(err: Pointer[U8]): String =>
    // err is sqlite3_exec's malloc'd message (NULL on success); fall back
    // to the connection's error message.
    if not err.is_null() then
      let msg = _Bytes.copy_cstring(err)
      @ponysql_free(err)
      msg
    else
      _errmsg(_db)
    end

  fun _errmsg(db: Pointer[None]): String =>
    _Bytes.copy_cstring(@ponysql_errmsg(db))

  fun ref _empty_rows(): Rows val =>
    Rows(
      recover val Array[String val] end,
      recover val Array[Row] end)

  fun ref _prepare_run(
    sql: String,
    params: (Array[DBValue] val | None),
    notify: DBNotify tag,
    collect: Bool)
    =>
    if not _open then
      _deliver_not_open(notify)
      return
    end
    var stmt: Pointer[None] = Pointer[None]
    let rc =
      @ponysql_prepare(_db, sql.cstring(), sql.size().i32(), addressof stmt)
    if rc != 0 then
      notify.on_query_error(rc, _errmsg(_db))
      return
    end

    // Bind parameters, 1-based. A parameter count mismatch or a bind
    // failure is reported before stepping.
    match params
    | None =>
      if @ponysql_bind_parameter_count(stmt) > 0 then
        @ponysql_finalize(stmt)
        notify.on_query_error(
          _Sqlite.err(), "statement expects bind parameters, none given")
        return
      end
    | let ps: Array[DBValue] val =>
      let expected = @ponysql_bind_parameter_count(stmt).usize()
      if expected != ps.size() then
        @ponysql_finalize(stmt)
        notify.on_query_error(
          _Sqlite.err(),
          "bind parameter count mismatch: statement wants "
            + expected.string() + ", got " + ps.size().string())
        return
      end
      var idx: I32 = 1
      var bind_rc: I32 = 0
      for v in ps.values() do
        bind_rc =
          match v
          | let s: String val =>
            @ponysql_bind_text(stmt, idx, s.cstring(), s.size().i32())
          | let i: I64 =>
            @ponysql_bind_int64(stmt, idx, i)
          | let f: F64 =>
            @ponysql_bind_double(stmt, idx, f)
          | None =>
            @ponysql_bind_null(stmt, idx)
          end
        if bind_rc != 0 then
          break
        end
        idx = idx + 1
      end
      if bind_rc != 0 then
        @ponysql_finalize(stmt)
        notify.on_query_error(bind_rc, _errmsg(_db))
        return
      end
    end

    // Column names: borrowed pointers, valid until finalize — copy them
    // now, before stepping.
    let ncols = @ponysql_column_count(stmt).usize()
    let columns = recover val
      let cols = Array[String val](ncols)
      var c = USize(0)
      while c < ncols do
        let name = _Bytes.copy_cstring(@ponysql_column_name(stmt, c.i32()))
        cols.push(consume name)
        c = c + 1
      end
      cols
    end

    // Step through the rows. Column data is borrowed and dies at the next
    // step, so every cell is copied into a Pony-owned value immediately.
    var step_rc: I32 = 0
    let rows = recover val
      let rs = Array[Row]
      step_rc = @ponysql_step(stmt)
      while step_rc == _Sqlite.row() do
        let cells = recover val
          let cs = Array[DBValue](ncols)
          var c = USize(0)
          while c < ncols do
            match @ponysql_column_type(stmt, c.i32())
            | _Sqlite.col_integer() =>
              cs.push(@ponysql_column_int64(stmt, c.i32()))
            | _Sqlite.col_float() =>
              cs.push(@ponysql_column_double(stmt, c.i32()))
            | _Sqlite.col_text() =>
              let s = _Bytes.copy(
                @ponysql_column_blob(stmt, c.i32()),
                @ponysql_column_bytes(stmt, c.i32()).usize())
              cs.push(consume s)
            | _Sqlite.col_blob() =>
              // 0.1 limitation: BLOBs arrive as String (raw bytes).
              let s = _Bytes.copy(
                @ponysql_column_blob(stmt, c.i32()),
                @ponysql_column_bytes(stmt, c.i32()).usize())
              cs.push(consume s)
            | _Sqlite.col_null() =>
              cs.push(None)
            else
              // Unknown column type: treat as NULL.
              cs.push(None)
            end
            c = c + 1
          end
          cs
        end
        rs.push(Row(cells))
        step_rc = @ponysql_step(stmt)
      end
      rs
    end
    @ponysql_finalize(stmt)

    if step_rc != _Sqlite.done() then
      notify.on_query_error(step_rc, _errmsg(_db))
      return
    end
    if collect then
      notify.on_rows(Rows(columns, rows))
    else
      notify.on_rows(_empty_rows())
    end
