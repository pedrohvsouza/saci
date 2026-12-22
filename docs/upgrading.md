# Upgrading from Saci 0.13 to 0.14

Saci 0.14 makes the opt-in features explicit requires and changes a few
value/API shapes. `saci upgrade` applies the mechanical feature-require edits
and points out the remaining code that needs a human decision; the sections
below are the complete reference for those changes.

```console
saci upgrade --dry-run   # review diffs + manual items, change nothing
saci upgrade             # add missing requires, print manual items
```

## Explicit feature requires

In 0.13, `require "saci"` loaded every subsystem. In 0.14, jobs, storage,
mailbox, recurring jobs and OTP are opt-in: load the feature (or use
`require "saci/all"` to load all of them at once) next to `require "saci"`.

| Feature | Require | Used by, among others |
| --- | --- | --- |
| Jobs | `require "saci/job"` | `Saci::Job`, `Saci::Job::Base`, `perform_later`, `perform_now`, `deliver_later`, `Saci::Job.queue_adapter` |
| Storage | `require "saci/storage"` | `Saci::Storage`, `has_one_attached`, `has_many_attached`, `render_attachments`, `Saci::RichText.attachment_tag` |
| Mailbox | `require "saci/mailbox"` | `Saci::Mailbox`, `Saci::Mailbox::Base`, `Saci::Mailbox.mount` |
| Recurring | `require "saci/recurring"` | `Saci::Recurring.every` / `.cron` / `.daily` / `.configure` |
| OTP | `require "saci/otp"` | `Saci::OTP`, `Saci::TOTP`, `has_two_factor` |

Before (0.13):

```crystal
# src/app.cr
require "saci"

require "./models/**"
require "./jobs/**"
```

After (0.14):

```crystal
# src/app.cr
require "saci"
require "saci/job"
require "saci/storage"

require "./models/**"
require "./jobs/**"
```

Add the same requires to every file that boots the app on its own — the
entrypoint (`src/<app>.cr` or `src/app.cr`), `spec/spec_helper.cr`,
`db/migrate.cr` and any standalone script such as `script/doctor.cr` — when
it loads code using the feature. One line covers all features:

```crystal
require "saci/all"
```

`require "saci/mailbox"` and `require "saci/recurring"` load `saci/job`
themselves, but add `require "saci/job"` explicitly if the app also uses
jobs directly.

## Custom column types

`CustomValue` and `TypedValue` (and the built-in `VectorValue` / `GeoValue`
wrappers) were removed from `Saci::Record::Value`. Values of custom column
types registered with `Saci::Record.register_type` — as well as
`Saci::Vector` and `Saci::Geo::*` columns — now travel through the record in
their **database form**.

This changes the generic attribute helpers:

| API | 0.13 | 0.14 |
| --- | --- | --- |
| typed getter `product.price` | `Money` | `Money` (unchanged) |
| `product.price_was` / `price_previously_was` | `Money?` | `Money?` (unchanged) |
| `product.read_attribute("price")` / `product["price"]` | `TypedValue(Money)` | database form, e.g. `1200_i64` |
| `product.changes["price"]` / `saved_changes["price"]` | `[TypedValue(Money), ...]` | `[1200_i64, 2500_i64]` |
| `product.attribute_was("price")` | `TypedValue(Money)` | database form |
| `product.price_change` / `saved_change_to_price` | `[TypedValue(Money), ...]` | database form |
| `Product.pluck(:price)` | `[TypedValue(Money), ...]` | database form |

Before (0.13):

```crystal
product.read_attribute("price") # => TypedValue(Money)
product.changes["price"]        # => [TypedValue(Money), TypedValue(Money)]
Product.pluck(:price)           # => [TypedValue(Money), ...]
```

After (0.14):

