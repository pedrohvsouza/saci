# Models

`Saci::Record::Base` maps a Crystal class to a database table. You declare
each stored attribute with `column`, and the framework generates typed
readers and writers, dirty tracking, JSON output, query helpers and
persistence. This guide covers defining models, their column types and
defaults, serialization, single-table inheritance, read-only models,
encryption, blind indexes and signed IDs.

## Defining a model

Generated apps define an empty base class and subclass it for every model
(see [First app](../getting-started/first-app.md)):

```crystal
class ApplicationRecord < Saci::Record::Base
end

class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column views : Int32, default: 0
  timestamps
end
```

The table name is inferred from the class name: the class is demodulized,
underscored and pluralized (`BlogPost` becomes `blog_posts`). Override it
with `table "posts"` or its alias `table_name "curated.posts"`. A dotted
name is a PostgreSQL schema-qualified table; each part is quoted on its
own.

`column` takes a non-nilable Crystal type; every attribute is nilable
(`title` is `String?`, and the generated setter accepts `String?`). The
types `Date` (stored as `TIME`), `Decimal`/`Saci::Record::Decimal`/`BigDecimal`
(exact `BigDecimal`), `JSON` (stored as `String`, with a parsed view),
`UUID`, `Array(String)`, `Array(Int32)`, `Array(Int64)`, `Array(Float64)`
and `Hash(String, String)` are built in, along with the scalar types in
the table below. A type that is neither built in nor covered by a
registered converter fails to compile with a message naming the column.

`timestamps` adds `created_at : Time` and `updated_at : Time` and asks the
model to maintain them. On create, only nil timestamps are filled (explicit
`created_at`/`updated_at` values are kept); on update, `updated_at` is
bumped unless you assigned it during that save. `column t, default:`
applies a default when the record is instantiated. A column omitted from
an `INSERT` (because it is nil) uses the database default instead; the
database default is not copied back into memory until you call `reload`.

An unknown attribute in mass assignment raises
`Saci::Record::UnknownAttributeError`. A primary key is declared with
`primary: true`:

```crystal
class Account < ApplicationRecord
  column id : UUID, primary: true
  column name : String
end
```

A `UUID` primary key left nil is generated on insert: by the PostgreSQL
column default (`gen_random_uuid()`) and by `UUID.v4` in the application on
SQLite and MySQL. String representations of UUIDs are parsed by column
readers, writers and query conditions; an unparseable string on a `find`
does not match and raises `RecordNotFound`.

## Column types and storage

| Model type | PostgreSQL | SQLite | MySQL | Notes |
|---|---|---|---|---|
| `Int16` | `smallint` | `INTEGER` | `SMALLINT` | |
| `Int32` | `INTEGER` | `INTEGER` | `INTEGER` | |
| `Int64` | `BIGINT` | `INTEGER` | `BIGINT` | |
| `Float32` | `real` | `REAL` | `FLOAT` | |
| `Float64` | `double precision` | `REAL` | `DOUBLE` | |
| `String` | `VARCHAR(255)` | `TEXT` | `VARCHAR(255)` | |
| `Bool` | `BOOLEAN` | `INTEGER` (`0`/`1`) | `BOOLEAN` | |
| `Time` | `TIMESTAMP` | `TEXT` (RFC3339) | `DATETIME` | |
| `Bytes` | `BYTEA` | `BLOB` | `BLOB` | |
| `UUID` | `UUID` | `TEXT` canonical lowercase | `CHAR(36)` | |
| `Decimal` | `NUMERIC(38,18)` | `TEXT_DECIMAL` | `DECIMAL(38,18)` | exact, never Float64 |
| `Date` | `DATE` | `TEXT` | `DATE` | reader returns `Time?` |
| `JSON` | `JSONB` | `TEXT` | `TEXT` | `meta_json` helpers |
| `Array(String)` | `TEXT[]` | `TEXT` JSON | `TEXT` JSON | |
| `Array(Int32/Int64/Float64)` | native array | `TEXT` JSON | `TEXT` JSON | |
| `Hash(String, String)` | `HSTORE` | `TEXT` JSON | `TEXT` JSON | `enable_extension :hstore` on PostgreSQL |

