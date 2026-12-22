# Associations

Associations declare relationships between models and generate readers,
chainable queries, preloading, dependent cleanup, counter caches and
nested attributes. The macros are `belongs_to`, `has_many`, `has_one`,
`has_many :through`, `has_one :through`,
`has_and_belongs_to_many` and `accepts_nested_attributes_for`.

## Declaring associations

```crystal
class Author < ApplicationRecord
  column id : Int64, primary: true
  column name : String

  has_many :posts
  has_one :profile
  has_many :comments, through: :posts
  has_many :notes, as: :notable
end

class Note < ApplicationRecord
  column id : Int64, primary: true
  column notable_id : Int64
  column notable_type : String
  column body : String

  belongs_to :notable, polymorphic: true
end

class Post < ApplicationRecord
  column id : Int64, primary: true
  column author_id : Int64
  column title : String

  belongs_to :author
  has_many :comments
  has_many :taggings
  has_many :tags, through: :taggings
end

class Comment < ApplicationRecord
  column id : Int64, primary: true
  column post_id : Int64
  column body : String

  belongs_to :post
end

class Tag < ApplicationRecord
  column id : Int64, primary: true
  column name : String
  has_many :taggings
  has_many :posts, through: :taggings
end

class Tagging < ApplicationRecord
  column id : Int64, primary: true
  column post_id : Int64
  column tag_id : Int64
  belongs_to :post
  belongs_to :tag
end
```

Defaults:

- `belongs_to :author` reads `author_id` and resolves class `Author`.
  Override with `foreign_key:` and `class_name:`.
- `has_many :posts` / `has_one :profile` read the owner's primary key and
  match the target's `<owner>_id` column (`author_id` on `Post` and
  `Profile`). Override with `foreign_key:` and `class_name:`. The
  association name is pluralized/singularized for the target class
  (`posts` → `Post`, `comments` → `Comment`).
- `has_many :tags, through: :taggings` traverses the `taggings`
  association. `source:` names the association on the join model (default
  the singular association name, `tag`); `source_type:` filters
  polymorphic join rows by type.
- `has_many :notes, as: :notable` targets `Note` columns `notable_id` and
  `notable_type`; the type value is the owner's class name. `has_one
  :note, as: :notable` is the single-record form.
- `belongs_to :notable, polymorphic: true` reads `notable_type` and
  `notable_id` and resolves any registered model (every model registers
  itself). `joins` cannot join a polymorphic `belongs_to` and raises
  `ArgumentError`; `includes` loads it by grouping ids by type, and
  `eager_load` falls back to that same preload.
- `has_and_belongs_to_many :tags` uses a join table with no model class;
  see [HABTM](#has_and_belongs_to_many).

Readers return:

- `belongs_to` and `has_one`: the record or nil. A `belongs_to` with a nil
  foreign key returns nil; a dangling non-nil foreign key raises
  `Saci::Record::RecordNotFound`. Polymorphic readers return nil when type
  or id is nil and raise `RecordNotFound` for an unknown type or missing
  row.
- `has_many`: a chainable `Saci::Record::Query(Target)`. `size`,
  `empty?` and `any?` use preloaded records first, then the owner's
  counter cache column when present, then SQL. Counts don't load records.
- Association getters on plain lazy associations build a new query or
  lookup; preloaded associations (see [Loading associations](#loading-associations))
  are served from the association cache. `reload` clears the cache.

Writers:

- `belongs_to` always defines a setter. Assigning a persisted record copies
  its primary key into the foreign key; assigning nil clears the foreign
  key; assigning a new record does not persist it and does not copy a key
  unless `autosave: true` is set. `build_<name>`/`create_<name>` exist for `autosave: true`
  `belongs_to` and `has_one` associations; `has_many` readers return a
  query with `build` and `create` methods. `has_one :through` also
  generates a setter and `build_`/`create_` methods to write through the
  intermediate record. A plain `belongs_to` reader with a changed foreign
  key stops using a cached target.
- `has_many` and `has_one` readers are queries/records. `author.posts.build`
  and `author.posts.create` are query methods that apply the owner's
  primary key (on a persisted owner) and save when needed; on an unsaved
  owner the foreign key stays unset. `has_many=` and `has_one=` setters are
  generated for `autosave: true` associations.

## Association options

| Option | Default | Applies to | Meaning |
|---|---|---|---|
| `class_name:` | inferred from name | all | Target model class name |
| `foreign_key:` | `<name>_id` or `<owner>_id` | all | Foreign key column |
| `through:` | nil | `has_many`, `has_one` | Join association to traverse |
| `source:` | singular association name | through | Association on the join model |
| `source_type:` | nil | through | Filter polymorphic join rows by type |
| `as:` | nil | `has_many`, `has_one` | Polymorphic foreign key/type prefix |
| `polymorphic:` | nil | `belongs_to` | Use `<name>_type` and `<name>_id` |
| `dependent:` | nil | `has_many`, `has_one` | `:destroy`, `:delete_all`, `:nullify`, `:restrict_with_exception` |
| `counter_cache:` | nil | `belongs_to` | `true` or a column name |
| `touch:` | nil | `belongs_to` | `true` or a timestamp column name |
| `autosave:` | nil | `belongs_to`, `has_many`, `has_one` | Save associated records with the owner |
| `join_table:` | sorted table names | HABTM | Join table name |
| `association_foreign_key:` | `<target>_id` | HABTM | Target foreign key in join table |

## Dependent cleanup

`dependent:` runs when the owner is destroyed, after `before_destroy` and
inside `around_destroy`; a `before_destroy` abort leaves dependents in
place:

- `:destroy` destroys each child through its own `destroy` (validations
  are skipped by `destroy`, child callbacks run). For `through:` it
  destroys the join rows.
- `:delete_all` deletes matching rows directly with SQL, without child
  callbacks. For `through:` it deletes join rows.
- `:nullify` sets the foreign key column to NULL directly (for a
  polymorphic `has_many as:` it also clears the type column). It is not
  supported on `has_many :through` and raises `RecordNotSaved` on destroy.
- `:restrict_with_exception` raises `Saci::Record::DeleteRestrictionError`
  when any dependent child exists; the owner is not deleted.

`has_one` and `has_many` support all four options for plain associations;
`has_many :through` supports `:destroy`, `:delete_all` and
`:restrict_with_exception`. `has_one :through` does not implement
dependent cleanup. HABTM does not accept `dependent:`; delete join rows
explicitly or use a join model.

## Counter caches

Add `counter_cache:` to the child's `belongs_to` and a numeric column on
the parent:

```crystal
class Post < ApplicationRecord
  belongs_to :author, counter_cache: true      # author.posts_count
