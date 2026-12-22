# Validations

Validations run before a save and collect messages on `record.errors`.
Declare them with `validates` for the built-in checks or `validate` for
methods and blocks. This guide covers the available validators, contexts,
conditional checks, the errors API and message localization.

## Built-in validators

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column email : String
  column account_id : Int64
  column username : String
  column age : Int32
  column role : String, default: "member"
  column password_digest : String

  validates :email, presence: true, format: /\A[^@\s]+@[^@\s]+\z/,
    uniqueness: {scope: :account_id, case_sensitive: false}
  validates :username, min_length: 3, max_length: 30
  validates :age, numericality: {only_integer: true,
    greater_than_or_equal_to: 0, less_than: 130}, allow_nil: true
  validates :role, inclusion: {in: ["member", "admin"]}
  validates :email, length: {maximum: 255}, on: :create
end
```

`validates` accepts one attribute and these options:

| Option | Meaning |
|---|---|
| `presence: true` | Reject nil and empty/whitespace-only strings with `"can't be blank"` |
| `min_length:` / `max_length:` | Minimum/maximum `to_s` length in characters |
| `length: {minimum:, maximum:, in:/within:, allow_nil:, allow_blank:}` | Length bounds; `in:`/`within:` takes a Range |
| `format: /regex/` | Non-nil values must match the regular expression |
| `uniqueness: true \| :scope \| [:scopes] \| {scope:, case_sensitive: false}` | No other row with the same value (and scope values) |
| `inclusion: {in: array_or_range}` or `inclusion: array_or_range` | Non-nil value must be included |
| `numericality: true \| {only_integer:, greater_than:, greater_than_or_equal_to:, less_than:, less_than_or_equal_to:, equal_to:}` | Numeric bounds and optional integer check |
| `allow_nil: true` | Skip the check for nil values (see notes below) |
| `allow_blank: true` | Skip the check for blank values (`nil`, `false`, empty/whitespace strings, empty arrays/hashes) |
| `on: :create` / `on: :update` | Run only in that validation context |
| `if:` / `unless:` | Symbol naming a predicate method or a Proc (`-> { ... }` or `->(record) { ... }`) |

Notes on the built-in checks:

- `presence` rejects nil and whitespace-only strings. `false`, zero and
  empty arrays/hashes are not blank for `presence`.
- Length checks use `to_s.size` and skip nil values naturally. They do not
  convert a non-string value to a more natural measure; string columns are
  the intended use.
- `format` skips nil values; `allow_blank: true` also skips blank strings.
  `validates :name, format: /.../` alone does not require the value to be
  present.
- `uniqueness` skips nil values and, with `allow_blank: true`, blank
  strings. `case_sensitive: false` compares case-insensitively (SQLite uses
  `COLLATE NOCASE`; PostgreSQL and MySQL use `LOWER(...)`). `scope:` takes
  a Symbol or an Array of Symbols; a nil scope value matches `IS NULL`.
  The record being updated is excluded from its own check. A uniqueness
  validation is a query and can race under concurrency; add a unique
  database index as well (see [Migrations](migrations.md)).
- `inclusion` rejects nil unless `allow_nil: true` or `allow_blank: true`;
  the set can be an Array, Tuple or Range given directly or as `{in: ...}`.
- `numericality` parses the value with `to_s.to_f64?`. A nil value fails
  with `"is not a number"` unless `allow_nil: true` or `allow_blank: true`.
  `only_integer: true` requires the string form to match `\A[+-]?\d+\z`
  (so a float column holding `3.0` fails); comparison messages include the
  bound (`"must be greater than 0"`, ...).
- Top-level `allow_nil:` and `allow_blank:` apply to the checks that
  support skipping. Per-option `allow_nil:`/`allow_blank:` inside
  `length:`, `inclusion:` and `numericality:` also work; `presence` never
  skips nil, and `uniqueness` only uses `allow_blank:`.
- `on:` accepts only `:create` and `:update`; any other value raises at
  compile time. Without `on:`, the check runs in every context.

There are no built-in `confirmation`, `acceptance`, `comparison`,
`exclusion` or `absence` options on `validates`. Use `validate` below for
custom checks. `has_secure_password` adds `password` and
`password_confirmation` virtual attributes and validates their match and
length; `model_enum` adds an inclusion validation for its attribute.

## Custom validations

`validate` calls a method or runs a block. Report errors with
`errors.add(attr, message)`. Methods and blocks accept optional `on:`,
`if:` and `unless:`:

```crystal
class Coupon < ApplicationRecord
  column id : Int64, primary: true
  column code : String
  column kind : String

  validate :code_prefix, on: :create
  validate :code_not_reserved, if: ->(coupon : Coupon) { coupon.kind == "promo" }
  validate do |coupon|
    coupon.errors.add("code", "must not contain spaces") if coupon.code.try(&.includes?(" "))
  end

  def code_prefix
    errors.add("code", "must start with g") unless code.try(&.starts_with?("g"))
  end

  def code_not_reserved
    errors.add("code", "is reserved") if code == "reserved"
  end
