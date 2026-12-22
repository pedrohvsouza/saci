# Migrations

Migrations describe schema changes in Crystal classes subclassing
`Saci::Record::Migration`. Each migration has a `change` method (reversed
automatically when possible) or explicit `up`/`down` methods. This guide
covers the migration DSL, column and index helpers, constraints, views,
SQLite `STRICT` tables, PostgreSQL schemas, native types, partitions,
materialized views, running migrations with `saci db:*` and schema
snapshots with drift checks.

## Writing migrations

A migration class lives in a file named `<version>_<snake_case_name>.cr`
and its class name must match the filename (`001_create_posts.cr` declares
`CreatePosts`). The generated `db/migrations.cr` manifest lists migration
classes in filename order, and `saci generate migration` keeps it in sync.
Apply and roll back through `Migrator` or the CLI:

```crystal
class CreatePosts < Saci::Record::Migration
  def change
    create_table :posts do |t|
      t.string :title, null: false
      t.text :body
      t.boolean :published, default: false
      t.timestamps
    end
    add_index :posts, :title
  end
end

Saci::Record::Migrator.migrate(db, [CreatePosts] of Saci::Record::Migration.class)
Saci::Record::Migrator.rollback(db, [CreatePosts] of Saci::Record::Migration.class, 1)
```

The migrator creates `schema_migrations (name VARCHAR(255) PRIMARY KEY)`
and stores each applied migration's class name. `migrate` runs pending
migrations in the order given and returns their class names; `rollback`
takes the last `steps` applied migrations from the array (default 1),
runs their `down`, removes their names and returns the rolled-back names.
`applied_names(db)` lists applied class names. A migration with a name
that is already applied is skipped. Class names must be unique across all
migration directories, including across named databases.

`change` works with operations that have a known inverse:

| Reversible in `change` | Inverse on rollback |
|---|---|
| `create_table` | `DROP TABLE`; PostgreSQL enum types dropped too |
| `add_column` / `change_table` column additions | `DROP COLUMN` (and PostgreSQL enum type) |
| `add_index` | `DROP INDEX` |
| `add_foreign_key` | drop constraint |
| `add_check_constraint` | drop constraint |
| `rename_table`, `rename_column` | rename back |
| `create_schema` | `DROP SCHEMA IF EXISTS` |
| `create_view`, `create_materialized_view` | drop view |
| `change_column_null` | flip nullability back |
| `change_column_default ... from:` | restore `from` value |
| `create_join_table`, `add_reference`, `add_timestamps` | inverse of their constituent operations |
| `create_partition`, `attach_partition` | drop / detach |
| `create_fts_table`, `add_search_index` | drop index/table objects |
| `add_blind_index`, `change_table` indexes, `remove_timestamps` | inverse operation |

Operations that cannot be reversed raise
`Saci::Record::IrreversibleMigration` during rollback of `change`:
`drop_table`, `drop_schema`, `remove_column`/`drop_column`,
`remove_columns`, `remove_index`, `remove_foreign_key`,
`change_column`, `change_column_default` without `from:`,
`remove_check_constraint`, `remove_reference`, `drop_view`,
`drop_materialized_view`, `remove_search_index`, `drop_fts_table`,
`prune_time_partitions`/`drop_time_partitions`, and `execute`. `rename_index`
does not record an inverse: replaying `change` during rollback runs the
same old-to-new rename and fails, so define `up`/`down` for it. Define
`up` and `down` for irreversible operations, or wrap SQL in
`reversible`:

```crystal
class BackfillPosts < Saci::Record::Migration
  def change
    add_column :posts, :slug, :string
    reversible do |dir|
      dir.up { execute "UPDATE posts SET slug = lower(title) WHERE slug IS NULL" }
      dir.down { execute "UPDATE posts SET slug = NULL" }
    end
  end
end

class SeedSettings < Saci::Record::Migration
  def up
    execute <<-SQL
      INSERT INTO settings (key, value) VALUES ('theme', 'light');
      INSERT INTO settings (key, value) VALUES ('locale', 'en');
      SQL
  end

  def down
    execute "DELETE FROM settings WHERE key IN ('theme', 'locale')"
  end
end
```

`execute(sql)` and its alias `execute_script(sql)` run raw SQL scripts.
On PostgreSQL the script uses the simple query protocol, so multiple
statements, `DO` blocks and function bodies run as-is; SQLite runs the
script directly and MySQL splits statements. `revert(OtherMigration)`
runs another migration's `down` now (or queues its `up` while rolling
back); `revert do ... end` runs a block in inversion mode and applies the
inverse operations immediately. `say` prints progress and
`suppress_messages` silences it inside a block.

`disable_ddl_transaction!` marks a migration so the SQLite migrator does
not wrap it in a transaction. On SQLite the migrator normally wraps each
migration and its `schema_migrations` bookkeeping in a transaction with
foreign keys disabled on the migration connection and checked once with
`PRAGMA foreign_key_check` before commit, so a failed migration leaves
neither partial DDL nor a stale version row. On PostgreSQL and MySQL the
migrator does not open an implicit transaction around a migration; each
statement commits on its own unless you open a transaction yourself, so a
failing multi-statement migration can leave partial DDL. PostgreSQL's
`add_index ..., algorithm: :concurrently` works in that mode; it cannot run
inside a transaction and is rejected on other adapters.

