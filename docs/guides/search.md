# Search

Saci provides full-text search through `search_scope` (PostgreSQL
`tsvector` and SQLite FTS5), lower-level SQLite FTS5 helpers
(`create_fts_table`, `fts_search`, `search_fts`), and pgvector vector
search. Use `search_scope` for one portable API across PostgreSQL and
SQLite; use the FTS5 helpers when you want direct FTS5 control on SQLite,
and vector search for nearest-neighbor queries on PostgreSQL.

## Portable full-text search: search_scope

Declare a search index in a migration and a matching scope on the model:

```crystal
class AddBillSearch < Saci::Record::Migration
  def change
    # PostgreSQL: stored generated tsvector column `search_vector` + GIN index.
    # SQLite: external-content FTS5 index `bills_fts` over title and body.
    add_search_index :bills, {title: "A", body: "B"}, config: "portuguese", unaccent: true
  end
end

class Bill < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column body : String
  column status : String

  search_scope :search, against: {title: "A", body: "B"}, config: "portuguese",
    unaccent: true, prefix: true, column: :search_vector
end

Bill.search("creche municipal")                  # best match first
Bill.where(status: "open").search("cre").limit(20)
bill = Bill.search("educacao", highlight: :body).first.not_nil!
bill.search_rank                                 # Float64? (higher is better)
bill.search_highlight(:body)                     # "Vagas na <mark>Educação</mark> infantil"
```

`search_scope :name, against:, ...` defines `Model.name(query, highlight: nil)`
and the chainable `Query#name(query, highlight: nil)`. The scope name may
not shadow an existing `Query` method (that raises at compile time).
Options:

| Option | Default | Meaning |
|---|---|---|
| `against:` | required | Searched columns: Array, Hash or NamedTuple with weights `"A"`..`"D"`; at least one column required |
| `config:` | `"simple"` | PostgreSQL text search configuration; validated name; ignored on SQLite |
| `unaccent:` | `false` | PostgreSQL uses `<config>_unaccent`; SQLite ignores the option (fold accents through the index tokenizer) |
| `prefix:` | `false` | Match word prefixes (`word:*` on PostgreSQL, `"word"*` on FTS5) |
| `any_word:` | `false` | Combine terms with OR instead of AND |
| `column:` | nil | PostgreSQL stored `tsvector` column to query (usually indexed with GIN); computed from `against:` when absent; ignored on SQLite |
| `ranked_by:` | `:rank` | PostgreSQL `:rank` (`ts_rank`) or `:rank_cd` (`ts_rank_cd`); SQLite always uses `bm25` |
| `normalization:` | `0` | PostgreSQL rank normalization integer passed to `ts_rank`/`ts_rank_cd` |
| `highlight:` | nil | Highlight tuning NamedTuple with `max_words: 35`, `min_words: 15`, `max_fragments: 0`, `fragment_delimiter: " ... "`; pass any subset of those keys |

The query argument is user input: it is split on whitespace (double quotes
and control characters are dropped), each word is quoted so operator
syntax never reaches the database, and words are combined with AND (or OR
with `any_word: true`). A blank query returns a relation that matches
nothing without raising. On PostgreSQL the match is
`vector @@ to_tsquery(config, ...)`; on SQLite it joins `<table>_fts` and
uses `fts MATCH ?`. Results are ordered best match first: `ts_rank`/`ts_rank_cd`
descending on PostgreSQL, `bm25` on SQLite. `search_rank` returns the
selected rank as `Float64?` (nil on records loaded outside a search
scope). On SQLite the `against:` weights map to `bm25` weights (A = 1.0,
B = 0.4, C = 0.2, D = 0.1; no weight uses A).

### Highlighting

Pass `highlight:` to `search` to select one or more searched columns:

```crystal
hit = Bill.search("educacao", highlight: :body).first.not_nil!
hit.search_highlight(:body)                       # HTML-escaped, <mark> by default
hit.search_highlight(:body, start: "<b>", stop: "</b>")
hit = Bill.search("educacao", highlight: [:title, :body]).first.not_nil!
hit.search_highlight(:title)
```

The highlighted column must be listed in `against:`; otherwise
`ArgumentError` is raised. PostgreSQL selects `ts_headline(...)` and
SQLite selects `snippet(...)` as `search_highlight_<column>`. The returned
text is HTML-escaped and the match markers are replaced with `start:` and
`stop:` (`<mark>`/`</mark>` by default). `search_highlight` returns nil
when that column was not requested or the record was not loaded through
that search. PostgreSQL uses `highlight:` tuning for `ts_headline`
(`MaxWords`, `MinWords`, `MaxFragments`, `FragmentDelimiter`); SQLite
`snippet` uses `max_words` (clamped to 1..64 tokens) and
`fragment_delimiter` as the ellipsis.

