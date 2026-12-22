# Databases

Saci connects through `Saci::Record`, which wraps `crystal-db` and detects
the adapter from a URL. The application owns the driver requires (add
`crystal-pg` or `crystal-mysql` to `shard.yml` and require them yourself;
SQLite apps link nothing extra). See
[Installation](../getting-started/installation.md) and
[First app](../getting-started/first-app.md) for driver and database
setup. This guide covers configuration and URLs, the connection pool,
multiple databases and replicas, transactions, bulk writes and adapter
differences.

## Connecting

The usual boot sequence resolves a URL and calls `Record.connect`:

```crystal
# src/<app>.cr and db/migrate.cr use the same convention
env_name = ENV.fetch("APP_ENV", "development")
db_url = Saci::ConfigFile.database_url(env_name) ||
         ENV.fetch("DATABASE_URL", "sqlite3://./db/myapp_#{env_name}.db")
Saci::Record.connect(db_url)
```

`Record.connect(url, search_path: nil)` opens the URL, sets it as the
`"primary"` database and records its adapter. `Record.establish_connection(name,
url, search_path: nil)` registers any named database and returns the
`DB::Database`; passing `"primary"` replaces the primary. `Record.connection
= DB.open(url)` assigns a primary handle directly. Assigning a closed database raises
`ArgumentError`. For PostgreSQL and MySQL, use `Record.connect` or
`Record.establish_connection`: `connection=` currently classifies a
previously unseen primary handle as SQLite and runs SQLite pragmas on it.
`Record.adapter_for_url` detects `sqlite3:` (including `sqlite3::memory:`),
`postgres://`/`postgresql://` and `mysql://` and raises `ArgumentError` for
any other scheme before opening anything.

Connection resolution precedence:

1. A registered `Saci::Record.connect_with { |env| ... }` block (for apps
   that connect through their own code).
2. `config/database.yml` for the current `APP_ENV` through
   `Saci::ConfigFile.database_url`.
3. `DATABASE_URL`.
4. The generated default `sqlite3://./db/<app>_<env>.db`.

CLI runners (`saci runner`, `console`, `task`, `initializers`, `db:seed`,
`db:seed:replant`) load initializers and call `Record.connect_app(env,
default)`, deferring the connection until the first database lookup. A
seed file that connects itself therefore never creates the default SQLite
file. Register custom app connection code from an initializer:

```crystal
# config/initializers/databases.cr
require "../databases"
Saci::Record.connect_with { |env| MyApp::Databases.connect!(env) }
```

### config/database.yml

`config/database.yml` has one section per `APP_ENV`. `Saci.config_for(:database)`
returns the section for the current environment; keys can be read as
strings or symbols. `Saci::ConfigFile.database_url` reads `url:` when present
(normally `<%= ENV["DATABASE_URL"] %>`), otherwise assembles a URL from
`adapter`, `database`, `host`, `port`, `username`/`user` and `password`:

```yaml
development:
  url: <%= ENV["DATABASE_URL"] %>
  adapter: postgres
  host: <%= ENV.fetch("DB_HOST", "127.0.0.1") %>
  port: 5432
  username: myapp
  password: <%= ENV["DB_PASSWORD"] %>
  database: myapp_development
```

Only `<%= ENV["NAME"] %>` and `<%= ENV.fetch("NAME", "default") %>` are
interpolated; there is no arbitrary ERB. `ENV.fetch("NAME")` without a
default raises `Saci::ConfigFile::Error` when the variable is unset.
Adapter names `sqlite`/`sqlite3`, `postgres`/`postgresql`/`postgis` and
`mysql`/`mysql2`/`trilogy` are recognized. Missing files or sections
produce an empty section so env-var defaults continue to work. The helper
only reads the URL-related keys; a `pool:` or `timeout:` key in YAML is
not passed to the connection pool unless your app uses it explicitly (put
pool options in the URL instead).
See `../reference/configuration.md` for `.env` loading and other config
files.

### Adapter URLs and options

| Adapter | URL shape | Saci and driver options |
|---|---|---|
| SQLite | `sqlite3://./db/app.db` | Driver pragmas: `busy_timeout`, `cache_size`, `foreign_keys`, `journal_mode`, `synchronous`, `wal_autocheckpoint`; Saci applies WAL and `busy_timeout=5000` on pooled connections and `PRAGMA foreign_keys=ON` unless opted out |
| PostgreSQL | `postgres://user:password@host:5432/app` or `postgresql://...` | `?search_path=staging,public` (also `search_path:` option); driver options include `sslmode` (`disable`, `allow`, `prefer`, `require`, `verify-ca`, `verify-full`), `application_name`, `replication`, and libpq-style `host`/`port` parameters; requires `require "pg"` in the app |
| MySQL | `mysql://user:password@host:3306/app` | `ssl-mode` (`Disabled`, `Preferred`, `Required`, `VerifyCA`, `VerifyIdentity`), `ssl-key`, `ssl-cert`, `ssl-ca`, `encoding`, `database` query parameter; requires `require "mysql"` and a server accepting `mysql_native_password` |

