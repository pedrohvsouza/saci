# Queries

`Model.where(...)` and the class-level finders return chainable
`Saci::Record::Query` relations. A relation builds SQL only when you
materialize it (`to_a`, `first`, `count`, `pluck`, `each`, ...) or call
`to_sql`/`explain`. This guide covers conditions, ordering, selection,
aggregates, joins, preloading, batches, locking, raw SQL and pagination.
See [Performance](performance.md) for query planning and benchmarking
guidance.

## Conditions

Hash conditions handle nil, arrays and ranges:

```crystal
Post.where(status: "published", views: 0)
Post.where(pinned: nil)                  # WHERE "pinned" IS NULL
Post.where(id: [1, 2])                   # WHERE "id" IN (?, ?)
Post.where(id: [])                       # WHERE 1 = 0
Post.where(id: [nil, 1])                 # WHERE ("id" IS NULL OR "id" IN (?))
Post.where(views: 10..20)                # >= 10 AND <= 20
Post.where(views: 10...)                 # >= 10 AND < 20
Post.where(views: 5..)                   # >= 5
Post.where(views: ..100)                 # <= 100
Post.where("views > ?", 100)             # raw fragment with a bind
Post.where("views > ?", [100])           # explicit bind array
Post.where("published IS NOT NULL")      # raw fragment without binds
```

- Hash conditions are quoted per adapter and ANDed together. A `Range`
  includes both ends by default; an exclusive end (`...`) emits `<`.
  An empty array matches nothing. `Array(String)` compared against an
  `Array(String)` column compares the whole stored array instead of
  building `IN (...)`.