## Creating tables

```crystal
create_table :users, id: true, if_not_exists: false, strict: false do |t|
  t.string :name, null: false
  t.string :email
  t.integer :age, default: 0
  t.timestamps
  t.index :email, unique: true
  t.check_constraint "age >= 0", name: "age_non_negative"
end
```

`create_table(name, id: true, if_not_exists: false, strict: false, partition_by: nil)`
yields a `TableDefinition`:

| Option | Default | Meaning |
|---|---|---|
| `id:` | `true` | `true` adds serial `id`; `false` omits the key; `:uuid`, `:serial`, `:bigint`, `:integer`, `:string`, `:text` choose a key type |
| `if_not_exists:` | `false` | Skips creation (and its indexes) when the table exists; still yields the builder |
| `strict:` | `false` | SQLite `STRICT` table; ignored on PostgreSQL and MySQL |
| `partition_by:` | nil | PostgreSQL partition key (`{range: :col}`, `{list: ...}`, `{hash: ...}`, or a raw clause) |

`create_table` also accepts `t.references`, `t.foreign_key`,
`t.check_constraint`, `t.index`, `t.enum`, `t.tsvector`, `t.vector`,
`t.blind_index` and the column helpers below. A `t.references` foreign key
and `t.foreign_key` are emitted inside `CREATE TABLE`, which is the only
form SQLite supports. `t.index` definitions run after the table is
created.

Common column helpers:

| Helper | Logical type / notes |
|---|---|
| `t.string`, `t.text` | `VARCHAR(255)`, `TEXT`; `null:`, `default:` |
| `t.integer`, `t.bigint`, `t.smallint` | `INT32`-width integer, big int, small int (`SMALLINT` outside SQLite) |
| `t.float`, `t.real` | double precision, single precision (`REAL` / `FLOAT`) |
| `t.decimal :price, precision: 10, scale: 2, default:` | exact decimal; SQLite uses `TEXT_DECIMAL`; default precision/scale 38/18 on PostgreSQL/MySQL; ranges validated |
| `t.boolean :active, default: false` | `BOOLEAN`; `INTEGER` 0/1 on SQLite |
| `t.date :day` | `DATE`; text on SQLite |
| `t.datetime :at, precision: 6` | `TIMESTAMP(p)` / `DATETIME(p)`; text on SQLite; precision 0..6 |
| `t.timestamptz :at, precision: 6` | `TIMESTAMPTZ(p)` / `DATETIME(p)`; text on SQLite |
| `t.uuid :token` | `UUID` / `CHAR(36)` / `TEXT`; `default: :gen_random_uuid` or `default_sql:` |
| `t.binary`, `t.bytea` | `BYTEA` on PostgreSQL, `BLOB` elsewhere |
| `t.json :meta` | `JSONB` on PostgreSQL, `TEXT` elsewhere |
| `t.hstore`, `t.inet`, `t.cidr`, `t.macaddr`, `t.interval`, `t.xml` | native PostgreSQL types; `TEXT` on SQLite and MySQL |
| `t.money :amount` | `MONEY` on PostgreSQL, `DECIMAL(19,4)` on MySQL, `TEXT` on SQLite |
| `t.bit :flags, size: 4`, `t.bit_varying :code, size: 8` | `BIT(n)` / `BIT VARYING(n)`; storage fallback on SQLite/MySQL |
| `t.point :location` | `POINT` on PostgreSQL; text elsewhere |
| `t.range :period, subtype: :tstz` | `INT4RANGE`/`INT8RANGE`/`NUMRANGE`/`TSRANGE`/`TSTZRANGE`/`DATERANGE`; text elsewhere |
| `t.oid :internal_id` | `OID` / `BIGINT UNSIGNED` / `INTEGER` |
| `t.string_array :tags` | `TEXT[]` on PostgreSQL; JSON text elsewhere |
| `t.integer_array`, `t.bigint_array`, `t.float_array` | `INTEGER[]`, `BIGINT[]`, `DOUBLE PRECISION[]`; JSON text elsewhere |
| `t.array :scores, of: :integer` | typed array on PostgreSQL (`<element>[]`); JSON text elsewhere; other element types use `:array` subtype |
| `t.enum :status, values: ["draft", "published"]` | PostgreSQL standalone `CREATE TYPE <table>_<column>_enum`; inline `ENUM(...)` MySQL; `TEXT` SQLite |
| `t.virtual :full_name, type: :string, expression: "...", stored: false` | generated/virtual column; PostgreSQL always `STORED`; SQLite/MySQL honor `VIRTUAL` |
| `t.generated :full_name, type: :string, expression: "..."` | alias of `virtual` with `stored: true` default |
| `t.column :token, :uuid`, `t.column :geom, sql_type: "geometry(MultiPolygon,4674)"` | generic logical or verbatim SQL type |