end

class Author < ApplicationRecord
  column id : Int64, primary: true
  column posts_count : Int64, default: 0
  has_many :posts
end
```

With `counter_cache: true`, the maintained column is the child model's
table name plus `_count` (`posts_count` for `Post`); pass a Symbol to
choose another column (`counter_cache: :published_posts_count`). The
counter is adjusted with an atomic
`UPDATE ... COALESCE(column, 0) + 1` / `- 1` in the child's `after_create`
and `after_destroy` callbacks (not on update). The owner's
`association.size`, `empty?` and `any?` read the counter column without
running SQL when the association is not loaded. Creating through the
association query updates the owner's in-memory counter.

`Model.update_counter(id, :posts_count, delta)`,
`Model.update_counters(id, posts_count: delta, ...)`,
`record.update_counter(:posts_count, delta)` and
`Model.reset_counters(id, :posts)` perform atomic or recount writes.
`reset_counters` recomputes the conventional `<child_table>_count` (or
`<assoc>_count`) column for each named `has_many` association and raises
`UnknownAttributeError` for an unknown association or column. Custom
counter column names are not deduced by `reset_counters`; write the count
with `update_columns` or `update_counter`. All of these writes skip
validations and callbacks.

## Has and belongs to many

```crystal
class Article < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  has_and_belongs_to_many :tags
end

class Tag < ApplicationRecord
  column id : Int64, primary: true
  column name : String
end