- Hash values go through the column's conversion: `model_enum` labels map
  to stored values, UUID strings parse to `UUID`, custom types use their
  converter, and deterministic encrypted columns encrypt the value. An
  unknown enum label raises `ArgumentError`. Conditions on a
  `blind_index` attribute query the index column; see
  [Models](models.md#blind-indexes).
- `where.not` negates the same forms: nil becomes `IS NOT NULL`, arrays
  become `NOT IN` (with nil handled by `IS NOT NULL AND ...`), and an
  empty array becomes `1 = 1`. `where.not(views: 1..5)` raises
  `ArgumentError`; write explicit SQL for a negated range.
- Raw SQL fragments are parenthesized and ANDed with the rest. Use `?`
  placeholders on every adapter; PostgreSQL rewrites them to `$1, $2, ...`
  at execution. Pass a single array value as a bind by wrapping it
  (`where("tags = ?", [tags])`) or by using the array-argument overload to
  avoid ambiguity.
- `where` with an array condition is not chunked; very large lists can
  hit an adapter's bind-parameter limit.
- SQL is only generated for the relation's adapter; `to_sql` defaults to
  the model's adapter and accepts another adapter
  (`relation.to_sql(:postgres)`) for inspecting generated SQL.

Relation composition:

```crystal
Post.where(published: true).or(Post.where(pinned: true))
Post.where(published: true).and(Post.where(views: 5))
Post.where(published: true).invert_where
Post.where(published: true).merge(Post.order(created_at: :desc))
Post.where(status: "draft").rewhere(status: "published")
Post.where(published: true).unscope(:where, :order)
Post.where(published: true).none
```

- `or(other)` ORs the two relations' WHERE clauses and binds; the receiver
  supplies select, joins, order and the other scopes. `and(other)` adds the
  other relation's WHERE clauses. `invert_where` negates all current WHERE
  conditions.
- `merge(other)` accumulates WHERE/HAVING/JOIN conditions and annotations,
  unions includes, takes the other relation's `order`, `limit`, `offset`,
  `select`, `from`, `lock`, `group` and `distinct` when it sets them, and
  keeps `none` sticky.
- `rewhere(conds)` replaces every existing WHERE condition (including
  default-scope conditions already on the relation) with the new hash.
  `unscope(*parts)` removes named parts: `:where`, `:order`, `:limit`,
  `:offset`, `:select`, `:group`, `:joins`, `:includes`, `:having`,
  `:from`, `:lock`, `:annotate`, `:distinct`. An unsupported part raises
  `ArgumentError`.
- `none` is a relation that never touches the database: `to_a`, `count`,
  `exists?`, `pluck`, `update_all` and `delete_all` short-circuit to empty
  results or zero.
- `excluding(record_or_records)` removes rows by primary key;
  `associated(:name)` joins an association and adds `DISTINCT`;
  `missing(:column)` filters `IS NULL`; `from("(SELECT ...) AS posts")`
  replaces the FROM source for reads.
- `in_order_of(:status, ["draft", "live", "archived"])` prepends a `CASE`
  expression to the order, placing values not in the list last. Values are
  inlined as SQL literals rather than bound; pass stored values, not enum
  labels, for integer-backed enums.

## Scopes and default scopes

Named scopes are lambdas whose body sees the current relation as its
receiver and can call relation methods and other scopes:

```crystal
class Post < ApplicationRecord
  scope :published, -> { where(published: true) }
  scope :by_author, ->(id : Int64) { where(author_id: id) }
  scope :popular, -> { where("views >= ?", 10) }
end

Post.published.popular
Post.where(author_id: 1_i64).published
post.comments.published # scopes are available on association queries too
```

Scope arguments need type restrictions. A lambda body returning nil leaves
the relation unchanged. A scope name may not shadow an existing `Query`
method (`order`, `count`, ...); that is a compile-time error.

`default_scope { ... }` is applied to `Model.all` and therefore to class
finders and associations. It is inherited by subclasses and chained when
several declarations exist. `Model.unscoped` returns the bare relation;
`Model.unscoped { ... }` skips that model's default scope for the current
fiber inside the block (and restores it on exception). `unscope(:where)`
removes conditions from a relation but does not skip other parts of the
default scope.

## Ordering, limits and first/last

```crystal
Post.order(:title)                         # ASC
Post.order(:title, :desc)
Post.order(created_at: :desc, title: :asc)
Post.all.order_raw("RANDOM()")
Post.limit(10).offset(20)
```

`first` returns the first record or nil; `first!` on a relation raises
`RecordNotFound`. `take`/`take(n)` and `last`/`last(n)` are available on
relations and models. Without an explicit order, `last` orders by primary
key descending. With an explicit order it uses `COUNT(*)` and offset (or
slices loaded records when a limit/offset is already present). Also
available: `find_nth(index)`, `find_nth!(index)`, ordinals `second`,
`third`, `fourth`, `fifth`, `forty_two`, `second_to_last`,
`third_to_last` and `nth_from_end(index)`.

`any?`, `many?`, `one?`, `none?`, `empty?` and `size` answer from loaded
records first, then run a bounded existence/cardinality query where
possible. `exists?` checks for a row; `Model.exists?(email: x)` and
`Model.exists?("views > ?", 5)` are shorthand for `where(...).exists?`.

`select` chooses columns or expressions. Symbols load partial models; unselected
attributes stay nil unless the column declares a model `default:`, which is
applied when the record is instantiated. Raw strings are kept as extra
attributes readable through `read_attribute`/`[]`:

```crystal
partial = Post.where(id: 1).select(:title).first!
partial.title                    # populated
partial.views                    # model default (nil when none is declared)

row = Post.where(id: 1).select("id", "views + 1 AS next_views").first!
row.read_attribute("next_views") # => 6
```

`reselect(*cols)` replaces the select list (`reselect` with no arguments
restores default model columns); `distinct` adds `SELECT DISTINCT`.

`select` with no columns and `group` with no columns raise
`ArgumentError`; unknown association names in `joins`/`includes`/
`eager_load` raise `ArgumentError`.

## Aggregates and grouping

Scalar aggregates apply WHERE and JOINs but ignore ORDER and LIMIT:

```crystal
Post.where(published: true).count         # Int64
Post.where(published: true).sum(:views)   # Float64, 0.0 when empty
Post.where(published: true).average(:views) # Float64?
Post.where(published: true).avg(:views)   # alias of average
Post.where(published: true).minimum(:views) # Value (nil when empty)
Post.where(published: true).maximum(:views) # Value (nil when empty)
Post.where(published: true).pluck(:title) # Array(Value)
Post.where(published: true).pick(:title)  # Value? (first row)
Post.pick(:id, :title)                    # Array(Value)? or nil when empty
Post.ids                                  # primary keys as Array(Value)
```

`pluck` returns `Array(Saci::Record::Value)`; order, limit and offset
apply, a single column is selected, and an encrypted column is decrypted.
`ids` uses `pluck` on the primary key without loading models. On a
`distinct` relation, `count` counts distinct rows: the base primary key by
default, or the selected columns when `select` is set.

`group` returns a `GroupedQuery` with Rails-style hashes keyed by the group
values. A single group column keeps its column type as the key;
multi-column keys are the values joined by a NUL byte (`"\u0000"`).
`where`, `having`, `order`, `limit`, `offset`, `to_a`, `each`, `first` and
`first!` chain on it:

```crystal
Post.group(:published).count                    # {true => 2, false => 1}
Post.group(:published).sum(:views)              # {true => 30.0, ...}
Post.group(:published).average(:views)
Post.group(:published).minimum(:views)
Post.group(:published).maximum(:views)
Post.group(:user_id).having("COUNT(*) > ?", 5).count
Post.group(:published).having(published: true).count
```

`having` accepts raw SQL with trailing binds, an explicit bind array, or a
hash (nil becomes `IS NULL`, arrays become `IN`). `GroupedQuery` wraps the
grouped relation; `to_a`, `each`, `first` and `first!` run it, while the
`count`/`sum`/`average`/`minimum`/`maximum` methods return grouped hashes.

`annotate("load published posts")` prefixes emitted SQL with a `/* ... */`
comment visible in logs and `explain`. `to_sql` renders SELECT SQL without
executing it. `explain(analyze: true)` returns the adapter's plan as a
string: SQLite uses `EXPLAIN QUERY PLAN` (no analyze variant), PostgreSQL
uses `EXPLAIN` / `EXPLAIN (ANALYZE, BUFFERS)`, MySQL uses `EXPLAIN` /
`EXPLAIN ANALYZE`. `optimizer_hints` and `references` are accepted as
compatibility no-ops.

## Joins and preloading

Symbol joins use association metadata:

```crystal
Post.joins(:user).where("users.email = ?", email)
Post.left_joins(:comments)
Post.left_outer_joins(:comments)           # alias of left_joins
Post.joins("INNER JOIN users u ON u.id = posts.user_id")
Post.includes(:user).includes(comments: :user)
Post.preload(:user)                        # alias of includes
Post.eager_load(:user)
Post.eager_load(comments: :user)
Post.eager_load(:comments).where(comments: {approved: true})
Post.includes(:comments).without(:comments)
```

- `joins(:assoc)` adds an `INNER JOIN` on the association's foreign key
  (and a type condition for polymorphic `has_many`/`has_one as:`).
  `left_joins` uses `LEFT OUTER JOIN`. Unknown associations raise
  `ArgumentError`; `joins` does not support polymorphic `belongs_to` or
  `has_many :through` (both raise), while `has_one :through` and HABTM
  joins are supported. Raw string joins accumulate in call order.
- `includes` (and its alias `preload`) loads associations in separate
  batched queries after the main query. It accepts several associations
  and the nested hash form `includes(comments: :user)` (one nested level
  below the top-level association). Unknown names raise `ArgumentError`.
  Through chains issue one query per level; polymorphic `belongs_to`
  preloads group ids by type. See [Associations](associations.md) for the
  full loading behavior and [N+1 detection](n-plus-one.md).
- `eager_load(:assoc)` adds a `LEFT OUTER JOIN` and reads the associated
  columns from the same result set in one query. `has_many` rows are
  merged back into their owner record. Owners without a match are kept
  (nil or an empty collection); add `where("comments.id IS NOT NULL")`, or
  use `joins(:comments).includes(:comments)`, to keep only owners that
  have one. A hash condition on the joined table filters owners and the
  loaded targets. `limit`/`offset` and `count` count owners, not joined
  rows. The nested form `eager_load(comments: :user)` joins the first
  level and preloads the next. Through chains, polymorphic `belongs_to`,
  targets with a default scope or single-table inheritance, a target
  table already in the query, and custom `select`/`group`/`distinct` fall
  back to a separate preload.
- `without(:assoc)` removes an association from `includes` and
  `eager_load`; it does not remove SQL joins. `references` is a no-op
  marker retained for Rails compatibility.
- Preloading runs when the relation is materialized; calling `includes`,
  `preload` or `eager_load` on a relation alone runs no SQL.

## Finders

Class-level finders operate on the model's default relation (including a
default scope, STI filter and tenant condition, if any):