- `Decimal` values are `BigDecimal`; setter overloads accept `Int` and
  `Float` (converted through their decimal text) and decimal arithmetic
  stays exact. Native database decimals read back as `BigDecimal` too.
- `Date` columns are declared with `Date` but read and write as `Time`;
  use `.date` on a `Time` value when you need the calendar date.
- `JSON` columns are `String?`; `<column>_json` parses the stored text into
  `JSON::Any?` (nil for nil or blank text, raising
  `JSON::ParseException` for corrupt content) and `<column>_json=` accepts
  a `JSON::Any` and stores `to_json`.
- Arrays and hashes are assigned as whole values. In-place mutation is
  not detected by dirty tracking, so assign a new array or hash to mark
  the column changed. On PostgreSQL `hstore` NULL values are dropped when
  read.
- `Bool` values bind natively on PostgreSQL and MySQL and as `0`/`1` on
  SQLite; `Time` binds natively on PostgreSQL and MySQL and as RFC3339 text
  on SQLite.
- Schema details for each logical type live in [Migrations](migrations.md).

## Mass assignment and attributes

`new`, `create`, `assign`, `update` and `update!` accept a `NamedTuple` or
keyword arguments:

```crystal
post = Post.new(title: "Hello", views: 3)
post.assign({title: "Welcome"})
post.title = "Hi"
post.read_attribute("title")   # => "Hi"
post["title"]                  # same as read_attribute
post.to_param                  # primary key as a String ("" when nil)
```

`assign` sets each declared column through its setter; an unknown key
raises `UnknownAttributeError`. There is no `[]=` or `write_attribute`;
use the generated setter (`post.title = "x"`) or `assign`. Raw SQL
`select` expressions are readable through `read_attribute`/`[]` as extra
attributes, while declared columns take precedence when names collide.

Persistence methods are available on every instance:

```crystal
post = Post.create!(title: "Hello")     # insert; raises on invalid record
post.update(title: "Hello again")       # assign + save, returns Bool
post.update!(views: 10)                 # assign + save!, returns self
post.reload                             # re-read columns, clears dirty state and association cache
post.update_columns(views: 11)          # direct SQL, skips validations/callbacks
post.touch                              # bump updated_at, skips validations/callbacks
post.increment!(:views, 2)              # adjust numeric column and save
post.toggle!(:pinned)                   # flip boolean column and save
post.destroy                            # run destroy callbacks; returns Bool
post.destroy!                           # raises RecordNotDestroyed on failure
```

`save` returns `false` when validation fails or a callback halts;
`save!` raises `RecordInvalid` for validation errors or `RecordNotSaved`
when a callback halted the write. `create` returns the unsaved record when
validation fails; `create!` raises. See [Validations](validations.md) and
[Callbacks](callbacks.md) for when each callback runs and which write
methods skip it.

A column named `lock_version` enables optimistic locking automatically. A
new record starts at version `0`; each update writes `lock_version + 1`
with a `WHERE lock_version = ?` check and raises
`Saci::Record::StaleObjectError` when no row matches.

## Dirty tracking

Every write through a column setter or `assign` records the old and new
values until the next successful save, validation failure, or `reload`.
Methods available on every model:

| Method | Result |
|---|---|
| `changed?` | `true` when any attribute has unsaved changes |
| `changed` | names of changed attributes |
| `changed_attributes` | old value for each changed attribute |
| `changes` / `changes_to_save` | `{name => [old, new]}`; snapshots are copies |
| `has_changes_to_save?` | alias of `changed?` |
| `previous_changes` / `saved_changes` | changes persisted by the last save |
| `saved_changes?` | `true` when `previous_changes` is not empty |
| `attribute_was(name)` / `attribute_previously_was(name)` | old value before the current / previous save |
| `attribute_before_last_save(name)` | alias of `attribute_previously_was` |
| `previously_new_record?` | `true` after a create until reload or the next save |
| `previously_persisted?` | `true` after an update and still persisted |

