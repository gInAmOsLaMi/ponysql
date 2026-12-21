use "pony_test"
use "time"

actor \nodoc\ Main is TestList
  new create(env: Env) =>
    PonyTest(env, this)

  new make() =>
    None

  fun tag tests(test: PonyTest) =>
    test(_TestOpenCloseIdempotency)
    test(_TestExecDDL)
    test(_TestRoundTripParams)
    test(_TestWalPragma)
    test(_TestBusyTimeout)
    test(_TestErrorAsValue)
    test(_TestUnicodeRoundTrip)

// --- helpers ---

// A unique database path per run: tests run concurrently and reruns must
// not see stale tables. The files stay in /tmp; the OS reclaims them.
primitive _Tmp
  fun path(name: String): String =>
    "/tmp/ponysql_test_" + name + "_" + Time.nanos().string() + ".db"

// A notify that checks the delivered rows against expected rows (or an
// expected error), then completes the named test action.
actor \nodoc\ _ResultExpect is DBNotify
  let _h: TestHelper
  let _action: String
  let _want_rows: Array[Row] val
  let _want_error: Bool
  let _err_msg_has: String

  new create(
    h: TestHelper,
    action: String,
    want_rows: Array[Row] val,
    want_error: Bool,
    err_msg_has: String)
  =>
    _h = h
    _action = action
    _want_rows = want_rows
    _want_error = want_error
    _err_msg_has = err_msg_has

  be on_rows(rows: Rows val) =>
    if _want_error then
      _h.fail("expected an error, got rows")
      _h.complete_action(_action)
      return
    end
    _check_rows(rows)
    _h.complete_action(_action)

  be on_query_error(code: I32, message: String) =>
    if not _want_error then
      _h.fail(("unexpected error: " + code.string() + ": " + message))
      _h.complete_action(_action)
      return
    end
    if code == 0 then
      _h.fail("error code must be non-zero")
    end
    if (_err_msg_has != "") and (not message.contains(_err_msg_has)) then
      _h.fail(("error message '" + message + "' does not contain '" +
        _err_msg_has + "'"))
    end
    _h.complete_action(_action)

  fun ref _check_rows(rows: Rows val) =>
    if rows.row_count() != _want_rows.size() then
      _h.fail(("row count " + rows.row_count().string() + " != " +
        _want_rows.size().string()))
      return
    end
    var r = USize(0)
    while r < rows.row_count() do
      let want =
        try _want_rows(r)?
        else
          _h.fail("expected row missing")
          return
        end
      _check_row(rows, r, want)
      r = r + 1
    end

  fun ref _check_row(rows: Rows val, r: USize, want: Row) =>
    let row =
      try rows.rows()(r)?
      else
        _h.fail("row access failed")
        return
      end
    if row.count() != want.count() then
      _h.fail(("column count " + row.count().string() + " != " +
        want.count().string()))
      return
    end
    var c = USize(0)
    while c < row.count() do
      let got =
        try row.cell(c)?
        else
          _h.fail("cell access failed")
          return
        end
      let w =
        try want.cell(c)?
        else
          _h.fail("expected cell missing")
          return
        end
      _check_cell(got, w)
      c = c + 1
    end

  fun ref _check_cell(got: DBValue, want: DBValue) =>
    match (got, want)
    | (let a: String val, let b: String val) =>
      _h.assert_eq[String](b, a)
    | (let a: I64, let b: I64) =>
      _h.assert_eq[I64](b, a)
    | (let a: F64, let b: F64) =>
      if a != b then
        _h.fail(("F64 mismatch: got " + a.string() + ", want " +
          b.string()))
      end
    | (None, None) =>
      None
    else
      _h.fail("cell type mismatch")
    end

// Builds the expectation objects tests hand to Database notifies.
primitive _Expect
  // Expects exactly the given rows (cell-by-cell comparison).
  fun rows(
    h: TestHelper,
    action: String,
    want: Array[Row] val): _ResultExpect
  =>
    _ResultExpect(h, action, want, false, "")

  // Expects success with zero rows (exec).
  fun empty(h: TestHelper, action: String): _ResultExpect =>
    _ResultExpect(h, action, recover val Array[Row] end, false, "")

  // Expects an error whose message contains msg_has ("" accepts any).
  fun err(h: TestHelper, action: String, msg_has: String): _ResultExpect =>
    _ResultExpect(h, action, recover val Array[Row] end, true, msg_has)

  // Expects exactly one row with one cell equal to want.
  fun single_cell(
    h: TestHelper,
    action: String,
    want: DBValue): _ResultExpect
  =>
    _ResultExpect(h, action,
      recover val
        let rs = Array[Row]
        rs.push(Row(recover val
          let cells = Array[DBValue]
          cells.push(want)
          cells
        end))
        rs
      end,
      false, "")