```crystal
Post.find(1)                    # record or RecordNotFound
Post.find?("1")                 # record or nil
Post.find_by(email: "a@b.c")    # record or nil
Post.find_by!(email: "a@b.c")   # record or RecordNotFound
Post.where(published: true).find_by(title: "Hello")
Post.find_sole_by(slug: "hello") # exactly one, else raises
Post.where(published: true).sole # exactly one, else raises
Post.find_or_create_by(slug: "hello")   # find, else create (not race-safe)
Post.find_or_initialize_by(slug: "x")   # find, else unsaved new record
Post.create_or_find_by(slug: "hello")   # create!, on unique violation find existing
```

`find` accepts one id value (not an array) and raises
`Saci::Record::RecordNotFound` when no row matches; `find?` returns nil.
`find_sole_by`/`sole` raise `RecordNotFound` for zero rows and
`Saci::Record::SoleRecordExceeded` for more than one.
`find_or_create_by` and `find_or_initialize_by` prevent duplicates only by
the initial find; `create_or_find_by` inserts first, catches a recognized
unique-constraint error and returns the existing row (validation errors
still propagate).

`define_finders :email, :name` generates `find_by_email`,
`find_by_email!` and `find_or_initialize_by_email` class methods for
models that prefer static finder names.

## Batches

