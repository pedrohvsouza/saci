# N+1 detection

`saci/n_plus_one` finds query patterns that load records one at a time,
in the spirit of Ruby's Bullet. It is optional: `require "saci"` does not
load it.

```crystal
require "saci"
require "saci/n_plus_one" if Saci.env.development? || Saci.env.test?
```

## What it reports

| Problem | When | Fix it suggests |
|---|---|---|
| N+1 query | An association is loaded lazily on a record that was loaded together with others (a query that returned more than one row, or a preload). | `includes(:assoc)` where the records are loaded |
| Unused eager loading | An `includes` loaded an association that no record read before the unit of work ended. | Remove the `includes` |
| Count per record | `size`, `empty?` or `any?` ran SQL on an association of a record loaded with others. | `counter_cache: true` on the inverse `belongs_to`, or preload |

A record loaded alone (`Post.find(id)`) never triggers a warning: one
lazy load there is one query, not N. Each problem is reported once per
unit of work, with up to three application frames (`call_site_depth=`
changes that). Frames come from `Saci::BacktraceCleaner`, so they need a
binary built with debug information, which is the default for
`crystal build` and `crystal spec`.

## Turning it on

```crystal
Saci::NPlusOne.enable!                         # log each warning
Saci::NPlusOne.enable!(raise_errors: true)     # raise Saci::NPlusOne::Detected at the end of the unit
Saci::NPlusOne.enable!(log: false)
```

Once enabled, every unit of work is a tracking session: HTTP requests,
jobs, Cable channel subscriptions and messages, and tasks (see
[Units of work](#units-of-work)). Warnings go to the `saci.n_plus_one`
log, to `on_detection` callbacks and, with `raise_errors`, into an
exception raised when the unit ends.

```crystal
Saci::NPlusOne.on_detection do |warnings|
  warnings.each { |w| ErrorTracker.notify(w.to_s) }
end
```

Track any other block with `track`, which returns the warnings it found.
A `track` inside another one joins the outer session; the outer call
reports everything once.

```crystal
warnings = Saci::NPlusOne.track("nightly import") { Importer.run }
```

### Footer on HTML pages

```crystal
app.middleware.use(Saci::NPlusOne::Middleware.new)
```

The middleware tracks each request and appends a fixed footer to
`text/html` responses that had warnings. The footer is a `<style>` tag
and plain markup, with no script. The style tag carries the response's CSP
nonce when the policy uses one (`'nonce'` in `style-src`); under a policy
without a nonce that blocks inline styles, the warnings still show,
unstyled, at the end of the page. `Middleware.new(footer: false)` only
tracks.

### Specs

```crystal
# spec/spec_helper.cr
require "saci/n_plus_one/spec"
Saci::NPlusOne.fail_examples!
```

Every example that triggers a detection fails with the warnings as its
message. `before_each` hooks are not tracked, so loading fixtures or
seeding data does not count.

### Known cases

```crystal
Saci::NPlusOne.allow(:n_plus_one, "Post", "author")
Saci::NPlusOne.allow(:unused_eager_loading, "Author", "posts")
Saci::NPlusOne.allow(:counter_cache, "Author", "posts")
```

## Fibers

Sessions live in `Saci::CurrentAttributes`, which is fiber-local. Work
started with `spawn` runs untracked; `Saci.spawn` copies every `Current`
attribute (the session included), the time zone and the locale into the
new fiber and clears them when it ends.

```crystal
Saci.spawn { notify_followers(post) }
```

## Strict loading

To forbid lazy loads instead of reporting them:

```crystal
Post.strict_loading.includes(:author).to_a # posts and their authors are strict
post.strict_loading!                       # one record

class AuditEntry < ApplicationRecord
  strict_loading_by_default
end
```

A lazy association load on a strict record raises
`Saci::Record::StrictLoadingViolationError`. Preloaded associations,
counts and records without a foreign key are unaffected.

`mode: :n_plus_one_only` only forbids the loads that make an N+1. A
record loaded alone may load its associations; records loaded together
(a list, or the children it loads) are strict:

```crystal
post = Post.strict_loading(mode: :n_plus_one_only).find(id)
post.author                    # fine: one record
post.comments.each(&.author)   # raises: one query per comment
```

## The hooks underneath

The detector is built on public extension points you can use directly.

### Load events

```crystal
class QueryLog < Saci::Record::LoadListener
  def lazy_load(owner : Saci::Record::Base, assoc : String) : Nil
    Log.debug { "lazy #{owner.class.name}##{assoc}" }
  end
end

Saci::Record.add_load_listener(QueryLog.new)
```

| Method | Fires when |
|---|---|
| `records_loaded(klass, records)` | A query materialized records (any count). |
| `lazy_load(owner, assoc)` | An association was not cached and is about to run SQL. For `has_many`, when its query runs, not when the reader returns it. |
| `lazy_count(owner, assoc)` | `size`/`empty?`/`any?` on an association is about to run SQL. |
| `preloaded(klass, owners, assoc)` | `includes` loaded `assoc` for `owners`. |
| `preloaded_read(owner, assoc)` | An association was served from the cache. |

With no listener registered each event costs one boolean check.

### Units of work

```crystal
Saci.around_unit_of_work do |kind, name, work|
  started = Time.instant
  work.call
  Log.info { "#{kind} #{name}: #{(Time.instant - started).total_milliseconds}ms" }
end
```

`kind` is `:request`, `:job`, `:channel` or `:task`; `name` is
`Controller#action`, the job class, `Channel#subscribed` /
`Channel#receive`, or the task name. Hooks run outermost first and must
call `work` once.

### Backtrace cleaner

`Saci::BacktraceCleaner.clean(caller)` keeps frames under the current
directory, minus `lib/` (shards) and Saci's own source, with paths made
relative. `add_silencer { |frame| ... }` drops more.
