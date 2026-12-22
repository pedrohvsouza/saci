# N+1 detection

`saci/n_plus_one` detects association query patterns that load records one at a time, unused eager loading, and per-record count queries during development and test runs. It is an opt-in module: `require "saci"` does not load it unless you add `require "saci/n_plus_one"` (or `require "saci/all"`).

```crystal
require "saci"
require "saci/n_plus_one"

if Saci.development? || Saci.test?
  Saci::NPlusOne.enable!(raise_errors: Saci.test?)
end
```

To omit the detector from release binaries at compile time, wrap the require in `{% unless flag?(:release) %}` ... `{% end %}`.

## What it reports

| Kind (`Saci::NPlusOne::Kind`) | Symbol | When it fires | Suggested fix |
|---|---|---|---|
| `NPlusOne` | `:n_plus_one` | An association is loaded lazily on a record that was loaded alongside other records (a query returning two or more rows, or a preload). | Add `includes(:assoc)` where the records are loaded (see [Associations](associations.md)). |
| `UnusedEagerLoading` | `:unused_eager_loading` | `includes` preloaded an association that no record read before the unit of work finished. | Remove the unused `includes`. |
| `CounterCache` | `:counter_cache` | `size`, `empty?`, or `any?` ran SQL on an association of a record loaded with others. | Add `counter_cache: true` on the inverse `belongs_to`, or preload the association. |

A record loaded on its own (`Post.find(id)`) never triggers a warning because one lazy load is a single query rather than an N+1 loop. Each `{kind, model, association}` tuple is reported at most once per unit of work, with up to three application backtrace frames by default (`call_site_depth=` changes this limit).

Call-site frames are cleaned with `Saci::BacktraceCleaner`, which requires debug symbols in the compiled binary (the default for `crystal build` and `crystal spec`; `--no-debug` removes file and line numbers).

## Enabling detection

```crystal
Saci::NPlusOne.enable!                     # log each warning to saci.n_plus_one
Saci::NPlusOne.enable!(raise_errors: true) # raise Saci::NPlusOne::Detected when a unit finishes
Saci::NPlusOne.enable!(log: false)         # suppress log output
Saci::NPlusOne.disable!                    # stop tracking
```