```crystal
product.price                   # => Money (typed getter, unchanged)
product.price_was               # => Money (typed, unchanged)
product.read_attribute("price") # => 1200_i64 (database form)
product.changes["price"]        # => [1200_i64, 2500_i64] of Saci::Record::Value
Product.pluck(:price)           # => [1200_i64, ...] of Saci::Record::Value

# Rebuild a typed value when you need one from a generic value:
Saci::Record.cast_custom(Money, product.read_attribute("price")) # => Money?
```

### Type converter hooks

`Saci::Record::Type(T)` subclasses that implement the normal converter API
(`db_type`, `to_db`, `from_db`, and optionally `read` / `as_json`) need no
changes. Remove overrides of `read_value` and `cast_value` that wrapped
values in a `CustomValue`; the base class now implements them in terms of
the database form:

- `read_value(rs, adapter)` calls `read(rs, adapter)` and encodes it with
  `to_db(value, adapter)`;
- `cast_value(raw, adapter = :sqlite)` decodes with `from_db(raw)` and
  encodes with `to_db(value, adapter)`.

Before (0.13):

```crystal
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

  def read_value(rs : DB::ResultSet, adapter : Saci::Record::Adapter) : Saci::Record::Value
    Saci::Record.wrap_custom(read(rs, adapter), self)
  end

  def cast_value(raw : Saci::Record::Value) : Saci::Record::Value
    value = raw.is_a?(Saci::Record::TypedValue(Money)) ? raw.value : from_db(raw)
    Saci::Record.wrap_custom(value, self)
  end
end
```

After (0.14):

```crystal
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
  # read_value / cast_value are inherited; do not override them to wrap values.
end
```

Custom converters that subclass `TypeBase` directly instead of `Type(T)`
must implement the new hooks:

| Hook | Purpose |
| --- | --- |
| `to_db_value(value : Object, adapter : Adapter) : Value` | encode an in-memory value into its database form |
| `from_db_value(raw : Value)` | decode a database-form value into the Crystal type |
| `accepts?(value : Object) : Bool` | whether this converter handles the runtime value |
| `json_value(raw : Value) : JSON::Any` | JSON for a stored/form value (defaults to `from_db_value` + `json_for`) |
| `json_for(value : Object) : JSON::Any` | JSON for an in-memory value |
| `from_json_value(json : JSON::Any, adapter : Adapter = :sqlite) : Value` | rebuild a database-form value from JSON (audit restore) |
| `cast_value(raw : Value, adapter : Adapter = :sqlite) : Value` | decode then re-encode for the adapter |

`Saci::Record::CustomValue`, `TypedValue`, `wrap_custom` and
`custom_value?` no longer exist. `Saci::Record.cast_custom(klass, value)`,
`Saci::Record.encode_custom(klass, value, adapter)`,
`Saci::Record.to_value(value, adapter = :sqlite)` and
`Saci::Record.json_value_for(value)` operate on database forms. Serialization
(`as_json` / `to_json`) and audit snapshots still call the converter's
`as_json` through the column type, so JSON output for custom columns is
unchanged.

## Raw SQL numeric values

Raw SQL helpers now decode exact decimals (PostgreSQL `numeric` /
`PG::Numeric`) as `BigDecimal` instead of degrading them to `String`, so
money aggregates keep every digit. Untyped `select_value`, `select_rows`,
`select_all`, `select_values` and extra `find_by_sql` columns return
`BigDecimal`; `select_value(..., as:)` and `select_rows(..., as:)` with
`Float64`/`Float32` targets also accept `PG::Numeric` and `BigDecimal` and
convert lossily.

Before (0.13):

```crystal
total = Saci::Record.select_value("SELECT SUM(amount) FROM orders")
# => "1234.56" (String)

rows = Saci::Record.select_rows("SELECT SUM(amount) AS total FROM orders")
# => [["1234.56"]] of Array(Saci::Record::Value)
```

After (0.14):

```crystal
total = Saci::Record.select_value("SELECT SUM(amount) FROM orders")
# => BigDecimal("1234.56")

approx = Saci::Record.select_value("SELECT SUM(amount) FROM orders", as: Float64)
# => 1234.56

rows = Saci::Record.select_rows("SELECT SUM(amount) AS total FROM orders", as: {total: Float64})
# => [{total: 1234.56}]
```