An in-memory SQLite database for tests or throwaway programs:

```crystal
Saci::Record.connect("sqlite3::memory:")
```

Every SQLite connection to `:memory:` is a separate, empty database, so
`Record.connect` gives in-memory URLs a single-connection pool
(`max_pool_size=1`) unless the URL sets one.

SQLite tuning: `Record.connect`/`establish_connection` and
`Record.connection=` install a setup hook on every current and future
pooled SQLite connection that runs `PRAGMA journal_mode=WAL`,
`PRAGMA busy_timeout=5000` and `PRAGMA foreign_keys=ON`. A file-backed
database switches to WAL; an in-memory database reports `memory` instead.
Set `Saci::Record.sqlite_foreign_keys = false` before connecting to stop
enforcing foreign keys, or pass `?foreign_keys=off` in the URL; an
explicit URL parameter wins on all pooled connections, including a
`DB.open(url)` assigned through `Record.connection=`.

PostgreSQL `search_path` can be set on every pooled connection with the URL
parameter `?search_path=staging,public` or an option:
`Record.establish_connection("etl", url, search_path: ["staging", "public"])`
(also `Record.connect(url, search_path: ...)`). Each connection runs
`SET search_path TO ...` when it opens; a `search_path:` option on a
non-PostgreSQL connection raises `ArgumentError`. `Record.apply_search_path(db,
path)` applies it to an already-open handle.

## Connection pool

Each registered database has its own `crystal-db` pool; a fiber checks out
a connection for a query or keeps one for the duration of a transaction.
Pool options are URI query parameters parsed by `DB.open`:

| URL parameter | Default | Meaning |
|---|---|---|
| `initial_pool_size` | `1` | Connections opened when the pool starts |
| `max_pool_size` | `0` | Maximum idle + in-use connections; 0 means unlimited |
| `max_idle_pool_size` | `1` | Maximum idle connections kept |
| `checkout_timeout` | `5.0` | Seconds to wait for a connection before `DB::PoolTimeout` |
| `retry_attempts` | `1` | Reconnect attempts when a connection is lost |
| `retry_delay` | `0.2` | Seconds between retry attempts |
| `prepared_statements` | `true` | Use prepared statements |

For example:
`postgres://localhost/app?initial_pool_size=5&max_pool_size=20&checkout_timeout=10`.
See [Performance](performance.md) for pool sizing and connection reuse
guidance. Saci patches a `crystal-db` 0.14 pool race where growing the pool could
hand one connection to two fibers; the patch applies automatically for
`crystal-db` versions below 0.15.0. SQLite connections are serialized for
writes; keep transactions short and use WAL (on by default) for concurrent
readers.

## Multiple databases and connected_to

Register additional databases by name, then route models or blocks:

```crystal
Saci::Record.establish_connection("analytics", "sqlite3://./db/analytics.db")

class Event < ApplicationRecord
  connects_to database: "analytics"
  column id : Int64, primary: true
  column name : String
end

Saci::Record.connected_to("analytics") do
  Event.count
  Record.select_value("SELECT count(*) FROM events")
end
```

- `connects_to database: "analytics"` pins a model (and subclasses that
  inherit the class method) to that database. The model's `connection`
  resolves through `Record.connection_for`, joining an open transaction
  for that database when nested.
- `Record.connected_to(name) { ... }` changes the default database for
  the current fiber inside the block (nestable, restored on exception).
  Models without an explicit `connects_to`, raw SQL helpers without `db:`,
  and `Record.connection` follow it. `Record.current_database_name` reports
  the current name.
- `Record.database(name)` returns a registered handle and raises when the
  name is unknown; `Record.configuration_names` lists registered names;
  `Record.connection_for(name)` returns its handle or transaction
  connection. `Record.remove_connection(name)` unregisters and closes a
  named database (the primary is left alone).
- Transactions and `connected_to` are fiber-local and scoped per
  database. There is no atomicity across databases; a rollback in one
  database does not roll back another.
