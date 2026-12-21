# ponysql

A pure-Pony wrapper around libsqlite3 for the atay stack: persist sessions
to a single portable SQLite file. One C library, no server, no subprocess,
no ORM. The sibling of ponypq (PostgreSQL); where ponypq is an ASIO async
driver because PostgreSQL is a socket, ponysql is a synchronous in-process
library because SQLite is just a file.

Linux only. Built and tested on ponyc 0.78.2 and nightly (no
version-gated syntax).

## Design rules

- **Synchronous in-process library, worker-actor wrapper.** One `Database`
  actor owns one `sqlite3*` connection (exclusive, isolated state).
  Messages go in, results come back as data. There is no socket to poll,
  so nothing is handed to an event loop: no `pony_asio_event_*` anywhere.
  Messages to one `Database` are processed in order, so an
  `open`/`exec`/`query` sequence sent together runs in that order.
- **Errors are values, never crashes.** Failures arrive as
  `on_query_error(code, message)` carrying the sqlite result code and
  sqlite's own error message. Nothing raises, nothing panics.
- **Rows as data.** `on_rows` delivers a `Rows` value (column names plus
  rows of `DBValue` cells) across the actor boundary.
- **WAL on open.** Every open sets `journal_mode=WAL` and
  `synchronous=NORMAL`, plus a busy timeout (5000 ms default).

## Install

```json
{
  "packages": ["myapp"],
  "deps": [
    {"locator": "github.com/gInAmOsLaMi/ponysql.git", "version": "0.1.0"}
  ]
}
```

## API

```pony
use ponysql = "ponysql"

actor Main is ponysql.DBNotify
  new create(env: Env) =>
    let db = ponysql.Database
    db.open("sessions.db")                       // creates the file
    db.exec("CREATE TABLE IF NOT EXISTS sessions(id TEXT)", this)
    db.exec_params(                              // bind parameters: ? placeholders
      "INSERT INTO sessions VALUES (?)",
      recover val
        let p = Array[ponysql.DBValue]
        p.push("ses_1")
        p
      end,
      this)
    db.query("SELECT id FROM sessions", this)

  be on_rows(rows: ponysql.Rows val) =>
    for row in rows.rows().values() do
      // row.count(), row.cell(0)? -> DBValue
    end

  be on_query_error(code: I32, message: String) =>
    // sqlite result code + sqlite's error message, as data
    None
```

Behaviors (Pony has no overloading; the parameterized variants are
separate methods, matching ponypq/aslasql):

| Behavior | Meaning |
|---|---|
| `open(path, busy_timeout_ms = 5000)` | Open (or create) the file. Idempotent: opening an already-open database is a no-op. Failures are reported by the next exec/query. |
| `exec(sql, notify)` | Run one or more statements (`sqlite3_exec`). Success delivers empty rows. |
| `exec_params(sql, params, notify)` | Run one statement with bound parameters; rows, if any, are discarded. |
| `query(sql, notify)` | Run one statement, collecting rows. |
| `query_params(sql, params, notify)` | Run one statement with bound parameters, collecting rows. |
| `close()` | Close the connection. Idempotent; safe on a never-opened database. Close followed by open reopens. |

Types:

- `DBValue` — `(String val | I64 | F64 | None)`: what binds as a parameter
  and comes back as a column. sqlite `NULL` is `None`.
- `Row` — `count()`, `cell(idx)?` (raises if out of range).
- `Rows` — `columns()`, `rows()`, `row_count()`. All `val`: shared
  immutably across actor boundaries, no copies.
- `DBNotify` — `on_rows(rows)` / `on_query_error(code, message)`.

Bind parameters: `String val` binds TEXT, `I64` binds INTEGER, `F64` binds
REAL, `None` binds NULL. Column mapping back: INTEGER -> `I64`, REAL ->
`F64`, TEXT -> `String val`, NULL -> `None`. A parameter count mismatch
between the statement's `?` placeholders and the params array is reported
before stepping.

## Linking (the libsqlite3.so gotcha)

Debian 13 ships the runtime library (`libsqlite3.so.0`) but not the
development symlink (`libsqlite3.so`) or the headers unless
`libsqlite3-dev` is installed. Two measures make the package build either
way:

1. The C shim (`ponysql/_driver/sqlite_shim.c`) declares the sqlite3
   prototypes itself instead of including `<sqlite3.h>`, so no headers are
   needed. The prototypes mirror sqlite3.h and are stable across sqlite
   versions.
2. Linking uses `-lsqlite3`. On a box with `libsqlite3-dev` (like CI) that
   just works. On a runtime-only box, create the symlink in a scratch
   directory and put it on the linker search path:

```sh
mkdir -p ~/sqlite-link
ln -s /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 ~/sqlite-link/libsqlite3.so
```

`ponysql/_driver/_driver.pony` carries:

```pony
use "lib:sqlite3"
use "path:/home/pony/sqlite-link"
```

The `path:` directive adds the directory to the linker search path (and
rpath). Where the directory does not exist the linker ignores it, so the
directive is harmless on boxes that have the real dev symlink — adjust or
drop the path if your runtime library lives elsewhere or the dev symlink
exists. Note: there is no `ldflag:` use scheme in ponyc; `path:` is the
mechanism for extra linker search directories.

## Build and test

```sh
ponyc -o build -b ponysql-test ponysql
./build/ponysql-test
```

The suite covers open/close idempotency, exec DDL (multi-statement),
insert+query round-trips with bound text/int/real/NULL parameters, the WAL
pragma, the busy timeout (asserted via a locked-database contention test),
errors as values (bad SQL, parameter mismatch, use-after-close) and a
unicode round-trip.

## Limitations (0.1)

- BLOB columns are delivered as `String` (raw bytes); binary round-trips
  are not supported yet.
- One statement per `query`/`query_params`; `exec` runs multiple
  statements.
- Linux only.

## License

MIT — see LICENSE.