article.tags << tag              # idempotent join row
article.tags.delete(tag)         # alias: article.delete(tag)
article.tags = [tag1, tag2]      # replace all join rows
article.tags.where(name: "x")    # chainable Query
Article.includes(:tags).to_a     # preloads in two queries
Article.joins(:tags).where("tags.name = ?", "x")
```

Defaults: `join_table` is the two table names sorted (`articles_tags`),
`foreign_key` is `<owner>_id` (`article_id`), and
`association_foreign_key` is `<target>_id` (`tag_id`). With
schema-qualified tables the join table shares the selected schema (see
`Saci::Record.habtm_join_table`). The join table has no model and usually
has no primary key; create it with `create_join_table :articles, :tags`
(see [Migrations](migrations.md)). The HABTM reader returns a `Query`;
`add_<name>` and `tags <<` insert idempotent join rows, while
`delete_<name>`/`delete` remove join rows (the target row is kept). On a
persisted owner, `<<`/`add_<name>` require a persisted target (raising
`RecordNotSaved` for an unsaved target), and `= [...]` replaces all join
rows, skipping targets without a primary key. On an unsaved owner the
reader returns an empty relation, so `tags << tag` raises `ArgumentError`
from the query while `add_tags(tag)` and `tags = [...]` raise
`RecordNotSaved`. `delete` is a no-op when either record is unsaved.
`includes` preloads the target collection in two queries, and `joins`
works through the join table. HABTM associations are recognized by
`check_schema!` as join tables without models.

## Loading associations

By default an association loads when you read it: `post.author` runs a
`find`, and `post.comments.to_a` runs a query for the owner's foreign key.
Avoid N+1 queries by preloading:

```crystal
Post.includes(:author, :comments).to_a
Post.includes(comments: :author).where(published: true).to_a
Post.preload(:author)                         # alias of includes
Post.eager_load(:author, :comments).to_a      # one query, LEFT OUTER JOIN
Post.eager_load(comments: :author).to_a       # nested
```

- `includes` and `preload` load associated records in batched extra
  queries after the main query. Several names can be passed; the nested
  hash form preloads one nested level on the loaded records. Unknown
  association names raise `ArgumentError`; through chains and polymorphic
  targets are batched. Preloaded records are attached to each owner's
  association cache so readers return them without SQL.
- `eager_load` adds a `LEFT OUTER JOIN` and reads the associated columns
  from the same result set in one query. It works with `belongs_to`,
  `has_one` and `has_many`; `has_many` rows are merged back to one owner
  record and duplicate owners are removed. Owners without a match are
  kept: a missing `belongs_to`/`has_one` reads as nil and a missing
  `has_many` as an empty collection, without a query. A condition on the
  joined table (`where(comments: {approved: true})`) still filters owners
  and loads only matching targets. `limit`/`offset` and `count` apply to
  owner records, not joined rows. The nested hash form
  (`eager_load(comments: :author)`) joins the first level and preloads the
  nested one. Through chains, polymorphic `belongs_to`, targets with a
  default scope or STI, a table already joined in the query, and custom
  `select`/`group`/`distinct` fall back to a separate preload.
- `without(:assoc)` drops an association from `includes`/`eager_load`; it
  does not remove `joins`.
- `includes` on an association getter (`post.comments.includes(:author)`)
  is a query chain method and works normally.
- [N+1 detection](n-plus-one.md) reports lazy loads and unused eager
  loads when enabled.

Automatic inverse associations: there is no `inverse_of:` option; when a
child is loaded through a plain `has_many` or `has_one` (lazily or through
`includes`/`eager_load`), its unique matching `belongs_to` pointing back at
the owner is filled from the owner record, so `post.comments.each(&.post)`
runs no extra query. A polymorphic `belongs_to` is filled when the type
and id match. If the foreign key or type changes, the cached inverse is
ignored and the next read queries SQL. Through associations reuse the
loaded join records, so `author.comments.each { |c| c.post.author }` runs
no extra queries. Preloading a `belongs_to` never fills the target's
`has_many`: the loaded batch is not the whole collection, so
`comment.post.comments` still queries.

## Autosave

`autosave: true` makes the owner's save write associated records in the
same transaction:

```crystal
class Post < ApplicationRecord
  belongs_to :author, autosave: true
  has_many :comments, autosave: true
end

post = Post.new(title: "Hello")
comment = post.comments.build(body: "First")
post.author = Author.new(name: "Ana")
post.save!                       # saves author, post, and comment in one transaction
post.comments = [comment]        # replaces tracked children for the next save
```

- `belongs_to ... autosave: true` tracks an assigned parent, validates it
  with the owner, and saves it before the owner so its generated primary
  key can be copied into the foreign key. `build_<name>` and
  `create_<name>` are generated.
- `has_many ... autosave: true` tracks `build_<name>`/`create_<name>`
  children and an assigned collection (`has_many=`). New or dirty children
  are validated with the owner and saved after the owner; invalid children
  add `<association> is invalid` to the owner's errors and nothing is
  written. Children loaded through `includes` are also saved if dirty when
  the owner saves. `has_many=` replaces the tracked list without deleting
  previously persisted children that are no longer listed.
- `has_one ... autosave: true` tracks the assigned/built child, sets its
  foreign key from the owner, and saves it after the owner in the same
  transaction.
- A child validation failure adds an error to the owner; a failure while
  writing raises `Saci::Record::RecordNotSaved` and rolls back the owner
  write. Without `autosave: true`, assigned or built records are not saved
  by the owner; save them explicitly.

## Nested attributes

`accepts_nested_attributes_for` lets one form-shaped payload create,
update and optionally destroy associated records:

```crystal
class Post < ApplicationRecord
  has_many :comments
  accepts_nested_attributes_for :comments, allow_destroy: true,
    reject_if: :all_blank, limit: 10