Every column also gets generated helpers: `<attr>_changed?`,
`<attr>_change`, `<attr>_was`, `<attr>_previously_was`,
`saved_change_to_<attr>`, `saved_change_to_<attr>?` and
`will_save_change_to_<attr>?`. For a custom column type, `_was` and
`_previously_was` cast the stored value with the converter, while
`_change`, `changes` and `previous_changes` contain the stored database
representation (for example `Int64` cents for a `Money` value object).

```crystal
post = Post.create!(title: "Hi")
post.title = "Hello"
post.changed?                    # => true
post.changes                     # => {"title" => ["Hi", "Hello"]}
post.title_was                   # => "Hi"
post.save!
post.saved_change_to_title       # => ["Hi", "Hello"]
post.changed?                    # => false
```

Dirty maps are cleared by `reload`, failed validations leave the dirty map
and `previous_changes` untouched, and assigning a value equal to the
current value removes that attribute from `changes`. A successful save
also records database-generated values (the new primary key and
timestamps) in `previous_changes`. After a save, `previous_changes` stays
until the next save or `reload`.

## Serialization

Every model defines `as_json`, `to_json` and `to_json(JSON::Builder)`.
They serialize declared model columns only, in declaration order:

```crystal
post = Post.create!(title: "Hello", views: 2)
post.as_json                      # Hash(String, JSON::Any)
post.as_json(only: ["title"])     # Hash with only the listed columns
post.as_json(except: ["views"])   # Hash without the listed columns
post.to_json                      # JSON object string
```

`only:` and `except:` accept `String` or `Symbol` names. `methods:` is
accepted for Rails source compatibility but ignored; computed fields
belong in a serializer or your own `as_json`. Extra columns loaded with a
raw `select` are not serialized. Values map as follows: `Nil` to JSON
null, `Bool`/numbers directly, `Time` to RFC3339 strings, `Bytes` to a
hex string, `UUID` and `BigDecimal` to strings, arrays to JSON arrays and
`Hash(String, String)` to a JSON object. A custom column type uses its
converter's `as_json(value)` (default `to_s`); when a serializer exposes a
custom value directly, the value's own `to_json(JSON::Builder)` is used
if defined. See `Saci::Serializer` for shaped API output.

## Enums

Crystal reserves the `enum` keyword, so model enums use `model_enum`:

```crystal
class Post < ApplicationRecord
  column id : Int64, primary: true
  column status : Int32, default: 0
  model_enum status: {draft: 0, live: 1}
end
```

`model_enum` takes exactly one attribute and a non-empty mapping of labels
to stored values. For each label it generates a predicate (`draft?`), a
bang setter that assigns and calls `save!` (`live!`, returning `self`), and
a class scope (`Post.live`) equivalent to `where(status: 1)`. It also adds
`<attr>_value` returning the raw stored value, a class method with the
pluralized attribute name (`Post.statuses` returns
`{"draft" => 0, "live" => 1}`), and an inclusion validation that rejects
non-nil values outside the mapping. Nil is allowed.

Hash conditions translate labels to stored values for `where`, `not`,
`find_by`, `find_by!`, `exists?`, `rewhere`, `find_or_create_by` and
related finders. Symbols must name a label; strings may name a label or a
stored value (for string-backed enums labels win); integers and other raw
values pass through unchanged. An unknown label raises `ArgumentError`
with the valid labels in the message:

```crystal
Post.where(status: :live).count
Post.where(status: ["draft", :live]).count
Post.all.not(status: :draft).count
Post.where(status: :archived)   # raises ArgumentError
```