### Search migrations

`add_search_index(table, against, config: "simple", unaccent: false, column: :search_vector, tokenize: nil)`
is reversible in `change`:

- On PostgreSQL it adds a stored generated `tsvector` column named
  `column` built from `against` with the weights and a GIN index on it. With
  `unaccent: true` it ensures the `unaccent` extension and a
  `<config>_unaccent` text search configuration (a copy of `config` whose
  word mappings use the `unaccent` dictionary), and the column/query/
  highlights use that configuration.
- On SQLite it creates an external-content FTS5 index `<table>_fts` over
  the `against:` columns in order, using
  `tokenize: tokenize || (unaccent ? "unicode61 remove_diacritics 2" : nil)`.
- On MySQL it raises `ArgumentError`.

`remove_search_index(table, column = :search_vector)` drops the index and
column on PostgreSQL or the FTS5 table/triggers on SQLite; it is
irreversible inside `change` (use `up`/`down` or `revert`).
`create_unaccent_search_config(config)` creates the PostgreSQL
`<config>_unaccent` configuration and extension when missing, is a no-op
on other adapters and while reverting.

On PostgreSQL you can declare a `tsvector` column directly:

```crystal
create_table :bills do |t|
  t.string :title
  t.text :body
  t.tsvector :search_vector, against: {title: "A", body: "B"},
    config: "portuguese", unaccent: true
  t.index :search_vector, using: :gin
end
```

`t.tsvector` without `against:` is a plain `tsvector` column; with
`against:` it is a stored generated column (`STORED`, since PostgreSQL has
no virtual columns). `t.tsvector` raises when rendered for SQLite or
MySQL because `tsvector` is PostgreSQL-only; use `add_search_index` for a
portable migration. Generated search columns need no model declaration and
are ignored by `check_schema!` drift checks. Schema dumps keep the
generation expression and recreate the text search configurations it
depends on.

## SQLite FTS5 helpers

For direct FTS5 control on SQLite, create the index in a migration and
register the columns in the model:

```crystal
class CreatePostsFts < Saci::Record::Migration
  def change
    create_fts_table :posts, [:title, :body],
      tokenize: "unicode61 remove_diacritics 2", external_content: true
  end
end

class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column body : String
  fts_search [:title, :body]   # registration only: no DDL, no rebuild
end

Post.search_fts("crystal").where(published: true).limit(10).to_a
Post.where(published: true).search_fts("crystal").to_a
```

`create_fts_table(table, columns, tokenize: nil, external_content: false, primary_key: "id")`
is SQLite-only (raises `ArgumentError` on PostgreSQL/MySQL). It creates
the FTS5 virtual table `<table>_fts`, AFTER INSERT/UPDATE/DELETE triggers
that keep it in sync with the base table, and backfills existing rows.
`tokenize:` is the FTS5 tokenizer spec (for example
`"unicode61 remove_diacritics 2"`, `"porter unicode61"`, `"trigram"`).
`external_content: true` reads text from the base table
(`content=`/`content_rowid=`) instead of storing a copy; its triggers use
the FTS5 `'delete'` command with old values. `create_fts_table` is
reversible in `change` to `drop_fts_table`; `drop_fts_table(table)` drops
the triggers and virtual table and is irreversible inside `change`.

`fts_search [:title, :body]` on the model validates the column names and
registers them at boot. `Model.search_fts(query)` and
`Query#search_fts(query)` join `<table>_fts` on the primary key, match
`MATCH ?`, order by FTS5 rank and return a chainable `Query` (so further
`where`, `order`, `limit` and `count` work). A blank query matches
nothing. The query string is passed as an FTS5 `MATCH` bind, so it is FTS5
query syntax (not sanitized into plain words); use `search_scope` for
sanitized user queries, or quote terms with
`Saci::Record::TextSearch.terms` and
`Saci::Record::TextSearch.fts5_query_text`. Searching a model with no
registered FTS index raises `ArgumentError`.