Replace string operations on raw numeric results (`.as(String)`, `.as_s`,
`.strip`, `.split`, `.size`, …) with `as: Float64` / `as: BigDecimal`, or
cast in SQL (`CAST(SUM(amount) AS TEXT)` / `SUM(amount)::text`) when the
exact decimal text is required. `Saci::Record.select_value(sql, as: String)`
still delegates to the driver and does not convert a numeric result to text.

`saci upgrade` reads the SQL of each raw call and reports the columns it
knows are numeric (aggregates, casts, and columns declared `numeric` or
`decimal` in `db/`) when the code treats them as text. Calls whose SQL is
built elsewhere are listed in a `note:` line to check by hand.

## Strong ETags

Strong ETags (`stale?(..., strong: true)`, `fresh_when(..., strong: true)`,
`strong_etag`) now hash with SHA-256 instead of the 64-bit FNV-1a digest
used by weak ETags.

Before (0.13):

```crystal
stale?(@post, strong: true) # ETag: "<16 hex chars>"
Saci.etag_digest(fragment)        # FNV-1a, used for weak and strong tags
```

After (0.14):

```crystal
stale?(@post, strong: true) # ETag: "<64 hex chars>" (SHA-256)
Saci.strong_etag_digest(fragment) # SHA-256 hex (new helper)
Saci.etag_digest(fragment)        # weak ETag digest: still FNV-1a
Saci.etag_digest(fragment, strong: true) # same as strong_etag_digest

stale?(@post)                     # weak ETag: unchanged (W/"<16 hex chars>")
```

Clients holding a strong validator from 0.13 will revalidate once (304
comparisons still use weak matching for GET/HEAD); weak ETags are unchanged.
`saci upgrade` reports code and specs that still expect 16 hex digits.

## Value object structs

These were classes in 0.13 and are structs in 0.14:

- `Saci::Importmap::Pin`
- `Saci::Stimulus::ControllerEntry`
- `Saci::PermanentJar`, `Saci::SignedJar`, `Saci::EncryptedJar`

Before (0.13):

```crystal
pin = Saci::Importmap::Pin.new("application", to: "app.js")
copy = pin # same object reference
# jar instances were memoized per CookieJar
```

After (0.14):

```crystal
pin = Saci::Importmap::Pin.new("application", to: "app.js")
copy = pin            # value copy
pin == copy           # true for equal pins / controller entries
cookies.signed[:token] = "abc" # still writes through cookies; each
                               # `cookies.signed` call returns a struct
```

Do not subclass these types or rely on object identity (`object_id`,
reference mutation through an alias). Re-read a pin/entry from its manifest
if you need the latest values; cookie jar structs still read and write the
same underlying `CookieJar`.

## Router#find shared empty hash

`Router#find` (and `find_path`) now returns a single shared
`EMPTY_PATH_PARAMS` hash when a matched route has no dynamic parameters and
no defaults. Treat the returned params hash as read-only.

Before (0.13):

```crystal
route, params = router.find("GET", "/posts")
params["extra"] = "1" # fresh hash per call
```

After (0.14):

```crystal
route, params = router.find("GET", "/posts")
# params is EMPTY_PATH_PARAMS — mutating it changes every no-param route:
params["extra"] = "1" # do not do this
params = params.dup    # copy first if you need to add/remove keys
```

Routes with path parameters (or defaults) still return a fresh hash (defaults
are duplicated).

## CurrentAttributes registration

The internal `Saci::CurrentAttributes.register`, `register_capture`,
`reset_for` and `reset_everything!` methods were removed. Declared
attributes are stored directly on the running `Fiber`, and subclasses no
longer need manual registration.

Before (0.13):