- The CLI reads named databases from `DATABASE_URL_<NAME>` environment
  variables. Each named database has its own migration directory
  `db/<name>_migrate/`, manifest constant, and snapshot
  `db/<name>_schema.cr`; see [Migrations](migrations.md).
- In tests, `Saci::Record.clean_all!` truncates every registered database;
  `Record.clean_database!` truncates the current one. See
  [Testing](testing.md).

### Read replicas

Saci has no automatic read/write splitting. A read replica is a named
database registered with `establish_connection` (or a `connects_to` model
for reporting) and used through `connected_to`:

```crystal
Saci::Record.establish_connection("replica", "postgres://replica-host/app")

Saci::Record.connected_to("replica") do
  Post.where(published: true).to_a
end

abstract class ReportingRecord < Saci::Record::Base
  connects_to database: "replica"
end
```

The `database.yml` template contains a commented `replicas:` section, but
Saci does not connect those entries automatically; register the replica
URL yourself. Reads inside `connected_to("replica")` go to the replica;
writes through the same block or a replica-pinned model also go there, so
route only read work through it. There is no built-in failover or
after-commit replication wait; coordinate replica connection setup and
failover in application code.

## Transactions

```crystal
result = Saci::Record::Base.transaction do |conn|
  post.update!(title: "first")
  Event.create!(name: "created")
end

Saci::Record::Base.transaction do
  post.update!(title: "rolled back")
  raise DB::Rollback.new
end   # => nil; both writes rolled back
```

`Record.transaction` / `Base.transaction` yield the checked-out
`DB::Connection` and return the block's value, or nil when `DB::Rollback`
is raised. Raising any other exception rolls back and re-raises.
`Model.transaction` uses that model's connection (including a named
database from `connects_to`). The transaction connection is tracked per
fiber and per database: nested `transaction` calls in the same fiber join
the open transaction instead of starting another one, and queries inside
the block use the transaction connection automatically. `after_commit`
model callbacks are deferred to the outermost commit and discarded on
rollback (see [Callbacks](callbacks.md)); transactions do not span
databases.

`Base.transaction(isolation: level)` accepts `:serializable`,
`:repeatable_read`, `:read_committed` and `:read_uncommitted`; any other
value raises `ArgumentError`. PostgreSQL emits `BEGIN ISOLATION LEVEL ...`
and MySQL emits `SET TRANSACTION ISOLATION LEVEL ...` before `BEGIN`.
SQLite has a single serializable mode, so the option falls back to a
normal transaction; nested calls ignore isolation and join the current
transaction. `Record.isolation_sql(adapter, level)` returns the statement
Saci would use (nil on SQLite). `Record.transaction_open?` /
`Model.in_transaction?` / `record.in_transaction?` report whether the
current fiber has a transaction open.

There is no `requires_new:` option. Nested transactions join the outer
transaction rather than opening a savepoint, so raising `DB::Rollback`
inside a nested block rolls back the outer transaction as well. For a
partial rollback, issue savepoint SQL on the yielded connection:

```crystal
Saci::Record::Base.transaction do |conn|
  Post.create!(title: "outer")
  conn.exec("SAVEPOINT outer_sp")
  begin
    Post.create!(title: "inner")
    raise "cancel inner"
  rescue
    conn.exec("ROLLBACK TO SAVEPOINT outer_sp")
  end
  conn.exec("RELEASE SAVEPOINT outer_sp")
end
```