// Completes the named action and, on success, fires the second
// connection's write so it contends with the lock the first connection
// holds (busy-timeout test).
actor \nodoc\ _LockThenInsert is DBNotify
  let _h: TestHelper
  let _action: String
  let _b: Database tag
  let _insert_action: String

  new create(
    h: TestHelper,
    action: String,
    b: Database tag,
    insert_action: String)
  =>
    _h = h
    _action = action
    _b = b
    _insert_action = insert_action

  be on_rows(rows: Rows val) =>
    _h.complete_action(_action)
    _b.exec("INSERT INTO t VALUES (1)",
      _BusyChecker(_h, _insert_action, Time.nanos()))

  be on_query_error(code: I32, message: String) =>
    _h.fail(("lock setup failed: " + code.string() + ": " + message))
    _h.complete_action(_action)

// Asserts the busy error arrived only after the busy timeout elapsed and
// carries sqlite's "locked" message.
actor \nodoc\ _BusyChecker is DBNotify
  let _h: TestHelper
  let _action: String
  let _start_ns: U64

  new create(h: TestHelper, action: String, start_ns: U64) =>
    _h = h
    _action = action
    _start_ns = start_ns

  be on_rows(rows: Rows val) =>
    _h.fail("expected SQLITE_BUSY, got rows")
    _h.complete_action(_action)

  be on_query_error(code: I32, message: String) =>
    let elapsed_ns = Time.nanos() - _start_ns
    if elapsed_ns < 100_000_000 then
      _h.fail(("busy error after only " + elapsed_ns.string() +
        " ns: busy_timeout was not honored"))
    end
    if not message.contains("locked") then
      _h.fail(("error message '" + message + "' does not contain 'locked'"))
    end
    _h.complete_action(_action)

// --- tests ---

class \nodoc\ iso _TestOpenCloseIdempotency is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/open-close-idempotency"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("open-close")
    h.expect_action("query-before-open")
    h.expect_action("first-query")
    h.expect_action("reopen-query")
    let db = Database
    _db = db
    // Using a never-opened database is an error value, not a crash.
    db.query("SELECT 1", _Expect.err(h, "query-before-open", "not open"))
    db.open(path)
    db.open(path) // idempotent: the second open is a no-op
    db.query("SELECT 1", _Expect.single_cell(h, "first-query", I64(1)))
    db.close()
    db.close() // idempotent: closing twice is safe
    db.open(path) // reopen after close works
    db.query("SELECT 2", _Expect.single_cell(h, "reopen-query", I64(2)))

class \nodoc\ iso _TestExecDDL is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/exec-ddl"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("ddl")
    h.expect_action("create")
    h.expect_action("count")
    let db = Database
    _db = db
    db.open(path)
    // exec runs multiple statements in one call (sqlite3_exec).
    db.exec(
      "CREATE TABLE t(x INTEGER, y TEXT); CREATE INDEX idx_t_x ON t(x);",
      _Expect.empty(h, "create"))
    db.query("SELECT count(*) FROM t",
      _Expect.single_cell(h, "count", I64(0)))