end
```

`validate :a, :b` runs each named method; a block can take zero args or
one `|record|` argument. A method must take no arguments and call
`errors.add` itself. `if:`/`unless:` take a Symbol method name or a Proc
with zero or one argument.

## Contexts and when validation runs

`record.valid?` clears `errors`, runs validation callbacks
(`before_validation`, with `on: :create`/`:update` variants), runs all
validations and association validations, and returns `true` when the
errors collection is empty. The context defaults to `:create` for a new
record and `:update` for a persisted record; pass one explicitly with
`valid?(:create)` or `valid?(:update)` to run that context's validations
against the current record.

`save` and `save!` call `valid?` with the default context. `save` returns
`false` on validation failure; `save!` raises
`Saci::Record::RecordInvalid` whose `record_errors` is the errors object
and whose message is `"Validation failed: <full messages>"`. A callback
that halts validation makes `valid?` return false with
`record.halted?` true; `save!` then raises `RecordNotSaved` instead of
`RecordInvalid` (see [Callbacks](callbacks.md)).

Validations do not run on `update_columns`, `update_column`, `update_all`,
`upsert`, `insert_all`, `copy_from` or `delete_all`. `update_attribute`,
`increment!`, `decrement!` and `toggle!` skip validations but run the
normal save callbacks and timestamp maintenance.

## Errors API

`record.errors` is a `Saci::Record::Errors` object:

```crystal
user = User.new(email: "bad", age: -1)
user.valid?                          # => false
user.errors.empty?                   # => false
user.errors["email"]                 # => ["is invalid"]
user.errors[:age]                    # => ["must be greater than or equal to 0"]
user.errors.messages                 # Hash(String, Array(String))
user.errors.full_messages            # ["Email is invalid", "Age must be greater than or equal to 0"]
user.errors.to_s                     # joined full messages
```

- `errors.add(attr, message)` appends a message string under `attr`
  (converted to String). There is no option-hash form.
- `errors[attr]` returns the messages for that attribute or an empty
  array; string and symbol keys are accepted.
- `errors.messages` exposes the underlying `Hash(String, Array(String))`;
  `errors.empty?` reports whether every list is empty; `errors.clear`
  empties the collection. `valid?` clears errors at the start of each run.
- `errors.full_messages` humanizes each attribute name (`user_name` →
  `User Name`) and prefixes each message with `"#{attribute} #{message}"`.
  `errors.to_s` joins full messages with `", "`.
- `RecordInvalid` is raised by `save!`/`create!`/`update!` and nested
  autosave failures use `RecordNotSaved`; the errors object remains
  available on the record.
- Association validations (autosave and nested attributes) add
  `"is invalid"` under the association name. `acts_as_tenant` adds tenant
  validation errors; see [Multi-tenancy](multi-tenancy.md).

## Messages and localization

Validation messages are fixed English strings (`"can't be blank"`,
`"is invalid"`, `"has already been taken"`, `"is not included in the
list"`, `"is not a number"`, length and numericality messages as shown
above). `Saci::Record::Errors` does not consult `Saci::I18n`; there is no
translation key lookup for built-in messages.

If your application needs localized errors, translate at the boundary:
add translated messages yourself in a custom `validate` method through
`Saci::I18n.t`, or map `errors.messages` into localized text in the view
or serializer. Custom messages are plain strings, so you control their
language entirely:

```crystal
class Invoice < ApplicationRecord
  validate do |invoice|
    if invoice.amount.try(&.< 0)
      invoice.errors.add("amount", Saci::I18n.t("errors.amount_negative", default: "must not be negative"))
    end
  end
end
```

`Saci::I18n` locale handling and files are described in the configuration
reference (`../reference/configuration.md`). Note that `Saci::I18n.t`
returns its `default:` when a translation key is missing; add your own
keys under `config/locales/` in the app.

## Adapter differences

| Check | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| `uniqueness` with `case_sensitive: false` | `= ? COLLATE NOCASE` | `LOWER(column) = LOWER(?)` | `LOWER(column) = LOWER(?)` |
| `uniqueness` with `case_sensitive: true` (default) | Same SQL | Same SQL | Same SQL |
| All other validators and the errors API | Same behavior | Same behavior | Same behavior |