`t.enum` requires at least one value. On PostgreSQL its standalone type
is named `<table>_<column>_enum` and is created idempotently with a `DO`
block, so reruns and partially applied migrations keep it; rollback drops
it. On SQLite the column is plain `TEXT`, so enforce the allowed values in
the model or with a check constraint. `t.tsvector` and `t.vector` are
covered in [Search](search.md). PostGIS `t.geometry`, `t.geography` and
their column helpers are covered in [Geo](geo.md).

Options common to the simple column helpers are `null:` (default `true`)
and `default:` (a value or `nil`). `t.uuid` also accepts
`default_sql:` and `default: :gen_random_uuid`. `t.column` accepts
`precision:`, `scale:`, `values:`, `subtype:`, `size:`, `default_sql:`,
`generated_as:`, `stored:`, `primary_key:` and `sql_type:`; `add_column`
accepts the same type-shaping options plus `if_not_exists:` (not
`primary_key:`). A `:custom` column requires `sql_type:`; SQLite rejects
SQL type arguments that are not numeric (`geometry(Point,4326)` needs
PostgreSQL). Numeric precision for `decimal` is 0..38;
datetime/timestamptz/timestamps precision is 0..6.

`t.timestamps(precision: nil)` adds `created_at` and `updated_at` as
NOT NULL datetimes (matching `timestamps` in a model). `t.timestamps`
inside a model and in a migration are separate declarations; keep both in
step.

### References, foreign keys and checks

```crystal
create_table :comments do |t|
  t.bigint :author_id
  t.text :body
  t.references :post, foreign_key: true, on_delete: :cascade, null: false, index: true
  t.references :notable, polymorphic: true
  t.foreign_key :users, column: :author_id, on_delete: :nullify
  t.check_constraint "body IS NOT NULL", name: "body_present"
end
```

`t.references(name, foreign_key: false, null: true, index: true, to_table: nil, on_delete: nil, type: :bigint, polymorphic: false, deferrable: nil)`
adds `<name>_id` (type `:bigint` by default) and an index on it; with
`polymorphic: true` it adds `<name>_type` (string) and one composite
index on `<name>_id` and `<name>_type`. `foreign_key:` is `false` by
default (explicit opt-in): `true`
targets the pluralized name, a Symbol names the table, `to_table:`
overrides it, and `on_delete:` is `:cascade`, `:nullify`, `:restrict` or
`:no_action`; `deferrable:` is `:deferred` or `:immediate`. A polymorphic
reference cannot have a foreign key (raises `ArgumentError`). The default
constraint name is `fk_<from_table>_on_<column>`.

`add_reference(table, ref, type: :bigint, foreign_key: false, null: true,
index: true, polymorphic: false, to_table: nil, on_delete: nil,
deferrable: nil)` and `add_belongs_to` add the same columns to an existing
table. `remove_reference`/`remove_belongs_to` drop the column and index
(and foreign key when `foreign_key: true`) and are irreversible inside
`change`.

`add_foreign_key(from_table, to_table, column: nil, on_delete: nil, name:
nil, deferrable: nil, validate: true, if_not_exists: false)` adds a
standalone foreign key. On SQLite it raises `ArgumentError`: SQLite parses
foreign keys only as part of `CREATE TABLE`, so use `t.references` or
`t.foreign_key` inside `create_table`. `remove_foreign_key` is
irreversible inside `change` and raises on SQLite. `validate: false` emits
PostgreSQL `NOT VALID`; validate later with
`validate_foreign_key(table, name: ..., column: ...)`.

`t.check_constraint(expression, name: nil)` emits a table-level `CHECK`
inside `CREATE TABLE`. `add_check_constraint(table, expression, name:
nil, validate: true)` adds one to an existing PostgreSQL or MySQL table
(SQLite raises); `remove_check_constraint` drops one (irreversible inside
`change`, SQLite raises); `validate_check_constraint` validates a
PostgreSQL `NOT VALID` check. `t.foreign_key(to_table, column:, on_delete:,
name:, deferrable:)` is the block form.

`create_join_table :articles, :tags` creates the sorted join table
(`articles_tags`) with no primary key and one indexed column per side
(default type `:bigint`, NOT NULL); `column_options: {type: :integer,
null: false}` overrides; `table_name:` overrides the name.
`drop_join_table` drops it.

## Changing tables and indexes

```crystal
add_column :posts, :summary, :text
add_column :posts, :geom, sql_type: "geometry(Point,4674)"
add_column :posts, :status, :enum, values: ["draft", "live"], default: "draft"
remove_column :posts, :legacy, if_exists: true
remove_columns :posts, :a, :b

change_table :posts do |t|
  t.column :subtitle, :string
  t.rename :title, :headline
  t.change :views, :bigint, null: false, default: 0
  t.index :headline, unique: true
  t.remove :legacy
end

change_column_null :posts, :title, false, default: "Untitled"
change_column_default :posts, :published, true, from: false
change_column_default :posts, :published, from: false, to: true
```