The older `Saci::Record::FTS.setup(model, columns, tokenize:,
external_content:, force: false)` creates the same table/triggers at
runtime and registers the model; it is deprecated in favor of
`create_fts_table` + `fts_search`. When the index already matches the
columns, tokenizer, triggers and content mode (and is in sync), it only
registers the model; `force: true` always rebuilds. `FTS.rebuild!(model)`
re-reads base rows into the index, `FTS.teardown(model)` drops the index
objects and unregisters the model, and `FTS.in_sync?(conn, adapter, table,
pk, external_content)` checks consistency. All FTS helpers are SQLite-only
and raise `ArgumentError` on other adapters.

## Vector search (pgvector)

Vector search uses PostgreSQL with the `pgvector` extension. `Saci::Vector`
is a registered column type that round-trips through PostgreSQL `vector`
and as text (`[1,2,3]`) on SQLite and MySQL:

```crystal
class CreateReports < Saci::Record::Migration
  def change
    enable_extension :vector
    create_table :reports do |t|
      t.text :description
      t.string :status
      t.vector :embedding, dimensions: 1024
      t.index :embedding, using: :hnsw, opclass: :cosine,
        with: "m = 16, ef_construction = 64"
    end
  end
end

class Report < ApplicationRecord
  column id : Int64, primary: true
  column description : String
  column status : String
  column embedding : Saci::Vector
end

vector = Saci::Vector.new([0.1, 0.2, 0.3])
report = Report.create!(description: "x", embedding: vector)
similar = Report.where(status: "open")
  .nearest_neighbors(:embedding, vector, k: 10, distance: :cosine)
similar.first.try(&.neighbor_distance)   # Float64?
```

- Create the extension with `enable_extension :vector` before using
  `t.vector` (or use `add_column :reports, :embedding, :vector, size: 1024`
  on an existing table). `t.vector :embedding, dimensions: 1024` renders
  `VECTOR(1024)` on PostgreSQL and `TEXT` on SQLite/MySQL; dimensions must
  be between 1 and 16000 if given.
- `Saci::Vector.new(values)` accepts any `Enumerable(Number)` and stores
  `Float32` values; non-finite values raise `ArgumentError`. `to_s`
  renders `[1.0,2.0]`, `to_json` a JSON array, and `parse?` /
  `from_binary?` decode pgvector text and binary forms. Models read and
  write vectors on all adapters; SQLite/MySQL store the text form.
- `nearest_neighbors(column, vector, k: nil, distance: :l2)` is available
  on models and queries. It filters `column IS NOT NULL`, selects the
  distance as `neighbor_distance` (available as `record.neighbor_distance`)
  and orders closest first; `k:` adds `LIMIT k`. `distance:` accepts:
  `:l2` (default, `<->`; alias `:euclidean`), `:cosine` (`<=>`),
  `:inner_product` (`<#>`; `neighbor_distance` reports the inner product
  itself) and `:l1` (`<+>`; alias `:taxicab`). An unknown distance or an
  empty query vector raises `ArgumentError`. It raises `ArgumentError` on
  SQLite and MySQL (PostgreSQL with pgvector required).
- Index options `using: :hnsw` or `:ivfflat`, `opclass: :cosine`/`:l2`/
  `:inner_product`/`:l1` (or a Hash per column; these map to
  `vector_cosine_ops`, `vector_l2_ops`, `vector_ip_ops`, `vector_l1_ops`,
  and `vector_*_ops` names pass through), and `with:` index parameters
  such as `"m = 16, ef_construction = 64"` for HNSW or `"lists = 100"` for
  IVFFlat.

## Adapter differences

| Feature | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| `search_scope` | FTS5 index, `bm25` ranking, `snippet` highlights | `tsvector`/`tsquery`, `ts_rank`/`ts_rank_cd`, `ts_headline` | Raises `ArgumentError` |
| `add_search_index` | External-content FTS5 table + triggers | Generated stored `tsvector` column + GIN index | Raises `ArgumentError` |
| `unaccent: true` | `unicode61 remove_diacritics 2` tokenizer via index | `<config>_unaccent` configuration + `unaccent` extension | Raises |
| `create_fts_table` / `fts_search` / `search_fts` | Supported (FTS5) | Raise `ArgumentError` | Raise `ArgumentError` |
| `FTS.setup` | Supported (deprecated) | Raises `ArgumentError` | Raises `ArgumentError` |
| `t.tsvector` | Raises `ArgumentError` | `TSVECTOR` (generated with `against:`) | Raises `ArgumentError` |
| `t.vector` | `TEXT` (text form) | `VECTOR(n)` | `TEXT` (text form) |
| `nearest_neighbors` | Raises `ArgumentError` | pgvector required | Raises `ArgumentError` |