String-backed enums work the same way: `model_enum kind: {widget: "W",
gadget: "G"}`. Enums are enforced by validation in the model; use a
database `t.enum` column when you also want a database constraint. On
SQLite `t.enum` renders `TEXT` without a check constraint, so the model
validation or an explicit `t.check_constraint` is what enforces the set.

## Single-table inheritance

A model whose table declares the inheritance column (default `type`,
configurable with `inheritance_column :kind`) is a single-table
inheritance base. Subclasses share its table, stamp their own class name
into that column and only see their own rows:

```crystal
class Vehicle < ApplicationRecord
  column id : Int64, primary: true
  column type : String
  column name : String
end

class Car < Vehicle
end

class SportsCar < Car
end

class Truck < Vehicle
  column payload : Int32
end

Car.create!(name: "Fusca")       # type = "Car"
Vehicle.create!(name: "Cart")    # type stays nil
Vehicle.all.to_a                 # instances of Vehicle, Car, SportsCar or Truck
Car.count                        # WHERE type IN ('Car', 'SportsCar')
Car.sti_names                    # => ["Car", "SportsCar"]
```

The base class sees every row and loads each row as the class named by the
inheritance column; a row naming a class that is not a loaded subclass
raises `Saci::Record::SubclassNotFound`. Queries on a subclass add an
inheritance-column condition containing its name and all loaded
descendant names. `unscoped` and `unscoped { }` skip default scopes, not
the STI filter. Subclasses may declare additional columns (as `Truck`
does above); those columns still live in the shared table. A subclass
with no `type` value on a new record gets its class name assigned during
`new`.

`inheritance_column :kind` switches the column; `inheritance_column nil`
turns STI off for that model and its subclasses, so they use their own
tables. `sti_name` returns the stored class name (`self.name` by default)
and `sti_names` returns the class name followed by loaded subclasses.

## Read-only models

Declare `read_only` on a model backed by a view or materialized view:

```crystal
class SectorIndicator < ApplicationRecord
  table "sector_indicators"
  read_only
  column sector_id : Int64, primary: true
  column enrolled : Int64
end
```

`save`, `update`, `update_attribute`, `update_columns`, `update_column`,
`touch`, `increment!`, `decrement!`, `toggle!`, `destroy` and `destroy!`
raise `Saci::Record::ReadOnlyRecord` on a read-only record. Queries,
`find_by_sql` and `reload` work normally.
`Model.readonly` marks records loaded by that query, and
`record.readonly!` marks one record; `record.readonly?` reports the state.
Bulk relation writes (`update_all`, `delete_all`) are query operations and
are not blocked by `read_only`. Materialized views are covered in
[Migrations](migrations.md).

## Value objects and custom column types

A Crystal `struct` or `record` can be a column type by subclassing
`Saci::Record::Type(T)` and registering the converter once at boot:

```crystal
record Money, cents : Int64 do
  def to_s(io : IO) : Nil
    io << cents
  end
end

class MoneyType < Saci::Record::Type(Money)
  def db_type(adapter : Saci::Record::Adapter) : String
    adapter == :postgres ? "BIGINT" : "INTEGER"
  end

  def to_db(value : Money, adapter : Saci::Record::Adapter) : Saci::Record::Value
    value.cents
  end

  def from_db(raw : Saci::Record::Value) : Money?
    Saci::Record.to_i64(raw).try { |cents| Money.new(cents) }
  end

  def as_json(value : Money) : JSON::Any
    JSON::Any.new(value.cents)
  end
end

Saci::Record.register_type(Money, MoneyType.new, migration_type: :money_cents)

class Product < ApplicationRecord
  column id : Int64, primary: true
  column price : Money
end

Product.where(price: Money.new(1999)).count
```

`Type(T)` requires:

