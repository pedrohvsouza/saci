# Callbacks

Callbacks run at points in a record's lifecycle: validation, save, create,
update, destroy and transaction commit. Declare them in the model body with
method names, inline lambdas or blocks. This guide covers the callback
order, halting, `after_commit`, `touch` and the write methods that skip
callbacks.

## Declaring callbacks

```crystal
class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column locked : Bool, default: false
  column views : Int32, default: 0
  timestamps

  before_validation :normalize_title
  before_validation :set_default_title, on: :create
  before_save :track_edit
  before_create { |post| post.views = 0 }
  after_create :notify
  around_save :measure_save
  before_update :check_editable
  after_update :record_update
  before_destroy :check_not_locked
  after_destroy :cleanup
  after_commit :reindex
  after_commit :notify_created, on: :create

  def normalize_title
    self.title = title.try(&.strip)
  end

  def set_default_title
    self.title ||= "Untitled"
  end

  def track_edit
  end

  def notify
  end

  def measure_save(&)
    yield
  end

  def check_editable
  end

  def record_update
  end

  def check_not_locked
    throw_abort if locked
  end

  def cleanup
  end

  def reindex
  end

  def notify_created
  end
end
```

Callback macros:

| Macro | Runs | `on:` values |
|---|---|---|
| `before_validation` | Before validations in `valid?` | `:create`, `:update` |
| `before_save` | Before create or update write | none |
| `after_save` | After create or update write | none |
| `before_create` / `after_create` | Around a new record's INSERT | none |
| `before_update` / `after_update` | Around a persisted record's UPDATE | none |
| `before_destroy` / `after_destroy` | Around a destroy | none |
| `around_save` / `around_create` / `around_update` / `around_destroy` | Wrap the write or destroy | none |
| `after_commit` | After the write commits (or immediately outside a transaction) | `:create`, `:update`, `:destroy` |

Each callback accepts symbol method names, inline lambdas
(`after_create -> { ... }`) and a block with an optional `|record|`
parameter. Chains run in declaration order, with callbacks declared on
parent classes first; each subclass chain appends to its parent chain via
`previous_def`. Callback names can be repeated to add several methods.

`around_*` callbacks wrap the operation: a method form receives a block
and must call `yield`; a block form takes `|record, proceed|` and must call
`proceed.call`. An `around_*` callback that never yields (or never calls
`proceed.call`) halts the operation. Lambdas are accepted for non-around
callbacks only; `around_*` raises at compile time if given a lambda or a
block without two arguments.

`on:` is accepted by `before_validation` and `after_commit` only. Other
values raise at compile time. `before_validation` with `on: :create` or
`:update` runs only when the validation context matches; `save`/`save!`
choose `:create` for a new record and `:update` for a persisted one, and
`valid?(:create)` / `valid?(:update)` choose the context explicitly.
Calling `valid?` triggers `before_validation` callbacks even when you do
not save.

## Order

On create:

1. `before_validation` (unconditional, then `on: :create`)
2. validations
3. `before_save`
4. `around_save` before yield
5. `before_create`
6. `around_create` before yield
7. INSERT
8. `around_create` after yield
9. `after_create`
10. `around_save` after yield
11. `after_save`
12. `after_commit` unconditional, then `after_commit on: :create`

On update:

1. `before_validation` (unconditional, then `on: :update`)
2. validations
3. `before_save`
4. `around_save` before yield
5. `before_update`
6. `around_update` before yield
7. UPDATE
8. `around_update` after yield
9. `after_update`
10. `around_save` after yield
11. `after_save`
12. `after_commit` unconditional, then `after_commit on: :update`

On destroy:

1. `before_destroy`
2. `around_destroy` before yield
3. `dependent:` cleanup
4. DELETE
5. `around_destroy` after yield
6. `after_destroy`
7. `after_commit` unconditional, then `after_commit on: :destroy`

Dirty state is committed before `after_create`/`after_update` run, so
those callbacks and `after_save` can read `saved_changes` and
`previous_changes`. `after_create`/`after_update` run after the write and
before `after_save`; a save callback that raises leaves the record
persisted unless it runs inside a transaction (for example with autosaved
associations or explicit `transaction`).