```crystal
Saci::CurrentAttributes.register("Current") { Current.reset }
Saci::CurrentAttributes.register_capture { ... }
Saci::CurrentAttributes.reset_for("Current")
Saci::CurrentAttributes.reset_everything!
```

After (0.14):

```crystal
class Current < Saci::CurrentAttributes
  attribute account_id : Int64?
end

Current.account_id = 42
Current.account_id?     # => 42
Current.reset           # replaces CurrentAttributes.reset_for("Current")
Saci::CurrentAttributes.reset_all! # replaces reset_everything!
```

`attribute` declares the typed fiber-local getter/setter/reset helpers and
automatically participates in `CurrentAttributes.capture` and
`Saci.spawn`; the public `reset`, `reset_all!`, `capture`, `set` and
`Saci.spawn` APIs remain.

## Hybrid cookie serializer

The `:hybrid` cookie serializer was removed. It wrote JSON but also accepted
legacy raw (non-JSON) values written before cookie serialization existed.
Every cookie is now read and written as JSON only; a signed or encrypted
cookie that still holds a legacy raw value reads as `nil`, so users with
such a cookie get a fresh one (for a session or remember-me cookie, they log in
again).

Before (0.13):

```crystal
Saci::Cookies.serializer = :hybrid
cookies.signed(purpose: "remember", serializer: :hybrid)[:token]
```

After (0.14):

```crystal
Saci::Cookies.serializer = :json # the default, can be removed
cookies.signed(purpose: "remember")[:token]
```

Assigning `:hybrid` (or `"hybrid"`) now raises `ArgumentError`.

## eager_load keeps rows without a match

`eager_load` now joins with `LEFT OUTER JOIN`, like Rails. In 0.13 it used
`INNER JOIN`, so records without the association disappeared from the
result. Now every base row is kept: a missing `belongs_to` or `has_one`
reads as `nil` and a missing `has_many` as an empty collection, without a
query.

```crystal
Post.eager_load(:comments).to_a       # 0.13: only posts with comments
                                      # 0.14: every post
Comment.eager_load(:author).to_a      # 0.14 also keeps comments with a NULL or dangling author_id
```

Other differences you may notice:

- `where` on the joined table still filters, so code that relied on the
  inner join can say so explicitly:
  `Post.eager_load(:comments).where("comments.id IS NOT NULL")`, or use
  `joins(:comments).includes(:comments)`.
- `eager_load` with `has_many` and `limit`/`offset` limits base records,
  not joined rows, and `eager_load(...).count` counts distinct base
  records.
- `eager_load` of a `has_many :through` or a polymorphic `belongs_to` no
  longer raises: it loads the association with a separate query.
- `eager_load(comments: :author)` accepts nested associations.

`joins` is unchanged and still uses `INNER JOIN`.

## Record fixes in 0.14

- `Query#count` on a `distinct` relation now uses `COUNT(DISTINCT ...)`:
  the base primary key without `select`, or the selected columns with
  `select`. `associated(:has_many).count` and `select(...).distinct.count`
  now count distinct rows instead of all joined or matching rows.
- `Saci::Record.connection = db` detects PostgreSQL/MySQL from the handle
  instead of classifying it as SQLite, updates the primary adapter, and
  only applies SQLite tuning to SQLite handles.
- `has_and_belongs_to_many` `<<` on an unsaved owner raises
  `RecordNotSaved` instead of `ArgumentError`.
- A custom column converter registered for an ancestor type now resolves
  subclass columns at runtime instead of raising `ArgumentError`.
- `rename_index` inside `change` now auto-inverts on rollback (renaming
  new back to old) instead of replaying old to new.

## Logging defaults

Development query logs now print one line per statement with bind values
inlined for readability (the database still executes the parameterized
statement). Multi-line SQL is collapsed onto one line by default.

Before (0.13):

```text
SQL  SELECT * FROM users
       WHERE id = $1  (0.4ms)
```

After (0.14, development default):

```text
SQL  SELECT * FROM users WHERE id = 42  (0.4ms)
```