- `db_type(adapter)` returning the SQL type name. Passing `migration_type:`
  to `register_type` also makes that logical type usable in migrations
  (`t.column :price, :money_cents`); built-in logical names are rejected
  with `ArgumentError`.
- `to_db(value, adapter)` returning a built-in `Saci::Record::Value` (the
  converter must not return another custom value).
- `from_db(raw)` returning `T?`; it receives stored values and user input
  (form strings, fixture values) alike and returns nil when conversion is
  impossible.

Override `read(rs, adapter)` to decode a driver-specific object, and
`as_json(value)` to control JSON output (the default is `to_s`). The
converter is used by conditions, dirty tracking, bulk inserts, fixtures,
`copy_from` and JSON. A `column` whose type has no `Type(T)` converter for
`T` or one of its ancestors fails to compile; a converter that exists but
was never registered raises `ArgumentError` on first use. Lookup at
runtime is by the declared type's exact class name, so declare the column
with the type whose converter is registered (or register a converter for
each concrete subclass); a converter registered only for an abstract base
class does not resolve a subclass column at runtime. Model
`as_json`/`to_json` use the converter; a serializer that exposes a
custom value directly needs the value type to define
`to_json(JSON::Builder)`. `Saci::Vector` and the PostGIS geometry types in
[Geo](geo.md) use the same registry.

## Encrypted attributes

`encrypts` stores `String` columns as AES-256-GCM envelopes
(`base64(iv)--base64(ciphertext)--base64(tag)`) and decrypts them on load;
attributes hold plaintext in memory:

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column email : String
  column ssn : String
  encrypts :ssn
  encrypts :email, deterministic: true, downcase: true
end

User.create!(email: "Ana@Example.com", ssn: "123-45-6789")
User.find_by(email: "ana@example.com")   # matches; downcase applied on write and query
User.find_by(ssn: "123-45-6789")         # nil: non-deterministic ciphertext cannot be queried
```

- Non-deterministic columns use a fresh IV for every write, so equal
  plaintexts produce different ciphertexts and cannot be matched by
  `where`/`find_by`.
- `deterministic: true` derives the IV from the value, so equal values
  encrypt identically and hash conditions and uniqueness validations work.
  It reveals which rows share a value; use it only when lookup is needed.
- `downcase: true` lowercases the value before encryption, including values
  used in deterministic queries.
- nil stays NULL. Only `String` columns can be encrypted; other values
  raise `ArgumentError` on write. The stored ciphertext needs room for
  about 4/3 of the plaintext value plus 48 bytes.
- Keys come from `Saci::Record::Encryption.primary_key=` and
  `.deterministic_key=`, then credentials `record_encryption.primary_key`
  and `record_encryption.deterministic_key`, then `secret_key_base`. Each
  is stretched to a 32-byte AES key with HMAC-SHA256. Dedicated keys are
  preferred: rotating `secret_key_base` makes existing ciphertexts
  unreadable unless the old secret is listed in
  `Encryption.previous_keys`.
- `previous_keys` holds old key material still accepted for decryption. New
  writes use current keys, and the next save re-encrypts columns that were
  decrypted with an old key (even if their plaintext did not change).
  `Encryption.support_unencrypted_data = true` returns non-envelope stored
  values unchanged so a column can be switched to `encrypts` before rows
  are re-saved; it is off by default.
- A tampered value, an envelope from an unknown key, or plaintext in a
  column without `support_unencrypted_data` raises
  `Saci::Record::Encryption::DecryptionError` on load.
- Partial updates skip untouched encrypted columns, keeping their
  ciphertext. `update_columns` and `Model.copy_from` encrypt values;
  `pluck` decrypts an encrypted column. `insert_all`, `upsert_all`,
  `update_all` and raw SQL bypass encryption. Call
  `Saci::Record::Encryption.reset_keys!` after changing keys.

## Blind indexes

`blind_index` keeps only an HMAC of a value in a separate `_bidx` column
while keeping the clear value in memory. Hash conditions and `find_by`
query the index:

```crystal
class Citizen < ApplicationRecord
  column id : Int64, primary: true
  column name : String

  blind_index :national_id, key: :national_id_index,
    normalize: ->(value : String) { value.gsub(/\D/, "") }