end

Post.create!(title: "Hi", comments_attributes: [
  {body: "first"},
  {id: "7", body: "edited"},
  {"id" => "8", "_destroy" => "1"},
])

post.comments_attributes = params.require(:post)["comments_attributes"]
  .as_a.map(&.as_h)
```

| Option | Default | Meaning |
|---|---|---|
| `allow_destroy:` | `false` | Honor truthy `_destroy` entries and destroy the listed child |
| `reject_if:` | nil | Only `:all_blank` is supported; drops entries whose values other than `id` and `_destroy` are blank |
| `limit:` | nil | Maximum number of new children accepted in one assignment; raises `Saci::Record::TooManyRecords` when exceeded |
| `update_only:` | `false` | For `has_one`/`belongs_to`, update an existing child instead of replacing it |

The setter accepts an Array of hashes/named tuples, a single hash/named
tuple, or an index-keyed hash (`{"0" => {...}, "1" => {...}}`). Entries
with `id` update that child; an `id` that does not belong to the owner for
`has_many`/`has_one` raises `RecordNotFound`. A truthy `_destroy`
(`"1"`, `"true"`, `true`, non-zero number) schedules destruction when
`allow_destroy: true`. New children are validated with the owner and
written in one transaction; invalid children add `<association> is
invalid` to the parent's errors and nothing is written. `has_many :through`
and HABTM targets are not supported; declare nested attributes on the join
model instead. Nested attributes inside nested attributes raise
`ArgumentError` at runtime, unsupported `reject_if:` values raise at
compile time, and association kinds other than `has_many`, `has_one` and
`belongs_to` raise `ArgumentError` when assigned.

## Strict loading

Strict loading turns lazy association reads into exceptions:

```crystal
class AuditEntry < ApplicationRecord
  strict_loading_by_default
end

post = Post.strict_loading.includes(:author, :comments).to_a.first
post.strict_loading!                        # one record
post.strict_loading!(false)                 # turn it off
Post.strict_loading(mode: :n_plus_one_only).to_a
```

`strict_loading_by_default` (macro) applies to every instance of a model;
`Model.strict_loading(value = true, mode: :all)` and
`relation.strict_loading(...)` apply to loaded records and keep the flag
through chained scopes; `record.strict_loading!(value = true, mode: :all)`
changes one record. `strict_loading?` reports whether a record is strict
and `strict_loading_mode` returns `:all`, `:n_plus_one_only` or nil. An
unknown mode raises `ArgumentError`.

Mode `:all` raises `Saci::Record::StrictLoadingViolationError` when a
`belongs_to`, `has_one` or materialized `has_many` association would run
SQL lazily. Preloaded associations keep working; they are also marked
strict. Counts (`size`, `empty?`, `any?` on an unloaded `has_many` query)
still run their SQL and are not rejected by strict loading.

Mode `:n_plus_one_only` allows a record loaded alone to load its
associations; a record loaded together with others (a list, or children
loaded from a record) is upgraded to `:all` for that record. The mode is
inherited by records loaded from a strict record, so
`post.comments.each(&.author)` on a list-loaded post raises while
`Post.strict_loading(mode: :n_plus_one_only).where(id: id).first.not_nil!.author`
works, and `Post.find(id).strict_loading!(mode: :n_plus_one_only).author`
works too. `strict_loading_by_default` does not accept a mode and defaults
to `:all`.

## Adapter differences

| Behavior | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| Default foreign key enforcement | `PRAGMA foreign_keys=ON` on every Saci connection; opt out globally or with `?foreign_keys=off` | Always enforced by the server | Always enforced by the server |
| Standalone `add_foreign_key`/`remove_foreign_key` | Raises `ArgumentError`; declare FKs inside `create_table` | Supported | Supported |
| Identifier quoting in generated join SQL | double quotes | double quotes | backticks |
| `dependent:` and counter-cache SQL | Same semantics; SQLite serializes writers | Same semantics | Same semantics |
| Row locks | Not used | Supported by `lock` | Supported by `lock` |