```crystal
Post.find_each(batch_size: 500) { |post| puts post.title }
Post.find_in_batches(batch_size: 500) { |posts| process(posts) }
Post.where(published: true).in_batches(batch_size: 200) do |batch|
  batch.update_all(seeded: true)
end
```

`find_each` yields records one at a time; `find_in_batches` yields arrays.
Both use `in_batches`, whose `batch_size` defaults to `1000` and must be
positive. Without an explicit order, batches use keyset pagination
(`primary_key > last_id`) in primary-key ascending order, honoring a
custom primary key. With an explicit order, batches use `LIMIT/OFFSET` and
preserve that order. `start:` is an inclusive first primary-key value; `find_in_batches` and
`in_batches` also accept an inclusive `finish:` last primary-key value.
The yielded `BatchEnumerator` supports `each_record`, `pluck`, `count`,
`update_all` and `delete_all`; `in_batches` yields a `Query` per batch.

## Locking

```crystal
Post.transaction do
  post.lock!
  post.update!(views: post.views.not_nil! + 1)
end

post.with_lock do |locked|
  locked.update!(views: locked.views.not_nil! + 1)
end
```

`relation.lock` appends `FOR UPDATE` (or a custom clause such as
`FOR SHARE`) on PostgreSQL and MySQL; SQLite has no row locks, so the
clause is omitted. `lock!` requires an open transaction and raises
`Saci::Record::TransactionRequired` otherwise; it reloads the row with the
lock and raises `RecordNotFound` for a new or missing record.
`with_lock` opens a transaction, calls `lock!`, yields the record and
commits (or rolls back on an exception). `Model.in_transaction?` and
`record.in_transaction?` report whether the current fiber has an open
transaction. Transaction isolation is covered in [Databases](databases.md).

## Raw SQL

Raw helpers run on the current connection (honoring `connected_to` and an
open transaction), use `?` placeholders on every adapter, bind values
through the adapter's conversions and publish the usual `sql.saci` event.
They accept an argument array or trailing arguments; `db:` selects another
handle:

```crystal
Record.select_all("SELECT id, name FROM posts WHERE views > ?", [10])
# => [{"id" => 1_i64, "name" => "Hello"}, ...]

Record.select_value("SELECT count(*) FROM posts")             # => 42_i64
Record.select_value("SELECT count(*) FROM posts WHERE id = ?", 999) # => nil
Record.select_value("SELECT sum(views) FROM posts", as: Float64)
Record.select_values("SELECT name FROM posts ORDER BY id")    # => Array(Value)
Record.select_rows("SELECT name, views FROM posts ORDER BY id") # => [["Hello", 2_i64], ...]
Record.select_rows("SELECT name, views FROM posts ORDER BY id", as: {String, Int64})
Record.select_rows("SELECT name, views FROM posts ORDER BY id", as: {name: String, views: Int64?})
```