end

citizen = Citizen.create!(national_id: "123.456.789-09")
citizen.national_id_bidx                 # => "v1:…"
citizen.national_id                      # => "123.456.789-09" while in memory
Citizen.find_by(national_id: "12345678909")  # matches through the index
Citizen.find(citizen.id).national_id     # => nil; the clear value is never stored
```

Options:

| Option | Default | Meaning |
|---|---|---|
| `key:` | required | Name of the HMAC key in `hmac_keys.<name>` or `Saci::Crypto.register_hmac_key` |
| `normalize:` | nil | Proc applied before hashing, on writes and lookups; a value normalizing to empty stores NULL |
| `column:` | `<attr>_bidx` | Digest column name; declared automatically unless the model already has it |
| `unique:` | `false` | Adds a uniqueness validation over every key version |
| `scope:` | nil | Symbol or Array of Symbols that must also match in the uniqueness check |
| `allow_nil:` | nil | With `unique: true`, `false` includes nil/empty values in the uniqueness check |
| `on:` | nil | Restrict the uniqueness validation to `:create` or `:update` |

The macro defines the clear attribute reader/writer and the digest column
(`String`, declared as a column unless the model already declares it). Use
`normalize:` so formatting differences collapse to the same digest. The
clear attribute is not written to the database; after a reload it is nil
until assigned again. The digest column is stored with a key version
prefix (`v1:`, `v2:`). Keys come from credentials `hmac_keys.<name>`
(single string for version 1 or a map of `v1`/`v2` entries) or
`Saci::Crypto.register_hmac_key(name, material, version: 1)`; a missing
key raises `Saci::Crypto::MissingKey`. Key rotation keeps lookups matching
every known version, and assigning the value again rewrites it with the
current version.

Hash conditions (`where`, `not`, `find_by`, `find_by!`, `exists?`,
`find_or_create_by`) translate the clear value through the index. `nil`
and values that normalize to empty compare against `IS NULL`; arrays
produce an `IN` over all candidate digests; `Range` conditions raise
`ArgumentError`; other value types also raise. Raw SQL, `update_all` and
`insert_all` bypass the index. The uniqueness validation with
`unique: true` searches all key versions, ignores the record itself on
update, skips nil/empty normalized values unless `allow_nil: false`, and
respects `scope:` (nil scope values match `IS NULL`).

In migrations, `t.blind_index :national_id` adds `national_id_bidx` as a
string column with a unique index; pass `unique: false` to allow repeats
or `column:` to choose the column name. `add_blind_index :citizens,
:national_id` adds the same column and index to an existing table.

## Signed IDs

`signed_id` creates a tamper-proof token carrying a record's primary key,
class name, optional purpose and optional expiry, signed with the app's
`secret_key_base` through `Saci::Secrets.sign`:

```crystal
sid = user.signed_id(purpose: "login", expires_in: 15.minutes)
User.find_signed(sid, purpose: "login")   # => user or nil
```

`find_signed` returns nil for a bad signature, tampering, expiry, wrong
purpose, a token minted for another model, an unparseable id or a missing
row; it never raises for those cases. A token without a purpose only
verifies with no `purpose:` argument, and vice versa. Calling `signed_id`
on an unpersisted record (nil primary key) raises
`Saci::Record::RecordNotSaved`. The primary key is restored to its column
type when the token is verified. For random API tokens backed by a
`String` column, `has_secure_token :api_token` generates a 32-character
URL-safe token when blank on create, validates uniqueness and generates
`regenerate_api_token!`; `has_secure_password` stores a bcrypt digest in
`password_digest` and adds `password`, `password_confirmation`,
`authenticate` and password validations.