Opt out per process or in an initializer:

```crystal
Saci.log_sql_single_line = false # default true; env SACI_LOG_SQL_SINGLE_LINE=0
Saci.log_query_binds = false     # default true in development, false elsewhere;
                                 # env SACI_LOG_QUERY_BINDS=0
```

## Mailer action names

`mail(...)` on a mailer class is now a macro that records the action name
from the enclosing method at compile time instead of inferring it from the
call backtrace. Inside a named mailer action it is source-compatible:

```crystal
class WelcomeMailer < ApplicationMailer
  def welcome(user : User)
    mail(to: user.email, subject: "Welcome") do |format|
      format.text { "Hello" }
    end
  end
end
```

Build mails through a named action method (e.g. `WelcomeMailer.welcome(user)`)
rather than calling `mail(...)` directly from outside a mailer method/class
body.

## CSRF protection in generated apps

New apps now generate `protect_from_forgery` in `ApplicationController` so
state-changing requests require the authenticity token. Add it to existing
apps too:

```crystal
class ApplicationController < Saci::Controller
  protect_from_forgery
end
```

`form_with`, `form_tag` and `button_to` already embed the token in non-GET
forms. If your specs post directly without a token, disable the check in
`config/environments/test.cr` (or `spec/spec_helper.cr`):

```crystal
Saci::CSRF.allow_forgery_protection = false
```

## HTTP server timeouts

`config.request_timeout` and `config.keep_alive_timeout` (and the values from
`config/server.yml` loaded by `Saci::Deploy::ServerConfig`) are now enforced
by Saci's HTTP server. Generated apps use 5s keep-alive and 30s request
timeouts (`listen_gracefully` also picks up the `ServerConfig` defaults unless
the `Configuration` or `ServerConfig` value is `nil`/`off`):

- an idle keep-alive connection is closed after `keep_alive_timeout`;
- a request in progress (request line, headers or body) that sends no data
  for `request_timeout` is disconnected. The timer restarts whenever data
  arrives, so large uploads over slow links still finish.

The timeouts only cover reading requests: long response writes, SSE/streaming,
`send_file` and upgraded WebSocket connections are unaffected. Set either
value to `nil` (or `off` in `config/server.yml`) to restore the previous
no-timeout behavior.

## Staging error pages and log tags

Staging now renders the same generic error pages as production (`Saci.staging?`
enables `ShowExceptions` with `default_error_pages`), while detailed exception
pages remain development-only. Set `config.exceptions_app` if your staging
deployment needs custom pages.

`Configuration#log_tags` now delegates to `Saci.log_tags` instead of holding a
separate unused array. Reading `config.log_tags` returns the active request
tags and assigning it changes request logging (previously assigning it had no
effect on requests).

## Generated scaffold and staging templates

`saci generate scaffold` now writes the full CRUD controller, ECR views,
request spec and the plain `r.resources "name", ...` route (the same files
`scaffold_controller` writes); `saci destroy scaffold` removes all of them.
Rerunning a generator replaces or skips an existing resource route for the
same resource instead of adding a duplicate.

Generated `config/environments/staging.cr` no longer defines `Saci.staging?`
or duplicates the secret check (`Saci::Secrets` already enforces secrets in
staging and production). Generated `config/initializers/cors.cr` documents the
real `config.cors` API, generated templates no longer contain internal gap
references, the README references `docs/guides/geo.md` and runs Docker without
`--rm` alongside `--restart unless-stopped`. Generated apps now require
Crystal `>= 1.22.0` in `shard.yml`, matching the framework.

## Schema drift warnings

A PostgreSQL schema whose tables all lack a model (staging or ETL data,
for example) now produces one drift warning instead of one per table.
When that is intended, silence it in `db/migrate.cr`, before the checks
run:

```crystal
Saci::Record.schema_check_ignore = ["staging", "raw"]
```

An ignored schema is skipped entirely, models included, so list only
schemas your models do not use.
