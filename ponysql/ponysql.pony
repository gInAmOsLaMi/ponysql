"""
# ponysql

A pure-Pony wrapper around libsqlite3 for the atay stack: persist sessions
to a single portable SQLite file. No server, no subprocess, no ORM — a
worker-actor `Database` owns one `sqlite3*` connection and delivers rows
and errors as data through a notify interface.

```pony
use ponysql = "ponysql"

actor Main is ponysql.DBNotify
  new create(env: Env) =>
    let db = ponysql.Database
    db.open("sessions.db")
    db.exec("CREATE TABLE IF NOT EXISTS sessions(id TEXT)", this)
    db.query("SELECT id FROM sessions", this)

  be on_rows(rows: ponysql.Rows val) =>
    for row in rows.rows().values() do
      // row.cell(0)? ...
    end

  be on_query_error(code: I32, message: String) =>
    None
```

Linux only. Errors are values: failures arrive as `on_query_error` with
the sqlite result code and sqlite's own error message; nothing crashes the
process. See the README for design rules, API semantics and the libsqlite3
linking note.
"""

use driver = "_driver"

type Database is driver.Database
type DBNotify is driver.DBNotify
type Row is driver.Row
type Rows is driver.Rows
type DBValue is driver.DBValue