class \nodoc\ iso _TestRoundTripParams is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/round-trip-params"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("roundtrip")
    h.expect_action("ddl")
    h.expect_action("insert-1")
    h.expect_action("insert-2")
    h.expect_action("select")
    let db = Database
    _db = db
    db.open(path)
    db.exec(
      "CREATE TABLE items(id INTEGER, name TEXT, score REAL, note TEXT)",
      _Expect.empty(h, "ddl"))
    // Bind parameters round-trip: text, int, real and NULL.
    db.exec_params("INSERT INTO items VALUES (?, ?, ?, ?)",
      recover val
        let a = Array[DBValue](4)
        a.push(I64(1))
        a.push("hello")
        a.push(F64(3.14))
        a.push(None)
        a
      end,
      _Expect.empty(h, "insert-1"))
    db.exec_params("INSERT INTO items VALUES (?, ?, ?, ?)",
      recover val
        let a = Array[DBValue](4)
        a.push(I64(2))
        a.push("wörld")
        a.push(F64(2.5))
        a.push("note")
        a
      end,
      _Expect.empty(h, "insert-2"))
    db.query("SELECT id, name, score, note FROM items",
      _Expect.rows(h, "select",
        recover val
          let rs = Array[Row]
          rs.push(Row(recover val
            let c = Array[DBValue](4)
            c.push(I64(1))
            c.push("hello")
            c.push(F64(3.14))
            c.push(None)
            c
          end))
          rs.push(Row(recover val
            let c = Array[DBValue](4)
            c.push(I64(2))
            c.push("wörld")
            c.push(F64(2.5))
            c.push("note")
            c
          end))
          rs
        end))

class \nodoc\ iso _TestWalPragma is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/wal-pragma"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("wal")
    h.expect_action("wal")
    let db = Database
    _db = db
    db.open(path)
    // Every open sets journal_mode=WAL; the pragma reports it back.
    db.query("PRAGMA journal_mode",
      _Expect.single_cell(h, "wal", "wal"))

class \nodoc\ iso _TestBusyTimeout is UnitTest
  var _db_a: (Database | None) = None
  var _db_b: (Database | None) = None

  fun name(): String => "ponysql/busy-timeout"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("busy")
    h.expect_action("a-ddl")
    h.expect_action("a-begin")
    h.expect_action("a-insert")
    h.expect_action("b-insert")
    let a = Database
    let b = Database
    _db_a = a
    _db_b = b
    a.open(path)
    a.exec("CREATE TABLE t(x INTEGER)", _Expect.empty(h, "a-ddl"))
    // b's open is queued before the lock is taken; per-actor mailbox
    // ordering guarantees b processes it before the insert below.
    b.open(path, 200)
    // Connection a starts a write transaction and writes, so it holds the
    // database write lock until it commits.
    a.exec("BEGIN IMMEDIATE", _Expect.empty(h, "a-begin"))
    a.exec("INSERT INTO t VALUES (0)",
      _LockThenInsert(h, "a-insert", b, "b-insert"))
    // b's insert must fail with SQLITE_BUSY only after its 200 ms busy
    // timeout has elapsed (without busy_timeout it would fail at once).

class \nodoc\ iso _TestErrorAsValue is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/error-as-value"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("errors")
    h.expect_action("bad-query")
    h.expect_action("bad-exec")
    h.expect_action("param-mismatch")
    h.expect_action("after-close")
    let db = Database
    _db = db
    db.open(path)
    // Bad SQL is an error value: the sqlite code and message, no crash.
    db.query("SELECT * FROM no_such_table",
      _Expect.err(h, "bad-query", "no such table"))
    db.exec("THIS IS NOT SQL", _Expect.err(h, "bad-exec", "syntax"))
    // Bind parameter count mismatch is caught before stepping.
    db.query_params("SELECT ?",
      recover val Array[DBValue] end,
      _Expect.err(h, "param-mismatch", "mismatch"))
    db.close()
    db.query("SELECT 1", _Expect.err(h, "after-close", "not open"))

class \nodoc\ iso _TestUnicodeRoundTrip is UnitTest
  var _db: (Database | None) = None

  fun name(): String => "ponysql/unicode-round-trip"

  fun ref apply(h: TestHelper) =>
    h.long_test(30_000_000_000)
    let path = _Tmp.path("unicode")
    h.expect_action("ddl")
    h.expect_action("insert")
    h.expect_action("select")
    let db = Database
    _db = db
    db.open(path)
    db.exec("CREATE TABLE u(t TEXT)", _Expect.empty(h, "ddl"))
    // The literal below is duplicated in the expected row on purpose:
    // insert and select must agree byte-for-byte.
    db.exec_params("INSERT INTO u VALUES (?)",
      recover val
        let a = Array[DBValue](1)
        a.push("Ɛpong! 日本語 🦄 café — ünïcödé ✓")
        a
      end,
      _Expect.empty(h, "insert"))
    db.query("SELECT t FROM u",
      _Expect.single_cell(
        h, "select", "Ɛpong! 日本語 🦄 café — ünïcödé ✓"))