There is no `after_validation` callback. There is no `after_rollback`
callback either; see [Transactions](#transactions-and-after_commit) for
what happens when a transaction rolls back.

## Halting a save or destroy

`throw_abort` (the Rails `throw :abort` equivalent) raises an internal
`CallbackAbort` that `save`, `destroy` and `valid?` catch:

```crystal
class Post < ApplicationRecord
  before_save :validate_state
  before_destroy :ensure_unlocked

  def validate_state
    throw_abort if title.try(&.empty?)
  end

  def ensure_unlocked
    throw_abort if locked
  end
end

post.save      # => false; post.halted? => true; nothing written
post.save!     # raises Saci::Record::RecordNotSaved
post.destroy   # => false; children and row remain
post.destroy!  # raises Saci::Record::RecordNotDestroyed
```

- In `valid?`, `throw_abort` from `before_validation` marks the record
  halted, returns `false` and skips the validators. `save` returns false;
  `save!` raises `RecordNotSaved` (not `RecordInvalid`).
- In `before_save`, `before_create`, `before_update`, `before_destroy` or
  in an `around_*` callback before it yields, `throw_abort` stops the
  operation: no SQL is written, `save`/`destroy` return false and
  `halted?` is true. For destroy, `before_destroy` runs before dependent
  cleanup, so halting leaves dependent rows untouched.
- An `around_*` callback that never calls `yield`/`proceed.call` halts the
  same way. If an `around_*` callback calls `proceed`, then calls
  `throw_abort` after it, the write already happened and the exception is
  re-raised as `Saci::Record::CallbackAbort`.
- `halted?` is reset at the start of the next `valid?`, save or destroy
  attempt. Calling `throw_abort` outside a callback raises
  `CallbackAbort`.
- Raising any other exception propagates; in an explicit transaction it
  rolls the transaction back. `save` does not wrap normal model saves in a
  transaction, except when pending autosave/nested association writes
  need one.

## Transactions and after_commit

`after_commit` runs after the write is committed:

```crystal
Saci::Record::Base.transaction do
  post.update!(title: "Committed")
  # after_commit has not run yet
end
# after_commit runs now
```

- Outside a transaction, `after_commit` runs at the end of the save or
  destroy, after `after_save`/`after_destroy`. Inside a transaction
  (`Record.transaction`, `Model.transaction`, `record.with_lock`, or an
  autosave/nested save), `after_commit` callbacks are deferred to the
  outermost transaction on that database and run in save order after
  commit.
- If the transaction raises any exception or `DB::Rollback`, the
  deferred callbacks are discarded. `after_create`/`after_update` and
  `after_destroy` callbacks already ran before the rollback; only
  `after_commit` is discarded. There is no `after_rollback` macro; run
  rollback compensation in your own `rescue`/`ensure` around the
  transaction.
- `after_commit` without `on:` runs after every save and destroy in
  addition to the action-specific chain. `after_commit on: :create` runs
  after create commits; `on: :update` after update; `on: :destroy` after
  destroy. Within each, the unconditional `after_commit` chain runs
  first, then the action-specific chain.
- A failed validation or a halted callback does not run `after_commit`.
- Transactions are per fiber and per database; callbacks deferred for one
  database are not run by a commit on another database. In tests using
  the transactional helper, deferred callbacks can be flushed with
  `Saci::Testing.flush_after_commit!`; see [Testing](testing.md).

The transaction API, isolation levels and rollback behavior are covered
in [Databases](databases.md).

## Touch

`touch` writes the current time to `updated_at` (when the model uses
`timestamps`) and to any named timestamp columns, skipping validations and
callbacks:

```crystal
post.touch                     # bump updated_at
post.touch(:viewed_at)         # bump updated_at (if present) and viewed_at
Post.new(title: "x").touch     # => false for a new record
Post.where(published: true).touch_all
Post.where(published: true).touch_all(:viewed_at, time: Time.utc(2026, 1, 1))
```

- `record.touch` returns false for a new record; otherwise it runs direct
  SQL, updates the in-memory attributes, marks them clean, and returns
  true. Unknown column names raise `UnknownAttributeError`; a read-only
  record raises `ReadOnlyRecord`. If the model has no timestamps and no
  columns are given, there is no SQL and it returns true.
- `touch(*columns)` accepts any declared column name (typically timestamp
  columns) and sets it to the same time. `updated_at` is set when the
  model has timestamps, even if not listed.
- `Model.touch_all(*names, time: nil)` and `relation.touch_all(*names,
  time: nil)` update
  every row in scope and return the number of rows affected. They skip
  validations and callbacks and do not load records; unknown column names
  raise `UnknownAttributeError`.
- `belongs_to :parent, touch: true` touches the parent's `updated_at`
  (when the parent has timestamps) after the child's save and destroy;
  `touch: :column` touches that parent column too, and still touches
  `updated_at` when the parent has timestamps. This is a direct `UPDATE`
  on the parent table.
- `Saci::Record.no_touching { ... }` suppresses instance `touch` and
  `belongs_to touch:` writes inside the block (nestable). Normal saves
  still maintain the record's own timestamps, and `touch` returns true
  without writing while suppressed.

## Skipping callbacks and validations

| Operation | Validations | Callbacks | Timestamps |
|---|---|---|---|
| `save`, `save!`, `create`, `create!`, `update`, `update!` | run | run | maintained |
| `update_attribute` | skipped | run | maintained |
| `increment!`, `decrement!`, `toggle!` | skipped | run | maintained |
| `update_columns`, `update_column` | skipped | skipped | not touched |
| `touch`, `touch_all` | skipped | skipped | `updated_at`/named columns set |
| `destroy`, `destroy!` | skipped | run | not applicable |
| `upsert`, `upsert_all`, `insert_all`, `insert_all!` | skipped | skipped | maintained on upsert/insert, preserved on conflict |
| `update_all`, `delete_all` on a relation | skipped | skipped | not touched |
| `Model.copy_from` / `Record.copy_from` | skipped | skipped | filled by `Model.copy_from` when timestamps are omitted |
| `delete_all` instead of `destroy` | skipped | skipped | not applicable |

Details on the direct-write methods:

- `update_columns(name: value, ...)` and `update_columns({name => value})`
  write the named columns directly, skip validations, callbacks and
  timestamp maintenance, mark those attributes clean and return true.
  They raise `RecordNotSaved` on a new record, `UnknownAttributeError`
  for an unknown attribute and `ArgumentError` when asked to update the
  primary key. An empty call returns true without SQL.
- `update_column(name, value)` does the same for one column and raises
  `RecordNotSaved` on a new or destroyed record.
- `update_attribute(name, value)` assigns the attribute and saves through
  the normal persistence path without validations; it runs callbacks and
  timestamps, returns a Bool and raises `UnknownAttributeError` for an
  unknown attribute.
- `increment!`/`decrement!` adjust a numeric column by a delta (default 1)
  and save, skipping validations while running callbacks and timestamps;
  they return `self` and raise `ArgumentError` for a non-numeric column.
  `toggle!` flips a boolean column (`nil` becomes `true`) and returns
  `self`. Both raise `UnknownAttributeError` for unknown columns.
- `upsert(attrs)` is a single-row `INSERT ... ON CONFLICT(primary_key) DO
  UPDATE` (or `ON DUPLICATE KEY UPDATE` on MySQL) that skips validations
  and callbacks and maintains timestamps. `upsert_all`, `insert_all` and
  `insert_all!` are bulk methods; see [Databases](databases.md).
- `update_all`, `delete_all` and `touch_all` operate on a whole relation
  without loading records. `delete_all` does not run `destroy` callbacks
  or `dependent:` cleanup; use `destroy`/`destroy!` on records when
  dependent cleanup or destroy callbacks are needed.
- `destroy` runs `before_destroy`/`around_destroy`/`after_destroy` and
  `after_commit`, and applies `dependent:` cleanup; it skips validations.
  `destroy!` returns `self` or raises `RecordNotDestroyed` when `destroy`
  returns false (new record, already destroyed, halted callback).
- `Model.copy_from` converts values and encrypts `encrypts` columns but
  runs no validations or callbacks; bulk `Record.copy_from` writes raw
  rows and is even lower level.