Once enabled, every framework unit of work runs inside a tracking session: HTTP requests, background jobs, Cable channel subscriptions and messages, and tasks (see [Units of work](#units-of-work)). Warnings are written to the `saci.n_plus_one` logger (`Saci::NPlusOne::Log`), passed to any `on_detection` callbacks, and—when `raise_errors: true`—raised as `Saci::NPlusOne::Detected` at the end of the unit.

```crystal
Saci::NPlusOne.on_detection do |warnings|
  warnings.each { |warning| Saci.logger.warn { warning.to_s } }
end
```

To track an arbitrary block outside a request or job, call `Saci::NPlusOne.track`. It returns the `Array(Saci::NPlusOne::Warning)` found during the block. Nested `track` calls join the outer session, and the outer call reports all findings once when it completes:

```crystal
warnings = Saci::NPlusOne.track("nightly import") do
  Importer.run
end
```

`track` also accepts `raise_errors: true` or `false` to override the global setting for that block.

## HTTP middleware

Mount `Saci::NPlusOne::Middleware` in development to surface warnings directly in browser pages and API responses:

```crystal
if Saci.development?
  app.middleware.use(Saci::NPlusOne::Middleware.new)
end
```

The middleware wraps each request in a tracking session and reports warnings in two ways:

- **HTML footer (`footer: true`, default)**: Appends a `<style>` tag and an `<aside id="saci-n-plus-one">` block before `</body>` on `text/html` responses that produced warnings. There is no JavaScript. If the response carries a CSP nonce (`response.saci_csp_nonce`), the `<style>` tag includes it; under a strict `style-src` policy without a nonce, the warnings still render unstyled at the bottom of the page.
- **Response header (`headers: true`, default)**: Adds an `X-Saci-N-Plus-One` header (`Saci::NPlusOne::HEADER`) containing a JSON array of one-line messages (title, advice, and first call-site frame) to JSON responses and responses without a body (such as `204 No Content` or redirects). Cross-origin browser clients only read this header if you expose it in `Access-Control-Expose-Headers`.

Other response types (files, streams, `text/plain`) pass straight through without buffering and receive neither the footer nor the header. Pass `footer: false` or `headers: false` to turn off either output; with both disabled, the middleware tracks the request without modifying responses.

## Spec integration

To fail every spec example that triggers a detection, require `saci/n_plus_one/spec` and call `fail_examples!` in `spec/spec_helper.cr`:

```crystal
# spec/spec_helper.cr
require "saci/n_plus_one/spec"
Saci::NPlusOne.fail_examples!
```

`fail_examples!` enables detection with `raise_errors: false, log: false` and wraps each example body so any warning fails the example with the formatted warnings as the assertion message. `before_each` hooks run outside the example wrapper, so seeding fixtures or factory data does not trigger false positives. See [Testing](testing.md) for setting up your spec suite.

## Configuration and allowlists

Use allowlists, kind toggles, and stack trace filters to silence known exceptions or focus call sites on your application code:

```crystal
# Allow specific cases (omitted arguments act as wildcards)
Saci::NPlusOne.allow(:n_plus_one, "Post", "author")
Saci::NPlusOne.allow(:unused_eager_loading, model: "Author")
Saci::NPlusOne.allow(association: "tags")

# Disable or re-enable an entire warning kind
Saci::NPlusOne.disable_kind(:counter_cache)
Saci::NPlusOne.enable_kind(:counter_cache)

# Adjust call-site stack frames (String substring or Regex)
Saci::NPlusOne.call_site_depth = 5
Saci::NPlusOne.stacktrace_includes = ["lib/my_shard/"]
Saci::NPlusOne.stacktrace_excludes = ["src/helpers/query_helper.cr"]
```

| Method | Default | Description |
|---|---|---|
| `enable!(raise_errors: false, log: true)` | disabled | Registers the load listener and unit-of-work hook. |
| `disable!` | — | Removes the listener and unit-of-work hook. |
| `call_site_depth=` | `3` | Maximum number of backtrace frames stored per warning. |
| `allow(kind: nil, model: nil, association: nil)` | empty | Silences matching warnings; `nil` matches any value for that field. |
| `clear_allowed!` | — | Clears all allowlist entries. |
| `disable_kind(kind)` / `enable_kind(kind)` | all enabled | Turns `:n_plus_one`, `:unused_eager_loading`, or `:counter_cache` off or on. |
| `stacktrace_includes=` | `[]` | Patterns (`String` or `Regex`) for external frames (such as a shard in `lib/`) to keep in call sites. |
| `stacktrace_excludes=` | `[]` | Patterns (`String` or `Regex`) for application frames to omit from call sites. |
| `on_detection { \|warnings\| ... }` | empty | Registers a callback invoked whenever a unit finishes with warnings. |
| `clear_callbacks!` | — | Clears registered `on_detection` callbacks. |
| `reset_settings!` | — | Resets allowlists, disabled kinds, stack trace filters, `call_site_depth`, and callbacks. |

## Fibers

Tracking sessions are stored in `Saci::CurrentAttributes`, which is fiber-local. Work started with Crystal's `spawn` runs outside the current session. Use `Saci.spawn` to copy all `CurrentAttributes` subclasses (including the active N+1 session), the current time zone, and the locale into the child fiber and clear them when the fiber finishes:

```crystal
Saci.spawn do
  notify_followers(post)
end
```

## Strict loading

Strict loading is built into `Saci::Record` (available from `require "saci"`, without requiring `saci/n_plus_one`). Instead of logging warnings at the end of a unit of work, strict loading raises `Saci::Record::StrictLoadingViolationError` immediately whenever an association attempts to load lazily.

Enable strict loading per query, per record, or across an entire model:

```crystal
# Query-scoped: posts and their preloaded authors are strict
posts = Post.strict_loading.includes(:author).to_a

# Record-scoped
post = Post.find(id)
post.strict_loading!

# Model-wide default
class AuditEntry < ApplicationRecord
  strict_loading_by_default
end
```

Preloaded associations, count queries, and associations with a nil foreign key are unaffected. Check a record's status with `post.strict_loading?` or `post.strict_loading_mode` (`:all`, `:n_plus_one_only`, or `nil`).

Pass `mode: :n_plus_one_only` to allow lazy loads on a single record while forbidding lazy loads on collections of two or more records (including child collections loaded from that record):

```crystal
post = Post.strict_loading(mode: :n_plus_one_only).find(id)
post.author                  # allowed: single record
post.comments.each(&.author) # raises StrictLoadingViolationError if more than one comment
```

See [Queries](queries.md) and [Associations](associations.md) for preloading strategies (`includes`, `preload`, `eager_load`) and counter caches.

## Underlying hooks

The N+1 detector is built on three public core extension points you can use directly for custom profiling or telemetry.

### Load events

Subclass `Saci::Record::LoadListener` and register an instance with `Saci::Record.add_load_listener` (remove with `remove_load_listener`). When no listener is registered, each hook checks a single boolean flag.

```crystal
class LazyLoadLogger < Saci::Record::LoadListener
  def lazy_load(owner : Saci::Record::Base, assoc : String) : Nil
    Saci.logger.debug { "Lazy load: #{owner.class.name}##{assoc}" }
  end
end

listener = LazyLoadLogger.new
Saci::Record.add_load_listener(listener)
```

| Callback | Fires when |
|---|---|
| `records_loaded(klass, records)` | A query materializes records of `klass` (any count). |
| `lazy_load(owner, assoc)` | An uncached association is about to execute SQL (for `has_many`, when the relation executes, not when the reader returns the query). |
| `lazy_count(owner, assoc)` | `size`, `empty?`, or `any?` on an unloaded association without a counter cache is about to execute SQL. |
| `preloaded(klass, owners, assoc)` | `includes` preloaded `assoc` for `owners`. |
| `preloaded_read(owner, assoc)` | An association read was served from the preloaded cache. |

### Units of work

Register an around hook that wraps every framework unit of work with `Saci.around_unit_of_work`:

```crystal
hook = Saci.around_unit_of_work do |kind, name, work|
  started = Time.instant
  work.call
  elapsed = (Time.instant - started).total_milliseconds.round(1)
  Saci.logger.info { "#{kind} #{name} finished in #{elapsed}ms" }
end

# Remove later if needed
Saci::UnitOfWork.remove(hook)
```

`kind` is `:request`, `:job`, `:channel`, or `:task`. `name` is `"Controller#action"`, the job class name, `"Channel#subscribed"` / `"Channel#receive"`, or the task name. Hooks execute outermost first in registration order and must call `work.call` once.

### Backtrace cleaner

`Saci::BacktraceCleaner.clean(caller)` returns relative paths for frames inside your application directory, excluding `lib/`, Saci's source, and internal `__saci_*` frames, and stops at `__saci_dispatch_*` controller dispatch frames. See [Logging and metrics](logging-and-metrics.md#error-reporting-and-backtrace-cleaning) for details and custom silencers.