`change_table(table, bulk: false) { |t| ... }` yields a `TableChange`
supporting `column`/`add`/`add_column`, `remove`/`remove_column`,
`rename`/`rename_column`, `change`/`change_column`, `index`/`add_index`,
`remove_index`, `references`, `datetime` and typed helpers `string`,
`text`, `integer`, `bigint`, `float`, `decimal`, `date`, `json`,
`boolean`, `uuid`, `binary`. The `bulk:` argument is accepted for Rails
compatibility and has no effect. Inversion follows the underlying operation:
additions and renames auto-revert; removals and `change_column` are
irreversible inside `change`.

- `add_column(table, name, type, null: true, default: nil, values: nil,
  precision: nil, scale: nil, if_not_exists: false, default_sql: nil,
  subtype: nil, size: nil, generated_as: nil, stored: false, sql_type: nil)`
  is additive; on PostgreSQL `if_not_exists:` emits `ADD COLUMN IF NOT
  EXISTS`, while SQLite/MySQL check introspection and skip when present.
  `add_column :t, :c, sql_type: "citext"` accepts a keyword-only SQL type
  overload.
- `remove_column`/`drop_column` and `remove_columns` drop columns and are
  irreversible in `change`; `if_exists: true` skips missing columns.
- `change_column` alters a column's type, nullability and default on
  PostgreSQL (casts with `USING column::type`) and MySQL (`MODIFY COLUMN`);
  it is irreversible in `change` and raises `ArgumentError` on SQLite.
- `change_column_null(table, column, null, default: nil)` changes
  nullability and is reversible by construction. `default:` backfills
  existing NULLs before adding `NOT NULL`. On PostgreSQL/MySQL it alters
  in place; on SQLite it rebuilds the table preserving data, indexes,
  foreign keys and check constraints, keeping the `STRICT` flag. The
  rebuild refuses generated columns and expression indexes with
  `ArgumentError`.
- `change_column_default(table, column, default)` is irreversible unless
  you pass `from:` (`change_column_default(table, column, default, from:)`
  or `from:, to:`); PostgreSQL/MySQL alter in place and SQLite rebuilds
  the table.
- `rename_table` and `rename_column` work on all three adapters and
  auto-invert.
- `add_timestamps(table, null: false, precision: nil, if_not_exists:
  false)` and `remove_timestamps` add/remove `created_at` and `updated_at`;
  `remove_timestamps` auto-inverts.

Indexes:

```crystal
add_index :posts, :slug, unique: true
add_index :posts, [:author_id, :created_at], name: "idx_author_created"
add_index :schools, "lower(name)", name: "idx_schools_lower_name"
add_index :schools, :name, using: :gin, opclass: :gin_trgm_ops
add_index :sectors, :geom, using: :gist
add_index :orders, :customer_id, include: [:total, :status], where: "total > 0"
add_index :readings, :measured_at, using: :brin
add_index :posts, :summary, where: "published = true"
add_index :posts, :slug, if_not_exists: true
add_index :posts, :slug, algorithm: :concurrently # PostgreSQL; needs no transaction
```

| Index option | Default | Meaning |
|---|---|---|
| `name:` | `index_<table>_on_<columns>` | Index name; schema prefixes are slugged, expressions slugged |
| `unique:` | `false` | `UNIQUE` index |
| `where:` | nil | Partial index predicate (PostgreSQL/SQLite; MySQL has no partial indexes and the emitted SQL will fail) |
| `if_not_exists:` | `false` | Skip if the index exists (native on PostgreSQL/SQLite; introspection on MySQL) |
| `algorithm:` | nil | Only `:concurrently` accepted; PostgreSQL only, must not run in a transaction |
| `using:` | nil | PostgreSQL access method: `btree`, `hash`, `gist`, `spgist`, `gin`, `brin`, `hnsw`, `ivfflat`; raises on SQLite/MySQL |
| `opclass:` | nil | One operator class for every column or a Hash/NamedTuple per column; raises on SQLite/MySQL |
| `include:` | nil | Covering columns (PostgreSQL); raises on SQLite/MySQL |
| `with:` | nil | Storage parameters string (PostgreSQL); raises on SQLite/MySQL |

A string that is not a plain identifier (`"lower(name)"`) is an expression
index and is rendered in parentheses on every adapter. Conventional index
names for multi-column indexes join columns with `_and_` (`index_posts_
on_author_id_and_created_at`). For `hnsw`/`ivfflat` indexes, `opclass:`
also accepts vector distance names (`:cosine`, `:l2`, `:inner_product`,
`:l1`) which map to `vector_*_ops`.

`add_index` and `t.index` accept the same options except that `t.index`
does not take `if_not_exists:` (the table is new) or `algorithm:`.
`remove_index` accepts an index name or `column:`/`columns:` to derive
the conventional name, and `if_exists: true`; it is irreversible inside
`change`. `remove_index
:posts, [:author_id, :created_at]` derives the conventional name.
`rename_index(table, old_name, new_name)` renames in place on PostgreSQL
and MySQL; on SQLite it introspects and recreates the index under the new
name. It auto-inverts in `change`. An expression column such
as `"lower(name)"` is slugged into the conventional name
(`index_schools_on_lower_name`) for both `add_index` and `remove_index`.