`select_all` returns one `Hash(String, Value)` per row (first value wins
for duplicate column names); `select_value` returns the first column of
the first row or nil; `select_values` returns the first column of every
row; `select_rows` returns arrays of values or typed tuples/named tuples
when `as:` is given. Exact decimals such as PostgreSQL `numeric` come back
as `BigDecimal` in untyped helpers; `as: Float64` performs a lossy
conversion. `Record.exec_script(sql, db:)` runs a multi-statement SQL
script without binds.

`Model.find_by_sql(sql, args)` loads models from a hand-written SELECT.
Declared columns are read with their declared types; extra selected
columns are available through `record["alias"]`/`read_attribute`. STI rows
are instantiated as the class named by the inherited type column. No
default scope and no `acts_as_tenant` condition is applied; filter
yourself.

```crystal
posts = Post.find_by_sql("SELECT *, views * 2 AS doubled FROM posts WHERE author_id = ?", [id])
posts.first.try(&.doubled)  # extra column through read_attribute
```

Raw SQL is never tenant-scoped and bypasses model validations, callbacks
and dirty tracking.

## Pagination

`Saci::Pagination` wraps relations and raw SQL with page metadata and HTML
navigation:

```crystal
page = Saci::Pagination.paginate(
  Post.where(published: true).order(created_at: :desc),
  page: 2,
  per_page: 25
)

page.records       # => Array(Post)
page.total_count   # => Int64
page.total_pages   # => Int32
page.current_page  # => Int32
page.per_page      # => Int32
page.next_page     # => Int32?
page.prev_page     # => Int32?

Saci::Pagination.paginate_sql(
  "SELECT year, COUNT(*) AS total FROM posts GROUP BY year ORDER BY year",
  [] of Saci::Record::Value,
  page: 1, per: 20
)
Saci::Pagination.paginate_sql("SELECT name FROM posts", as: {String}, page: 2)
Saci::Pagination.paginate_nav(page, "/posts")
Saci::Pagination.page_url(request, 2)
```

`paginate(query, page: 1, per_page: 25, max_per_page: 100)` runs exactly
two queries: a `COUNT(*)` with the relation's filters/joins (order/limit
ignored) and a page fetch preserving the relation's filters and ordering.
`per_page` clamps to `1..max_per_page`; values below 1 fall back to 25;
pages below 1 become 1 and pages above the last page clamp to the last.
`paginate_sql` wraps the statement in a `COUNT(*)` and appends
`LIMIT`/`OFFSET`; it accepts `as:` tuple/named-tuple forms like
`select_rows`, and `db:`. `paginate_nav(page, base_path, window: 2)`
returns HTML with previous/next links, current page marker and windowed
page links; it returns an empty string for zero or one page. It escapes
link text/URLs and reads labels from `saci.pagination` translations
through `Saci::I18n`. `page_url` preserves existing query parameters and
replaces the `page` parameter.

## Adapter differences

| Behavior | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| Raw SQL placeholders | `?` | `?` rewritten to `$1, ...` | `?` |
| Identifier quoting | double quotes | double quotes | backticks |
| `lock` clause | omitted | `FOR UPDATE` / custom | `FOR UPDATE` / custom |
| `explain` | `EXPLAIN QUERY PLAN` | `EXPLAIN` / `EXPLAIN (ANALYZE, BUFFERS)` | `EXPLAIN` / `EXPLAIN ANALYZE` |
| Boolean and time binds | `0`/`1`, RFC3339 text | native | native |
| Decimal binds | canonical decimal string | string parsed as numeric | string parsed as decimal |
| Arrays and hstore binds | JSON text | native arrays / hstore literal | JSON text |
| `find_by_sql` extra columns | kept on record | kept on record | kept on record |

`explain(analyze: true)` is ignored on SQLite (its plan command has no
analyze variant). `to_sql(adapter)` lets you inspect the SQL for another
adapter without connecting to it.