The transactional testing helper uses savepoints for nested blocks and can
flush deferred `after_commit` callbacks; see [Testing](testing.md). Row
locking with `lock`/`lock!`/`with_lock` is covered in
[Queries](queries.md#locking).

## Statement timeouts and advisory locks

`Saci::Record.with_statement_timeout(2.seconds) { ... }` runs the block in a
transaction on the current connection with a per-statement limit. A
slower statement is cancelled and raises `Saci::Record::StatementTimeout`
(the driver error is its `cause`). On PostgreSQL it sets
`statement_timeout` with `set_config(..., true)` and restores the previous
value; on MySQL it sets the session `max_execution_time` (which limits
SELECT statements only); on SQLite it raises `ArgumentError`.
`Record.statement_timeout_supported?(db)` checks support. Models with
their own `connects_to` database are not affected. Controllers can wrap
actions with `statement_timeout 2.seconds, only: [:show]` (skipped on
SQLite).

`Saci::Record.with_advisory_lock("etl:census") { ... }` holds a
process-coordination lock named by a String or integer key, releasing it
when the block exits (including exceptions). PostgreSQL uses session
advisory locks (`pg_advisory_lock`, string keys hashed to 64 bits); MySQL
uses `GET_LOCK`; SQLite uses a row in `saci_advisory_locks` created on
first use and polled every 50ms, reclaiming rows left by dead processes on
the same host. Nested calls for the same key on the same fiber re-enter
without waiting. Options: `timeout:` raises
`Saci::Record::AdvisoryLockTimeout` instead of waiting forever, `db:`
chooses a handle, `adapter:` overrides adapter detection for a raw handle.
`Record.try_advisory_lock(key) { ... }` never waits: it returns false
without running the block when the lock is held, and true after running
it. `Record.advisory_lock_id(key)` exposes the 64-bit PostgreSQL lock id.

## Bulk writes

### insert_all, insert_all! and upsert_all

```crystal
Post.insert_all([{title: "a"}, {title: "b"}])             # => 2_i64
rows = [{title: "a"}, {title: "b"}]
Post.insert_all!(rows)                                     # raises on conflict
Post.insert_all(rows, unique_by: :slug)                    # ON CONFLICT(slug) DO NOTHING
Post.upsert_all([{id: 1, title: "new"}], unique_by: :id)   # update on conflict
Post.insert_all(rows, returning: [:id, :title])            # SQLite/PostgreSQL only
```

Rows are an Array of NamedTuples or Hashes (String or Symbol keys).
Columns are the ordered union of all row keys; missing keys in
heterogeneous rows insert NULL. Unknown columns raise
`UnknownAttributeError`. Validations and callbacks are skipped.

- `insert_all` skips conflicting rows (`ON CONFLICT DO NOTHING`, or
  `INSERT IGNORE` on MySQL). `unique_by:` narrows the conflict target
  (String, Symbol or Array); without it, conflicts on any unique key are
  skipped. `insert_all!` uses a plain INSERT and raises on conflict.
- `upsert_all` updates on conflict (`ON CONFLICT (...) DO UPDATE` on
  SQLite/PostgreSQL, `ON DUPLICATE KEY UPDATE` on MySQL). The conflict
  target defaults to the primary key; pass `unique_by:` for another unique
  index. `created_at`, conflict-key columns and the primary key are not
  overwritten; `updated_at` is updatable. On SQLite/PostgreSQL the update
  excludes the conflict target columns and preserves `created_at`; on
  MySQL the same columns are excluded.
- Models declaring `timestamps` get `created_at` and `updated_at` filled
  with `Time.utc` when a row omits them; explicit values are kept. A UUID
  primary key missing from a row is generated with `UUID.v4` on SQLite and
  MySQL; PostgreSQL relies on its column default.
- Return value: without `returning:` an `Int64` count of rows affected.
  With `returning:` (String, Symbol or Array) on SQLite or PostgreSQL, an
  `Array(Hash(String, Value))` of returned columns. MySQL has no
  `RETURNING`; `returning:` is ignored and the count is returned.
- Rows are sent in one SQL statement (no automatic chunking); very large
  batches can hit the adapter's bind-parameter limit. Tenant-scoped models
  fill/check the tenant column and reject cross-tenant rows; see
  [Multi-tenancy](multi-tenancy.md).

A single-row `Model.upsert(**attrs)` (or `upsert(named_tuple)`) does the
same `INSERT ... ON CONFLICT(primary_key) DO UPDATE` without validations
or callbacks; `created_at` is set on insert and preserved on conflict,
`updated_at` is bumped, and it returns true. It raises
`UnknownAttributeError` for unknown attributes.

### copy_from

`Record.copy_from` and `Model.copy_from` bulk-load rows. On PostgreSQL
they stream `COPY ... FROM STDIN`; on SQLite and MySQL they send multi-row
`INSERT` batches in one transaction and parse an IO source in Crystal.

```crystal
# Raw table load (PostgreSQL COPY, or batched INSERT elsewhere)
File.open("db/raw/sectors.csv") do |io|
  Record.copy_from("raw_sectors", %w[code name population], io, header: true)
end
Record.copy_from("raw_sectors", ["code", "name"], [{"1", "A"}, {"2", "B"}])
Record.copy_from("raw_sectors", [{code: "1", name: "A"}])

# Model load: converts values to model column types, enum labels, encrypts, fills timestamps
School.copy_from([{code: "1", name: "EE Central", capacity: "300"}])
School.copy_from([["2", "EE Norte", "200"]], columns: [:code, :name, :capacity])
File.open("schools.csv") { |io| School.copy_from(io, header: true) }
```

`Record.copy_from(table, columns, source : IO, format: :csv, header: false,
delimiter: nil, null: nil, batch_size: 1000, db: connection)` reads CSV,
text or binary input in PostgreSQL `COPY` syntax. `Record.copy_from(table,
columns, rows : Enumerable, ...)` takes rows as arrays/tuples; passing
Hashes/NamedTuples as the third argument derives columns from their keys
and requires an Array. `Record.copy_from` returns the number of rows
loaded. On PostgreSQL, a server error or an exception while producing rows
aborts the whole load; on other adapters `:binary` raises `ArgumentError`
and IO values are inserted as text, with an empty CSV field or the
`null:` string becoming NULL. `batch_size:` controls batched INSERT size
(capped by the adapter's bind limit). Runs on the current connection
(`db:` can choose another), joins an open transaction when present, and
logs one `sql.saci` event. The PostgreSQL `pg` driver must be required.

`Model.copy_from(rows, columns: nil, batch_size: 1000, srid: nil)` converts
each value to the column's declared type first (strings such as `"42"`,
`"t"`, `"2024-05-01 10:00:00"` and `""` become `Int64`, `Bool`, `Time` and
nil; invalid conversions raise `ArgumentError`), maps `model_enum` labels
to stored values, encrypts `encrypts` columns and fills `created_at` /
`updated_at` when omitted. `Model.copy_from(io, columns: nil, format:
:csv, header: false, delimiter: nil, null: nil, batch_size: 1000)` loads a
CSV/text/binary IO; with `header: true` and no `columns:` the header row
names the columns. On PostgreSQL an IO with no encrypted/enum columns and
all timestamps present is streamed to `COPY` untouched; otherwise it is
parsed and converted. `Model.copy_from` accepts only declared columns and
raises `UnknownAttributeError` for others. Both forms skip validations and
callbacks. PostGIS geometries are covered in [Geo](geo.md).

## Adapter differences

| Feature | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| URL scheme | `sqlite3://` | `postgres://` / `postgresql://` | `mysql://` |
| Driver require in app | none (bundled) | `require "pg"` | `require "mysql"` |
| Identifier quoting | `"name"` | `"name"` | `` `name` `` |
| Placeholders | `?` | `?` rewritten to `$n` | `?` |
| Auto-increment PK / insert id | `INTEGER PRIMARY KEY AUTOINCREMENT`, `last_insert_id` | `BIGSERIAL`, `RETURNING id` | `BIGINT AUTO_INCREMENT`, `last_insert_id` |
| Booleans and timestamps | `0`/`1`, RFC3339 text | native | native |
| Decimal storage | `TEXT_DECIMAL` | `NUMERIC` | `DECIMAL` |
| UUID storage | `TEXT` | `UUID` | `CHAR(36)` |
| JSON storage | `TEXT` | `JSONB` | `TEXT` |
| Arrays / hstore | JSON text | native arrays / hstore | JSON text |
| Foreign keys | Enforced by Saci `PRAGMA foreign_keys=ON`; declare inside `CREATE TABLE` | Native; standalone `add_foreign_key` supported | Native; standalone `add_foreign_key` supported |
| Migration transactions | Migrator wraps each migration (unless disabled) | No implicit wrapper | No implicit wrapper |
| `change_column` | Raises `ArgumentError` | In-place with `USING` cast | `MODIFY COLUMN` |
| Row locks (`lock`/`lock!`) | No clause; reload still runs | `FOR UPDATE`/custom | `FOR UPDATE`/custom |
| Isolation option | Single serializable; falls back | `BEGIN ISOLATION LEVEL` | `SET TRANSACTION ISOLATION LEVEL` |
| `RETURNING` in bulk writes | Supported | Supported | Ignored (returns count) |
| `copy_from` | Batched INSERT; no `:binary` IO | `COPY ... FROM STDIN` | Batched INSERT; no `:binary` IO |
| `search_scope` | FTS5 | `tsvector` | Raises `ArgumentError` |
| `nearest_neighbors` | Raises `ArgumentError` | pgvector required | Raises `ArgumentError` |
| Schemas | Raises `ArgumentError` | `create_schema`/`drop_schema` | Raises `ArgumentError` |
| Materialized views / partitions | Raise `ArgumentError` | Supported | Raise `ArgumentError` |
| SQLite `STRICT` tables | Supported and retained | Ignored | Ignored |
| Statement timeout | Raises `ArgumentError` | `statement_timeout` | `max_execution_time` (SELECT only) |
| Advisory locks | Row in `saci_advisory_locks` | Session advisory locks | `GET_LOCK` |