`t.blind_index :national_id` adds `<attr>_bidx` and a unique index (pass
`unique: false` or `column:`); `add_blind_index(table, attr, unique: true,
column: nil)` does the same on an existing table. See [Models](models.md#blind-indexes).

## Views and materialized views

```crystal
create_view :published_posts, "SELECT * FROM posts WHERE published = true"
drop_view :published_posts, if_exists: true

create_materialized_view :sector_indicators, <<-SQL
  SELECT s.id AS sector_id, count(e.id) AS enrolled
  FROM sectors s LEFT JOIN enrollments e ON e.sector_id = s.id
  GROUP BY s.id
SQL
add_index :sector_indicators, :sector_id, unique: true
```

`create_view(name, sql, if_not_exists: false, or_replace: false)`
auto-inverts to `drop_view`. PostgreSQL and MySQL support `OR REPLACE`;
SQLite has no `OR REPLACE`, so the helper drops and recreates the view
when `or_replace: true`. `drop_view` is irreversible inside `change`.
Views work through a model with `table` and `read_only` (see
[Models](models.md#read-only-models)).

Materialized views are PostgreSQL-only (`ArgumentError` on SQLite/MySQL).
`create_materialized_view(name, sql, with_data: true, if_not_exists:
false)` auto-inverts to `drop_materialized_view`; `with_data: false`
creates an unpopulated view that raises when queried until refreshed.
`drop_materialized_view(name, if_exists: false, cascade: false)` is
irreversible inside `change`. `refresh_materialized_view(name,
concurrently: false, with_data: true)` is a no-op while reverting a
migration; `concurrently: true` keeps the view readable but needs a unique
index on the view and a populated view, and cannot combine with
`with_data: false`. At runtime use
`Record.refresh_materialized_view(name, concurrently: false, with_data:
true, db: ...)` or `Model.refresh_materialized_view(concurrently: true)`.
`Record.materialized_view_exists?(name)` and `Record.materialized_views`
introspect them; `Migration#materialized_view_exists?` does the same
inside a migration.

Schema dumps keep views, materialized views and their indexes. Tables are
loaded first, then views and materialized views in dependency order, so a
view built on another view or a materialized view reloads regardless of
name order. `Record.check_schema!` compares a model backed by a view or
materialized view against the relation's columns.

## SQLite strict tables

SQLite accepts any value in any column unless the table is declared
`STRICT`. Opt in with `create_table :posts, strict: true`:

```crystal
create_table :readings, strict: true do |t|
  t.string :sensor
  t.integer :value
  t.float :ratio
  t.boolean :active, default: true
  t.decimal :amount
  t.binary :payload
end
```

On SQLite `STRICT` tables, each column is declared as `INTEGER` (integer,
bigint, boolean, serial and references), `REAL` (float), `BLOB` (binary)
or `TEXT` (everything else, including decimal, dates, JSON, UUIDs, enums
and string arrays), so models read and write the same values as on a
regular table. A value of the wrong storage class raises
`SQLite3::Exception` (for example `cannot store TEXT value in INTEGER
column`) instead of being stored. The flag is kept by `add_column`,
`change_column_null`/`change_column_default` table rebuilds and schema
dumps/loads. It is off by default and ignored on PostgreSQL and MySQL,
which enforce column types themselves.

## PostgreSQL schemas

```crystal
create_schema :staging
create_schema :archive, if_not_exists: true
drop_schema :staging, if_exists: true, cascade: true

create_table "staging.sectors" do |t|
  t.string :code
end
add_index "staging.sectors", :code, unique: true

class Sector < ApplicationRecord
  table_name "staging.sectors"
  column id : Int64, primary: true
  column code : String
end
```

`create_schema(name, if_not_exists: false)` creates a PostgreSQL schema
and auto-inverts to `drop_schema`; `drop_schema(name, if_exists: false,
cascade: false)` is irreversible inside `change`. Both raise
`ArgumentError` on SQLite and MySQL. A dotted table name is quoted part by
part (`"staging"."sectors"`), and generated index and constraint names
drop the dot (`index_staging_sectors_on_code`, `fk_staging_sectors_on_...`).
For `search_path` per connection, see [Databases](databases.md).

## PostgreSQL native types

Extended migration types render native PostgreSQL types and portable
fallback storage on SQLite and MySQL:

| Logical type | PostgreSQL | SQLite | MySQL |
|---|---|---|---|
| `:uuid` | `UUID` | `TEXT` | `CHAR(36)` |
| `:binary` / `:bytea` | `BYTEA` | `BLOB` | `BLOB` |
| `:hstore` | `HSTORE` | `TEXT` | `TEXT` |
| `:inet`, `:cidr`, `:macaddr` | native type | `TEXT` | `TEXT` |
| `:interval` | `INTERVAL` | `TEXT` | `TEXT` |
| `:xml` | `XML` | `TEXT` | `TEXT` |
| `:oid` | `OID` | `INTEGER` | `BIGINT UNSIGNED` |
| `:money` | `MONEY` | `TEXT` | `DECIMAL(19,4)` |
| `:bit` / `:bit_varying` | `BIT(n)` / `BIT VARYING(n)` | `INTEGER` / `TEXT` | `BIT(n)` / `TEXT` |
| `:point` | `POINT` | `TEXT` | `TEXT` |
| `:range` | `INT4RANGE`/`INT8RANGE`/`NUMRANGE`/`TSRANGE`/`TSTZRANGE`/`DATERANGE` | `TEXT` | `TEXT` |
| `:smallint` | `SMALLINT` | `INTEGER` | `SMALLINT` |
| `:real` | `REAL` | `REAL` | `FLOAT` |
| `:timestamptz` | `TIMESTAMPTZ(p)` | `TEXT` | `DATETIME(p)` |
| `:integer_array`, `:bigint_array`, `:float_array` | `INTEGER[]`, `BIGINT[]`, `DOUBLE PRECISION[]` | `TEXT` | `TEXT` |
| `:array` | `<element>[]` | `TEXT` | `TEXT` |
| `:tsvector` | `TSVECTOR` | raises | raises |
| `:vector` | `VECTOR(n)` | `TEXT` | `TEXT` |
| `:custom` | `sql_type` verbatim | `sql_type` | `sql_type` |

`enable_extension(name, if_not_exists: true)` (alias `create_extension`)
runs `CREATE EXTENSION [IF NOT EXISTS]` on PostgreSQL and is a no-op on
other adapters. Use it for `pgcrypto` on old PostgreSQL servers, `hstore`,
`postgis`, `pg_trgm`, `vector`, `unaccent` and `timescaledb`. Columns of
types Saci does not model stay verbatim through `sql_type:` (for example
`t.column :geom, sql_type: "geometry(MultiPolygon,4674)"` or
`add_column :t, :c, sql_type: "citext"`). Schema dumps preserve unknown
types, domains, enums, index methods, operator classes, expressions,
`INCLUDE` columns, storage parameters and partial `WHERE` clauses.

## PostgreSQL partitions

`create_table :readings, partition_by: {range: :measured_at}` (also
`list:`, `hash:`, several columns such as `{range: [:sensor_id,
:measured_at]}`, or a raw clause such as `"RANGE (date_trunc('day',
measured_at))"`) creates a partitioned table. The primary key must contain
the partition columns, so `id: true`/`:uuid` become a composite
`PRIMARY KEY (id, measured_at)`; a table partitioned by an expression
cannot have a primary key (pass `id: false` and add unique keys
yourself). Partitioning helpers raise `ArgumentError` on SQLite and
MySQL.

```crystal
create_table :readings, partition_by: {range: :measured_at} do |t|
  t.bigint :sensor_id, null: false
  t.float :value
  t.timestamptz :measured_at, null: false
  t.index [:sensor_id, :measured_at]
end

create_partition :readings, :readings_2026_12,
  from: Time.utc(2026, 12, 1), to: Time.utc(2027, 1, 1)
create_partition :events, :events_web, in: ["web", "app"]
create_partition :sessions, :sessions_p0, modulus: 4, remainder: 0
create_partition :readings, :readings_default, default: true
create_partition :readings, :readings_2027_q1, from: Time.utc(2027, 1, 1),
  to: Time.utc(2027, 4, 1), partition_by: {list: :sensor_id}

detach_partition :readings, :readings_2026_12, concurrently: false,
  from: Time.utc(2026, 12, 1), to: Time.utc(2027, 1, 1)
attach_partition :readings, :readings_2026_12,
  from: Time.utc(2026, 12, 1), to: Time.utc(2027, 1, 1)
```

`create_partition(parent, name, from:, to:, in:, modulus:, remainder:,
default: false, if_not_exists: false, partition_by: nil)` takes exactly one
bound form: `from:`/`to:` (upper bound exclusive), `in:` (list),
`modulus:`/`remainder:`, or `default: true`. Bounds may be `Time` (UTC
offset preserved), numbers, strings, booleans, `:minvalue`/`:maxvalue`,
or arrays for multi-column keys. `partition_by:` creates a sub-partitioned
partition. A partition name without a schema is placed in the parent's
schema. `create_partition` auto-inverts to dropping the partition.

`detach_partition(parent, name, concurrently: false, ...bounds...)`
detaches a partition into a standalone table, keeping its rows.
`concurrently: true` (PostgreSQL 14+) avoids blocking reads but cannot run
inside a transaction. It auto-inverts to `attach_partition` when the
bounds are given; without bounds rollback raises `IrreversibleMigration`.
`attach_partition(parent, name, ...bounds...)` attaches an existing table
and auto-inverts to detach. `Record.partitioned?(table)`,
`Record.partition_key(table)` and `Record.partitions(table)` introspect
them.

Time partition helpers create the current period and the next `ahead`
periods:

```crystal
Saci::Record.create_time_partitions(:readings, every: :month, ahead: 3)
Saci::Record.create_time_partitions(:readings, every: :day, ahead: 7,
  time_zone: Time::Location::UTC) # pass any Time::Location for local midnight
Saci::Record.prune_time_partitions(:readings, older_than: 90.days)
Saci::Record.prune_time_partitions(:readings, older_than: 6.months, detach: true)
Saci::Record.prune_time_partitions(:readings, before: Time.utc(2026, 1, 1), dry_run: true)
```

`every:` accepts `:day`, `:week`, `:month` (default) and `:year`; names
follow `<table>_<year>_<month>` or the period form (`readings_2026_12`).
Existing partitions are skipped. `create_time_partitions` returns created
names and does nothing while inverting a migration. `prune_time_partitions`
(dropped in a migration version as `drop_time_partitions`) removes or
detaches time partitions whose upper bound is at or before `older_than` or
`before:`; `dry_run: true` returns the names without altering anything;
`detach: true` detaches instead of dropping. Both require a partitioned
table and accept `from:`/`now:`. In a migration these helpers operate on
the migration's database; at runtime they use `Saci::Record.connection`.
`Saci::Recurring.maintain_partitions(:readings, every: :month, ahead: 3)`
can schedule the same maintenance daily.

`Record.introspect` keeps partitioned parents with their partitions,
sub-partitions and partition-only indexes in schema dumps; loading creates
them after tables, and `clean_database!` empties them. `create_partition`,
`create_time_partitions` and prune helpers raise `ArgumentError` on
SQLite/MySQL.

When TimescaleDB is installed, `create_hypertable(table, time_column,
chunk_time_interval: nil, if_not_exists: false, migrate_data: false)` (on
a migration or `Record.create_hypertable`) turns a table into a
hypertable. It raises `ArgumentError` on non-PostgreSQL adapters or when
the `timescaledb` extension is not installed (`enable_extension
"timescaledb"` first). Schema snapshots do not exclude hypertables;
there is no special TimescaleDB handling, so they are dumped as ordinary
tables.

## Running migrations

Existing apps run migrations through the CLI. The command connects like
the app (`config/database.yml`, `DATABASE_URL`, or the generated SQLite
default), loads models and the migration manifest, and prints schema drift
warnings after migrating:

| Command | Effect |
|---|---|
| `saci db:migrate [--all\|--database=NAME]` | Run pending migrations for primary (`db/migrate/`) or one/all named databases |
| `saci db:rollback [STEPS] [--all\|--database=NAME]` | Roll back the last `STEPS` migrations (default 1) |
| `saci db:migrate:status [--all\|--database=NAME]` | List migrations as `up`/`down` for primary, all or one named database |
| `saci db:version [--all\|--database=NAME]` | Print the current migration timestamp (or `0`) |
| `saci db:prepare [--all]` | Create missing databases, migrate (or load `db/schema.cr` if there are no migration files), seed when created |
| `saci db:setup [--all]` | Create, migrate/load schema, then seed |
| `saci db:reset [--all]` | Drop then setup; refuses production unless `--force` or `SACI_ALLOW_PRODUCTION_DB=1` |
| `saci db:test:prepare` | Create and prepare the test database without seeding |
| `saci db:create` / `saci db:drop` | Create/drop databases; `create` reports existing as `already exists` with exit 0 |
| `saci db:seed` | Run `db/seed.cr` (or `db/seeds.cr`) in app context |
| `saci db:seed:replant [--all]` | Truncate every table, then run the seed file |
| `saci db:fixtures:load [--dir=DIR]` | Load YAML fixtures from `spec/fixtures` or `test/fixtures` |
| `saci db:schema:cache:dump` | Write a plain YAML `db/schema_cache.yml` snapshot |
| `saci db:schema:dump` / `db:schema:load` / `db:schema:check` | Schema snapshot commands (below) |

All commands accept compiler flags after `--`. `--all` targets primary
plus every database registered through `DATABASE_URL_<NAME>`; named
databases use `db/<name>_migrate/` for migrations and
`DATABASE_URL_<NAME>` (falling back to the `<app>_<name>_<env>`
convention) for their connection. Each database has its own manifest list
(`SACI_MIGRATIONS` for primary and `SACI_<NAME>_MIGRATIONS` for named
databases, collected in `SACI_MIGRATION_SETS`). A named database with no
migration directory has an empty list. Class names stay unique across all
databases. `saci generate migration NAME --database=analytics` writes to
`db/analytics_migrate/`; `model` and `scaffold` also accept
`--database=`. `db:migrate`, `db:rollback`, `db:prepare`, `db:setup`,
`db:test:prepare` and `db:schema:check` regenerate `db/migrations.cr`
before running. See `../reference/cli.md` for the full CLI surface and
[Databases](databases.md) for connection configuration.

## Adapter differences

| Feature | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| `strict: true` table option | Renders `STRICT`; kept by rebuilds and snapshots | Ignored | Ignored |
| Standalone `add_foreign_key` / `remove_foreign_key` | Raise `ArgumentError`; declare keys inside `create_table` | Supported; `validate: false` adds `NOT VALID` | Supported |
| `add_check_constraint` / `remove_check_constraint` | Raise `ArgumentError`; declare checks inside `create_table` | Supported; `NOT VALID` and later validation | Supported; validation helpers are no-ops |
| `change_column` | Raises `ArgumentError` | In-place with `USING column::type` | `MODIFY COLUMN` |
| `change_column_null` / `change_column_default` | Table rebuild preserving rows and schema checks | In place | In place |
| `rename_index` | Introspects and recreates the index | `ALTER INDEX ... RENAME` | `ALTER TABLE ... RENAME INDEX` |
| `using:`, `opclass:`, `include:`, `with:`, `algorithm: :concurrently` | Raise `ArgumentError` | Supported (concurrently needs no transaction) | Raise `ArgumentError` |
| Partial index `where:` | Supported | Supported | Not supported by MySQL |
| `create_schema`, `create_materialized_view`, partitions, hypertables | Raise `ArgumentError` | Supported | Raise `ArgumentError` |
| Migration transaction | Wraps each migration unless disabled | No implicit wrapper | No implicit wrapper |

## Schema snapshots and drift check

```sh
saci db:schema:dump [--all]            # write db/schema.cr
saci db:schema:dump --database=NAME    # write db/<name>_schema.cr
saci db:schema:load [--database=NAME]  # recreate tables, indexes, checks and views
saci db:schema:check [--all] [--ignore=...]
```

`db/schema.cr` is a standalone Crystal program. It connects the same way
`db/migrate.cr` does and replays an embedded snapshot through
adapter-aware DDL. The snapshot is data (`Saci::Record::Schema::TableInfo`,
`ColumnDef`, `IndexInfo`, views, types, virtual tables), not raw SQL, so
one file loads on SQLite, PostgreSQL and MySQL. `schema_migrations` is
never dumped; durable job tables (`saci_jobs`, `saci_dead_jobs`) are.
Loading drops and recreates tables, so it is repeatable on a fresh
database; views and materialized views are loaded after tables in
dependency order. SQLite stores several logical types in the same storage
class, so booleans reload as `:integer` and dates and JSON as `:text`;
Saci's own `t.decimal` reloads as `:decimal`. SQLite virtual tables from
`create_fts_table` are kept as their `CREATE VIRTUAL TABLE` statement plus
sync triggers, and their shadow tables are skipped. Re-dumping a loaded
database produces the same bytes.

On PostgreSQL the snapshot covers every non-system schema. Tables outside
the default schema (`current_schema()`, normally `public`) are named
`"schema.table"`; the file creates those schemas, the installed
extensions, and the enum and domain types before the tables. Objects owned
by an extension (PostGIS `spatial_ref_sys`, `geometry_columns`) are
skipped. Columns of types Saci does not model (`geometry(...)`,
`vector(n)`, `citext`, enums, domains) are kept verbatim through
`sql_type:` instead of collapsing to `TEXT`; `smallint`, `timestamptz`,
typed arrays and `numeric(p,s)` keep their types. Indexes keep their
method, operator classes, expressions, `INCLUDE` columns, storage
parameters and partial `WHERE`. Views, materialized views, partitions and
their indexes are included.

With `--all`, primary and all `DATABASE_URL_<NAME>` databases are dumped
into sections of `db/schema.cr`; loading re-establishes each one the same
way. With `--database=NAME`, only that named database is dumped to
`db/<name>_schema.cr` (connecting through `DATABASE_URL_<NAME>`, else the
naming convention); `db:schema:load --database=NAME` loads that file.

Every model registers itself, so `Record.check_schema!(db)` compares the
database with the loaded models and returns one warning string per
mismatch: a table without a model, a model whose table is missing, a
database column missing from the model, or a model column missing from
the table. Only names are compared; types are not. Column-less models
(such as `ApplicationRecord`) are skipped, framework models are checked
only once their table exists, `saci_*` tables without models and
`schema_migrations` are ignored, and HABTM join tables and SQLite virtual
tables (and their shadow tables) are known. Models are checked against
the database named by their `connects_to`; pass a named database handle
to check it. Columns of types Saci does not model are not drift:
`Record.check_schema_notes(db)` lists them, and `db:schema:check` prints
them as `note` lines without failing. On SQLite, unknown decltypes map to
a storage affinity (`:text`), so they are not reported as custom notes.

`saci db:schema:check [--all] [--ignore=SCHEMA_OR_TABLE]` exits 0 when
clean and 1 when drift is found (notes do not count). `--ignore` is
repeatable or comma-separated and skips schemas, schema-qualified tables,
bare table names or `schema.*` wildcards; the same patterns can be set in
code with `Record.schema_check_ignore = [...]` or passed as `ignore:` to
`check_schema!`/`check_schema_notes`. A PostgreSQL schema whose tables all
lack a model is reported once, with its table count; `summarize: false`
(used by `db:schema:check` in new apps) lists every table. The migration
runner also prints
drift warnings to STDERR after `db:migrate`/`db:rollback` without failing
the migration.

`saci db:schema:cache:dump` writes a separate portable YAML snapshot
(`db/schema_cache.yml`) containing table names, columns, types,
nullability, primary keys, timestamps and indexes for the selected
databases, for tools that need offline schema metadata.
