# Changelog

## 0.15.1 — 2026-12-26

**Performance & memory:**
- **Less memory per connection and per response.** Response buffers, page and
  JSON bodies, and response heads are built in small shared pools; a 32 KiB
  stack buffer no longer sits in every connection's frame.
- **Fewer system calls.** A response whose body does not fit in the socket
  buffer leaves in one call with its head, and log lines written under load are
  grouped.
- **Cheaper requests.** Header names hash eight bytes at a time; security
  headers are validated once; `APP_ENV` and log settings are not read from the
  environment on each request; SQL log labels are remembered; `HTML.escape`
  returns text with nothing to escape as it is.
- **Asset manifest checked once a second in production** instead of once for
  each asset on a page. Development and test still check every time.
- **`SACI_MEMORY_LIMIT` is respected.** The tuner no longer lets the heap double
  or grow into space the kernel freed for a moment.
- **`-Dsaci_without_sqlite`** leaves the SQLite driver out, and
  `compat/without_openssl` lets apps using the `pg` shard build with
  `-Dwithout_openssl`.

**Fixes:**
- `Saci::Fetch` in a `-Dwithout_openssl` build on crystal-alpha treats TLS
  failures as network errors and accepts `ca_file:`.

## 0.15.0 — 2026-12-25

A major compile-time and memory-footprint release: cold builds drop by
55–73% (under 7s on crystal-alpha, ~8.5–9.2s on Crystal 1.22) and
production RSS drops below 10 MB (~8.4–9.8 MB after 10,000 requests).

**Breaking changes:**
- **More opt-in subsystems.** `require "saci"` no longer loads
  `saci/graphql`, `saci/office`, `saci/fetch`, `saci/openapi`,
  `saci/rich_text` (also loaded by `saci/storage`), `saci/audit`,
  `saci/search`, `saci/sitemap`, `saci/seo`, `saci/mailer/providers`,
  `saci/otp/providers`, `saci/cache_redis`, `saci/throttle_redis`,
  `saci/system_test`, or `saci/ci`. Add explicit requires for the ones
  your app uses, or `require "saci/all"`.

**Performance & compile times:**
- **Pure-Crystal macro ECR compiler.** `render_template`, `render_partial`
  and stdlib `ECR.def_to_s` now compile `.ecr` templates inside Crystal's
  macro interpreter instead of forking `run()` subprocesses during
  semantic analysis.
- **Pure-Crystal core cryptography.** Signed/encrypted cookies, sessions,
  CSRF, asset digests, record encryption, WebSocket handshakes, JWT HS256,
  `saci/job`, `saci/otp`/`saci/totp` and `saci/storage` URL signing use
  stack-allocated pure-Crystal SHA-256, SHA-1, HMAC and AES-256-GCM.
- **Smaller ORM & router codegen.** Extracted non-generic `QueryBase`
  from `Saci::Record::Query(T)`, collapsed per-column `previous_def`
  chains into flat `ColumnMeta` dispatch, de-monomorphized `belongs_to`/
  `has_one` preloads, added typed `forall T` controller route dispatch,
  and replaced `HTTP::LogHandler#elapsed_text` float formatting (-306 KB
  `.text`).
- **Zero boot-time regexes and lighter core.** Removed `require "xml"`,
  `require "http/client"` (from `TestSession`, `saci/mailer` and
  `saci/otp`), all eager `$Regex` constants in `__crystal_main`, regexes
  in `CspCheck`/`CORS`/`ConfigFile`/`Inflector`/`Router`, and Unicode
  table lookups in ASCII route/dotenv scanners.
- **Minimal-footprint build flags.** Added support for
  `-Dwithout_openssl`, `-Dwithout_zlib`, `-Dsaci_without_bigdecimal`, and
  `-Dsaci_no_dev_page` for lean production deployments behind a
  TLS-terminating reverse proxy.

## 0.14.1 — 2026-12-22

- **`saci upgrade`** reads the SQL behind each raw query and reports only
  exact decimals that the code treats as text, instead of every string
  operation near a raw query. It also reports code and specs that expect
  16-digit strong ETags, and suggests `schema_check_ignore` for schemas
  without models.
- **Schema drift.** `check_schema!` reports a PostgreSQL schema without
  any model in one warning instead of one per table; `summarize: false`
  lists every table.
- **`Saci::Fetch`** compiles with crystal-alpha, whose `HTTP::Client` does
  not use OpenSSL (Saci still needs `-Duse_pcre2` there).

## 0.14.0 — 2026-12-22

The biggest release so far: a faster, leaner framework (fewer
allocations in every hot path, multithreading that holds up under load,
quicker builds), explicit opt-in features, `eager_load` with Rails
semantics, safer defaults for new apps, a better development loop, and
documentation rewritten from scratch.

Upgrading from 0.13: run `saci upgrade --dry-run`, then `saci upgrade`.
It adds the feature requires your app needs and points out the code it
cannot rewrite. [docs/upgrading.md](docs/upgrading.md) covers every
change below with before/after examples.

**Breaking changes:**
- **Explicit feature requires.** `require "saci"` no longer loads jobs,
  storage, mailbox, recurring jobs or OTP. Add `require "saci/job"`,
  `"saci/storage"`, `"saci/mailbox"`, `"saci/recurring"`, `"saci/otp"`,
  or `require "saci/all"`. `saci doctor` warns when a feature is used
  without its require.
- **`CustomValue` is gone from `Record::Value`.** Custom column types
  store the converter's database form (`Money` → `Int64`, `Vector` →
  `String`, geometries → EWKB). `read_attribute`, `pluck` and `changes`
  return that form; typed getters and `*_was` stay typed. Converters drop
  their `read_value`/`cast_value` overrides.
- **`eager_load` uses `LEFT OUTER JOIN`.** Records without a match are
  kept (nil or an empty collection) instead of dropped. `limit`,
  `offset` and `count` apply to base records. Through and polymorphic
  `belongs_to` fall back to a preload instead of raising.
- **The `:hybrid` cookie serializer is removed.** Cookies are JSON only;
  legacy raw cookie values are no longer read.
- **Raw SQL numerics.** `select_value`, `select_rows`, `select_all` and
  extra `find_by_sql` columns return exact decimals as `BigDecimal`
  instead of `String` on PostgreSQL; `as: Float64` converts explicitly.
- **Value objects are structs.** `Importmap::Pin`,
  `Stimulus::ControllerEntry`, `PermanentJar`, `SignedJar` and
  `EncryptedJar` now have copy semantics.
- **Internal `CurrentAttributes.register`, `register_capture`,
  `reset_for` and `reset_everything!` are removed**; per-fiber state
  lives on the `Fiber`. Nested `Current.set` restores the outer value.
- **`Router#find`** returns a shared, read-only empty hash for routes
  without parameters.
- **Strong ETags** use SHA-256 (`strong_etag`, `stale?(strong: true)`);
  weak ETags are unchanged.
- **Mailer action names** come from the enclosing method at compile time
  (`mail` is a macro); `only:`/`except:` callbacks now work in
  `--no-debug` production builds.

**Behavior changes:**
- New apps call `protect_from_forgery` in `ApplicationController`;
  `config/environments/test.cr` sets
  `Saci::CSRF.allow_forgery_protection = false`.
- The HTTP server enforces `request_timeout` (no data from a request in
  progress) and `keep_alive_timeout` (idle connections). Generated apps
  and `listen_gracefully` use 30s and 5s. Responses, SSE, streaming,
  `send_file` and WebSocket connections are never timed.
- Staging renders the generic error pages, like production.
- `config.log_tags` drives request logging (it used to be stored and
  ignored).
- Development SQL logs are one line per statement with bind values
  inlined and a Rails-style label (`Post Load (0.3ms)`); the request
  line ends with `(SQL: 1.8ms, 3 queries)`. `saci db:*` commands no longer
  print every statement; pass `--verbose` to see them.
- `saci generate scaffold` writes the full CRUD controller, views and
  request spec, like `scaffold_controller`. Running a generator again
  replaces the resource route instead of duplicating it.
- `Query#count` honors `distinct` and `select`, so
  `associated(:comments).count` counts records, not joined rows.
- `Record.connection = DB.open(url)` detects PostgreSQL and MySQL
  handles instead of treating them as SQLite.
- `rename_index` in `change` is reversed on rollback; HABTM `<<` on an
  unsaved owner raises `RecordNotSaved`; a converter registered for an
  ancestor class covers its subclasses.
- Query strings and form bodies split only on `&`, so `;` stays inside
  values.
- Generated apps require Crystal `>= 1.22.0`, like the framework.

- **Performance.** Two to 22 times fewer bytes allocated per operation
  across views, the request pipeline, Record, cable, jobs, mailers, JSON,
  JWT, cookies and static files, and faster in almost every benchmark.
  Highlights:
  - a router segment trie: static routes allocate nothing and a 404 is
    7x faster;
  - a structural SQL text cache per model, direct `find`/`find_by`
    lookups and leaner hydration, dirty tracking and preloads;
  - JSON written straight to the response (`render json:`, serializers,
    JWT, sessions): about half the bytes and up to 59% more ops/s;
  - lock-free reads for every read-mostly cache, 2x to 8x faster with
    four threads;
  - controller overhead down 37% in bytes and up about 40% in ops/s;
  - per-fiber state for `Current`, time zones, transactions, CSRF and
    the rest, which fixed the multithreading crash: 159k req/s with four
    threads against 67k with one;
  - SQL instrumentation, process-action payloads and around chains cost
    nothing when unused; OpenSSL is no longer initialized at boot (boot
    RSS 1.4 MB lower);
  - precompiled `.gz` assets, served by `Static`, framework and dev
    assets;
  - lazy model registries, GraphQL types and converters: a generated app
    recompiles 22% faster. The CLI links with `mold` or `lld` when
    available.
  - `bin/bench-check` and a CI `bench` job guard against regressions.
- **Record.** `eager_load(comments: :author)` and hash conditions on
  joined tables (`where(comments: {approved: true})`). Polymorphic
  `has_one ..., as:`. Inverse associations for polymorphic `belongs_to`
  and `through`, without extra queries. Multi-statement `execute` in
  migrations. `blind_index ..., unique: true`. Geometry values in
  `copy_from`. Time partition retention helpers. UUID primary keys and
  `uuid` fields in generators (`saci g model Post id:uuid`). Schema checks can ignore schemas
  and tables. Views and materialized views load in dependency order.
  Schema-qualified HABTM join tables. MySQL expression indexes round-trip
  through schema dumps. `Record.connect("sqlite3::memory:")` works and
  shares one database across fibers.
- **CLI.**
  - `saci upgrade` adds the requires 0.14 needs and reports manual steps.
  - `saci doctor` checks secrets, `database.yml`, the Saci version pin,
    Crystal, the linker and feature requires, with `--strict` and
    `--json`.
  - `saci serve --watch` builds while the old process keeps serving and
    swaps only after a successful build.
  - `saci serve --vite` starts the Vite dev server, and the CSP allows
    it automatically in development.
  - `console` and `runner` take `--env`, read stdin, and the console
    gains meta-commands (`:sql on`, `:env`, `:history`) and history.
  - `help` covers every `new` flag, `generate otp` and `importmap`.
- **Development.** A local error page with a source excerpt, application
  and full traces, filtered params and redacted headers, shown only to
  local HTML requests.
- **HTTP and views.** Static files can follow symlinks into
  `extra_roots`. `send_file`/`send_data` can omit the filename or the
  whole `Content-Disposition`. `paginate_sql` paginates raw SQL and
  `page_url` keeps the current query. `r.robots_txt` serves robots.txt
  with rules and the sitemap URL. Frontend builds are served in
  production.
- **Storage.** `sanitize: true` on attachments strips EXIF, XMP and text
  metadata from JPEG, PNG and WebP in pure Crystal, keeping the
  orientation.
- **Fetch.** `get_paginated` follows offset pages and `next` links,
  `min_interval:` paces requests per origin, and `FileCache` takes
  `ttl:` and `offline: true`.
- **Jobs and recurring.** `Recurring.monthly(at, name, day: 1 | :last)`.
- **Auth.** Role guards and a `return_to` login parameter.
- **Testing.** `TestSession` takes `form:` and `json:` bodies.
  `transactional_tests` restores the test database before its
  transaction. `SystemTest` lets Chrome pick its DevTools port, relaunches
  it when startup fails and honors `headless: false`.
- **Fixes.** A double-finalized SQLite statement after `SQLITE_BUSY`
  could crash at shutdown. `DbServer#close` waits for its poller.
  `Views.l(Time)` formats with the translated pattern. MP4 uploads are
  detected. `GraphQL.execute` forwards `context:`. `race_condition_ttl`
  reaches every cache store. `Cable::RedisServer` accepts connection
  limits. `tag_id` keeps hyphens. `Float32` job arguments survive JSON.
  Semicolons survive param parsing. SQLite advisory locks no longer let
  two threads hold the same key in multithreaded builds.
- **Documentation.** A slim README and a full guide set in `docs/`:
  getting started (installation, a first app, project structure), 31
  guides, CLI and configuration references, and an upgrade guide. The
  repository gains a license file, contributing guide, security policy,
  code of conduct and issue templates.

## 0.13.0 — 2026-12-19

Fixes for building and running a real app: the CLI loads apps the way
they are laid out, generated apps work in production out of the box, and
`Saci::Fetch`, the request pipeline, OTP and the front end gain what
government-style data apps need.

**Behavior changes:**
- In production, `ShowExceptions` replaces a response body only for
  raised exceptions and Saci's own error responses. A 400, 404 or 422
  the controller rendered itself (a form with errors, a JSON error) keeps
  its body instead of becoming the generic error page.
- The default module path of a Stimulus controller uses underscores
  (`controllers/spike_map_controller` for `spike-map`), and controllers
  in subdirectories get `--` identifiers (`admin--users`), like
  stimulus-rails.
- `.env` and `.env.<APP_ENV>` are loaded in development and test, by the
  app and by the CLI. Real environment variables always win.
- An app route on the health check path (`/up`) takes precedence over the
  built-in health check.
- The CLI runners load `helpers`, `concerns` and `lib` before the base
  classes, and every other directory after them.

- **CLI.** The database adapter is read from `config/database.yml`, then
  the drivers in `shard.yml`, then the entrypoint's require. Tasks in
  subdirectories of `lib/tasks` are compiled. The CLI warns when its
  version differs from the saci locked in the app's `shard.lock`.
  `saci generate otp` / `saci destroy otp` write and remove the OTP
  table migration.
- **Generated apps.** `--db=postgres` writes a `docker-compose.yml`
  (`postgres:16`, or `postgis/postgis:16-3.4` with `--geo`) on a port
  derived from the app name, and `database.yml` points at it. The
  `.gitignore` ignores only the built binary instead of all of `bin/`.
  The CSP initializer enables `script-src 'self'` with nonces.
  `link_to` with `method:` renders a form with the `saci-inline-form`
  class instead of an inline style, and the app stylesheet styles it.
  docs/geo.md covers MapLibre and the CSP.
- **`db:create` is idempotent on PostgreSQL and MySQL**: an existing
  database is reported, not raised.
- **Advisory locks and raw handles.** `Record.adapter_of` reads the
  scheme of an unregistered `DB.open` handle, and `with_advisory_lock` /
  `try_advisory_lock` accept `adapter:`.
- **`Saci::Fetch`.** `head`, `request(method, url, form:, body:,
  cookies:)`, explicit `etag:`/`last_modified:` validators, request
  cookies, and `tls:`/`ca_file:` for servers with private CAs or partial
  chains. `file://` URLs work with `allow_file_urls: true`.
- **Request pipeline.** `ssl_options.redirect_exclude` (paths or a proc)
  keeps chosen paths off the `force_ssl` redirect; the health check path
  is excluded by default. `request.raw_body` and
  `verify_hmac_signature(header:, secret:)` check webhook signatures.
  `context.saci_config` gives middleware the app config.
- **Logging.** `filter_parameters` takes `"=key"` for an exact match and
  `Regex` entries. `Saci.unfiltered_path_parameters` keeps chosen path
  params visible in request logs.
- **OTP.** Verifications are limited per phone (`verify_phone_limit`,
  20 per hour by default). `OTP.auto_create_table = false` forbids
  runtime DDL and raises `OTP::MissingTableError` when the table is
  missing.
- **Front end.** `pin_all_from` falls back to the precompiled asset
  manifest when the source directory is not shipped. Pins and Stimulus
  controllers take `group:`, and `importmap_tags` / `stimulus_tags` take
  `groups:` to load page-specific code only where it is used.
- **Views.** `stale?` and `fresh_when` take `strong: true`, and
  `strong_etag` is public. `paginate` takes `max_per_page:`.

## 0.12.1 — 2026-12-18

- **Registering a Stimulus controller again takes over its elements.**
  `SaciStimulus.register` with an identifier already in use (such as an
  app's own `island` controller, now that Saci ships one) disconnects the
  elements bound to the previous class and connects them to the new one,
  like Stimulus. Before, elements connected to the built-in `island`
  controller kept waiting for `SaciIslands.register` and never mounted.
  `unregister` also disconnects them.
- **`Record.connection=` rejects a closed database** with an
  `ArgumentError` instead of crashing with "Invalid memory access" in the
  SQLite driver. `DB::Database#saci_closed?` reports whether `close`
  ran.

## 0.12.0 — 2026-12-18

N+1 detection in the spirit of Bullet, strict loading, inverse
associations and `eager_load` in one query.

**Behavior changes:**
- `eager_load` returns each record once even when a `has_many` join
  repeats its rows (they used to come back duplicated).
- `reload` drops cached associations, preloaded ones included.
- A cached `belongs_to` whose foreign key changed is read again instead
  of returning the old record.
- `size` on an association query reads loaded records or the counter
  cache before running `COUNT` (it used to load every row).

- **N+1 detection.** `require "saci/n_plus_one"` and
  `Saci::NPlusOne.enable!` report N+1 queries, unused eager loading and
  per-record counts for every request, job, channel action and task, with
  the app call site. Warnings go to the log, to `on_detection` callbacks,
  to an exception (`raise_errors: true`), to a footer on HTML pages
  (`Saci::NPlusOne::Middleware`) or, with `saci/n_plus_one/spec` and
  `fail_examples!`, to failing spec examples. JSON and bodiless
  responses get them in an `X-Saci-N-Plus-One` header. Kinds can be
  turned off one by one (`disable_kind`), `allow` takes wildcards, and
  `stacktrace_includes=`/`stacktrace_excludes=` choose the call-site
  frames. See docs/n_plus_one.md.
- **Inverse associations.** Records loaded through `has_many`/`has_one`,
  lazily or with `includes` (polymorphic `as:` included), get their
  inverse `belongs_to` set to the owner, so `post.comments.each(&.post)`
  no longer runs one query per comment. A cached `belongs_to` whose
  foreign key changed is ignored instead of returning the old record.
- **`size` and `empty?` on queries.** They use loaded records, then the
  owner's `counter_cache` column, then SQL (`COUNT` / `EXISTS`); `any?`
  follows `empty?`. Creating through the association keeps the owner's
  in-memory counter in step. `size` used to load every row.
- **Strict loading.** `Model.strict_loading`, `record.strict_loading!`
  and `strict_loading_by_default` raise `StrictLoadingViolationError` on
  lazy association loads; records preloaded from strict records are
  strict too. `mode: :n_plus_one_only` only raises for records loaded
  together with others.
- **`eager_load` in one query.** It reads `belongs_to`, `has_one` and
  `has_many` targets from the JOIN instead of running a second preload
  query, and records repeated by a `has_many` join come back once (they
  used to be duplicated). It still joins with `INNER JOIN`. `through:`,
  polymorphic and default-scoped targets, STI, custom `select`/`group`
  and a `has_many` with `limit` keep the join plus preload query.
- **`reload` drops cached associations**, preloaded ones included.
- **`first`, `last`, `take` and `find_nth` on an association** answer
  from preloaded records and report lazy loads to the N+1 detector.
- **Association load events.** `Saci::Record::LoadListener` and
  `add_load_listener` expose lazy loads, preloads, cached reads, counts
  and materialized queries.
- **Units of work.** `Saci.around_unit_of_work` wraps requests, jobs,
  Cable subscriptions and messages, and tasks.
- **`Saci.spawn`** carries `Current` attributes, the time zone and the
  locale into the new fiber; `CurrentAttributes.capture` returns the
  snapshot it uses.
- **`Saci::BacktraceCleaner`** keeps the application's frames of a
  backtrace; `clean(includes:, excludes:)` adjusts them per call.

## 0.11.2 — 2026-12-18

- **Cached builds for CLI commands.** `db:migrate`, `db:*` tasks,
  `db:schema:*`, `schema:check`, `routes --boot`, `runner` and `serve`
  (without `--watch`) keep their binary in `tmp/.saci-bin`, keyed by a
  fingerprint of the compiler, the flags and the app's and shards' files.
  When nothing changed they skip `crystal build` and start immediately.
  `SACI_BUILD_CACHE=0` always recompiles.
- **`I18n.raw` and `I18n.tree`.** `raw` returns a translation without
  interpolating it and `tree` returns a subtree as a nested hash, both
  following the fallback chain. Views get `raw_t` and `i18n_json` (an
  HTML-escaped JSON subtree for Stimulus values).
- **`case`/`when` in ECR views.** Whitespace between `<% case %>` and the
  first `<% when %>` no longer breaks compilation.
- **Warning for routes shadowed by `public/`.** In development the server
  logs each parameterless GET route that a file under the public root
  answers first (`Application#shadowed_routes`). The generated
  `robots.txt` says that a `/robots.txt` route needs the file deleted.
- **`RateLimit-Policy` / `RateLimit` headers.** `Throttle.throttle`,
  `Throttle.multi` and controller `rate_limit` take `headers: true` to send
  the IETF rate-limit headers on every response they count.
  `Throttle.evaluate` and `Throttle.count` expose the quotas behind them.
- **The server no longer prints every route at boot.** Use `saci routes`
  to list them.
- **Locale-prefixed routing.** `r.locales(:pt, :en, default: :pt) { … }`
  puts routes under `/:locale`, sets `I18n.locale` per request, fills
  `:locale` in path helpers and redirects `/` by cookie and
  `Accept-Language`. `only_locales` limits routes to some locales;
  `available_locales_for`, `localized_path` and `localized_routes` report
  which pages exist in which locales.
- **SEO head tags.** `seo.title`, `seo.description`, `seo.image`,
  `seo.json_ld(...)` and friends, written by `seo_tags`: title,
  description, canonical, `hreflang` alternates from the router's locales,
  Open Graph, Twitter cards and nonce-carrying, script-safe JSON-LD.
- **Sitemaps.** `r.sitemap "/sitemap.xml" { |s| … }` serves a sitemap
  built with `s.url`, `s.localized` and `s.localized_routes` (`hreflang`
  alternates and `x-default`), a gzip copy, and an index with parts past
  50,000 URLs or 50 MB. `Saci::Sitemap` also works on its own.
- **Vite and islands.** `vite_tags` writes a Vite entry from its manifest
  (or the dev server with `SACI_VITE_DEV_SERVER`), `island_tag` renders
  an island container with JSON props, and Saci's Stimulus loader ships
  the `island` controller (`window.SaciIslands.register`, dispose on
  disconnect, fallback restored before Turbo caches). `saci new
  --frontend=solid` generates a Vite + Solid + Vitest `frontend/`;
  `saci serve --watch` and `saci assets:precompile` run its watch and
  build scripts.
- **`Recurring.tasks(now:)`.** The running flag of the `:db` store was
  always computed against the wall clock; `tasks` now takes `now` like
  `run_due`.
- **Fixed: a fixture file with an unknown column emptied the loaded
  fixtures.** `Fixtures.load` checks tables and columns before it resets
  its in-memory view, so labels from the previous load stay available
  after the error.

## 0.11.1 — 2026-12-15

- **`rescue_responses` sets the response status.** An exception that no
  `rescue_from` handles is answered with the status registered for its
  class name instead of 500 (`Saci::Record::StatementTimeout` gives 503).
  4xx bodies carry the exception message; 5xx bodies only the status
  text, and the exception is logged.
- **Fixed: the GC tuner stopped for good when one sample raised.** The
  error is logged and the next sample runs.
- **Faster builds.** Each ECR template is processed once per build
  instead of once per call site.

## 0.11.0 — 2026-12-11

Saci grows into PostgreSQL-heavy, data-heavy apps. Models get UUID,
`smallint`, `real`, typed arrays, `hstore` and custom column types;
schema dumps keep PostGIS and other extension types, index methods and
operator classes, schemas, partitions and materialized views; raw SQL
helpers, `COPY` bulk loads, advisory locks and statement timeouts cover
ETL work. Full-text search works on PostgreSQL (`tsvector`) and SQLite
(FTS5) through one `search_scope`, with pgvector similarity search and an
opt-in PostGIS module (`require "saci/geo"`). Auth gains non-integer ids
and named scopes, plus phone one-time codes, a database-backed throttle
and blind indexes. Recurring jobs take time zones and run once across
replicas, models can be tenant-scoped, `Saci::Fetch` downloads remote
data, and static files and `send_file` answer HTTP ranges. Turbo and
Stimulus are served as cached files that run under the default CSP, and
the `:db` job adapter has a built-in worker.

**Behavior changes:**
- `send_file` infers the content type from the file extension (it was
  always `application/octet-stream`) and sets a strong `ETag`; static
  files also get a strong `ETag`, so existing ETags change once.
- The auth session stores the user id as a string (old integer sessions
  still resolve). `Saci::Auth.session_key`, `redirect_key` and
  `token_key` return `Symbol | String`. `login` keeps the return-to
  target, and the generated `SessionsController` redirects to
  `after_authentication_url` instead of `/`.
- `clean_database!` on PostgreSQL empties tables in every schema, not
  only `public`.
- `Query#readonly` now marks the loaded records read-only (it was a
  no-op).
- `saci task`, `runner`, `console` and `db:seed` load every folder under
  `src/` by default (`load_paths` in `config/application.yml` changes
  it), so code outside the old fixed folders is now compiled into them.
- The compression middleware no longer compresses `206` responses and
  only buffers responses it may compress.

- **Recurring jobs with time zones and a database store.** Entries take a
  time zone (`time_zone:`, a sixth cron field or `Recurring.daily("03:00
  America/Sao_Paulo", ...)`) with DST handling. `Recurring.configure(store:
  :db)` keeps schedule state and a pruned run log in the database, claims
  each slot with one conditional `UPDATE` so any number of replicas run it
  once, and survives restarts without re-running or skipping. The job
  dashboard lists recurring tasks and their runs.
- **Table partitioning (PostgreSQL).** `create_table ..., partition_by:
  {range: :measured_at}` (also list and hash), `create_partition`,
  `attach_partition`, `detach_partition`, introspection, schema dump
  support, `Record.create_time_partitions(every:, ahead:)` and
  `Recurring.maintain_partitions`. `create_hypertable` when TimescaleDB is
  installed. Composite primary keys now load correctly from schema dumps.
- **Full-text search on both databases.** `search_scope :search, against:
  {title: "A", body: "B"}, config:, unaccent:, prefix:` uses a `tsvector`
  on PostgreSQL and FTS5 on SQLite, with ranking and highlighting.
  `add_search_index` and `t.tsvector` (generated, stored) set up the
  index; schema dumps keep generated columns and text search
  configurations.
- **pgvector.** `t.vector :embedding, dimensions:`, the `Saci::Vector`
  column type, `nearest_neighbors(:embedding, vec, k:, distance:)` with
  `neighbor_distance`, and `hnsw` / `ivfflat` indexes with distance
  opclasses.
- **Optional geo module.** `require "saci/geo"` adds
  `Saci::Geo::Geometry` (EWKB and GeoJSON), `t.geometry` / `t.geography`,
  `within`, `intersects`, `in_bbox`, `dwithin`, `nearest`, `ST_AsMVT`
  vector tiles, and the `render_mvt` / `render_geojson` controller
  helpers. `saci new --db=postgres --geo` sets it up. Not loaded by
  `require "saci"`.
- **Tenant scoping.** `acts_as_tenant :column` scopes every query of a
  model to the fiber-local `Saci::Tenant.current`, fills and protects the
  column, raises `NoTenantSet` without a tenant (`without_tenant` opts
  out), and carries the tenant into jobs. Controllers use
  `set_current_tenant_by`. Raw SQL is not scoped.
- **`Saci::Fetch`.** An HTTP client for ingestion: retries with backoff and
  `Retry-After`, timeouts, redirects, conditional GET, resumable streaming
  downloads, SHA-256 of the body and a size limit.
- Custom column types work on a model class hierarchy, and SQLite raises a
  clear error for SQL types it cannot parse.
- **More model column types, and custom ones.** Models can declare
  `UUID`, `Int16`, `Float32`, `Array(Int32)`, `Array(Int64)`,
  `Array(Float64)` and `Hash(String, String)` columns (native `uuid`,
  `smallint`, `real`, typed arrays and `hstore` on PostgreSQL; text or
  JSON elsewhere). `column id : UUID, primary: true` works through
  create, find, where, associations, fixtures, JSON, dirty tracking and
  bulk insert. Apps and shards register their own types with
  `Saci::Record.register_type(T, converter)`. A column type that is
  neither built in nor has a `Saci::Record::Type(T)` converter still
  fails to compile. New
  migration helpers: `t.smallint`, `t.real`, `t.timestamptz`,
  `t.integer_array`, `t.bigint_array`, `t.float_array`.
- **PostgreSQL schema fidelity.** Schema dumps keep types Saci does not
  model (PostGIS, `citext`, `vector`, enums, domains) verbatim through
  `sql_type:` instead of turning them into `TEXT`, keep `timestamptz`,
  precisions and typed arrays, install extensions and create schemas
  and enum/domain types before tables, and skip extension-owned objects.
  `schema:check` lists unknown types as notes
  (`Record.check_schema_notes`) instead of drift.
- **Index methods and options.** `add_index` / `t.index` take `using:`
  (gist, gin, brin, hash, spgist, hnsw, ivfflat), `opclass:` (global or
  per column), `include:`, `with:` and expression entries
  (`"lower(name)"`); all of them are introspected and dumped.
- **Schema-qualified tables.** `Record.quote` quotes each part
  (`"staging"."sectors"`), models accept `table_name "curated.x"`,
  migrations get `create_schema` / `drop_schema`, and connections take a
  `search_path` (URL parameter or `search_path:`). `clean_database!` on
  PostgreSQL empties every schema.
- **Raw SQL helpers.** `Record.select_all`, `select_value`,
  `select_values`, `select_rows(as: {...})` and `Model.find_by_sql`, with
  `?` placeholders, `connected_to` and query logging.
- **Bulk loads.** `Record.copy_from` / `Model.copy_from` use PostgreSQL
  `COPY` (CSV, text, binary or row enumerables) and fall back to batched
  multi-row `INSERT`s on SQLite and MySQL.
- **Materialized views and read-only models.** `create_materialized_view`,
  `refresh_materialized_view(concurrently:)`, `drop_materialized_view`,
  introspection and schema dump support. The `read_only` model macro and
  `record.readonly!` make writes raise `ReadOnlyRecord`; `Query#readonly`
  now marks loaded records.
- **Advisory locks and statement timeouts.** `Record.with_advisory_lock`
  / `try_advisory_lock`, `Record.with_statement_timeout`, and a
  controller-level `statement_timeout 2.seconds, only: [...]`.
- **Auth with non-integer ids and named scopes.** The session stores the
  user id as a string, and finders may take `Int64`, `Int32`, `UUID` or
  `String`. `Saci::Auth.scope(:staff)` adds independent identities with
  their own session keys, login path and return-to; `login(user,
  :staff)`, `logout(:staff)`, `current_user(:staff)`, `require_login
  :staff`, scoped test helpers and cable identification. `saci g
  authentication --scope=staff` generates the full flow. After login the
  generated `SessionsController` redirects to `after_authentication_url`.
- **Phone one-time codes.** `Saci::OTP` sends and verifies codes, stores
  only HMACs of code and phone, enforces expiry, attempts and resend
  cooldown, rate-limits per phone and per IP, and delivers through
  `:log`, `:test`, webhook or Twilio (SMS/WhatsApp) adapters, with test
  helpers.
- **Database-backed throttle.** `Throttle::DbStore` (`Throttle.store =
  :db`) keeps counters with one upsert per hit and periodic pruning;
  `Throttle.hit` counts outside a request.
- **Blind indexes.** `Saci::Crypto.hmac_hex` and the `blind_index` model
  macro store only a versioned HMAC of a value and still support
  `where` / `find_by` on it, across key rotations.
- **HTTP ranges.** Static files and `send_file` answer `Range` /
  `If-Range` with `206` or `416` and advertise `Accept-Ranges`; the
  compression middleware never compresses partial responses. `send_file`
  infers the content type from the extension and sets a strong `ETag`.
- **Map data content types.** `.geojson`, `.mvt` and `.pmtiles` have
  MIME types (`Saci::MimeTypes.register` adds more), GeoJSON and vector
  tiles are compressed by default, and
  `config.public_file_server.digest_pattern` marks more fingerprinted
  files immutable.
- **Configurable app load paths.** `load_paths` in
  `config/application.yml` (default: every folder under `src/`) is used
  by `saci task`, `runner`, `console`, `db:seed` and every other command
  that boots the app.
- **Turbo Drive and Stimulus run under the default CSP, as cached files.**
  `turbo_drive_tags` and `stimulus_tags` no longer inline the vendored
  scripts (about 700 lines) into every page: Saci serves them as
  fingerprinted same-origin files, `/saci/turbo_drive-<sha256>.js` and
  `/saci/stimulus-<sha256>.js`, through the new
  `Saci::Middleware::FrameworkAssets` (in the default stack, after
  `Compression`) with `Cache-Control: public, max-age=31536000,
  immutable`, an `ETag` and `304`s. An outdated digest gets the current
  file with `no-cache`. Being `'self'` scripts, they now run under the
  `default-src 'self'` policy `saci new` generates (the inline scripts
  were blocked, so Turbo and Stimulus did nothing in a fresh app) and add
  no per-request value to pages, so ETag/304 caching still works. The
  Stimulus module manifest moves to a `<script type="application/json"
  data-stimulus-modules>` data block the loader reads
  (`window.__SACI_STIMULUS_MODULES__` still works). `inline: true` keeps
  the old inline output.
- **CSP nonces on framework script tags.** `turbo_drive_tags`,
  `stimulus_tags`, `importmap_tags` / `javascript_importmap_tags` and
  `pwa_tags` take `nonce:` at the `Views`/module level (default none). The
  controller helpers pass the request's nonce when the response's CSP
  (enforced or report-only) uses `'nonce'`, via the new
  `SecureHeaders.policy_nonce(response)`, and none otherwise, so pages
  stay byte-identical across requests unless the policy asks for nonces.
  The import map's `modulepreload` links carry it too, as in Rails. Turbo
  Drive gives re-run inline `<body>` scripts the nonce from `<meta
  name="csp-nonce">` (`csp_meta_tag`) after a page swap. The development
  CSP check no longer mistakes `<script`/`style=` text inside inline
  JavaScript for markup.
- **`Saci::Job::Db.start_worker`.** The `:db` queue adapter has a
  built-in polling worker: one fiber claims due jobs into the free
  `concurrency` slots (`queues:` selects queues, default the configured
  ones), waits `poll_interval` (default 1s) when there is nothing to
  claim, wakes early for in-process enqueues and finished jobs,
  heartbeats every `heartbeat_interval` and prunes stale supervision rows
  at start. It registers a `Saci.on_shutdown` hook, so
  `listen_gracefully` stops it once requests have drained, giving running
  jobs up to `shutdown_timeout` (30s) before removing the process row.
  `stop_worker`, `worker`, `worker_running?` and `running_jobs` go with
  it. It is started explicitly, never by setting the adapter; `saci new`
  boot files start it when `Saci::Job.queue_adapter == :db` (and not for
  `saci routes --boot`). New process-wide shutdown hooks:
  `Saci.on_shutdown { ... }` /
  `Deploy::GracefulShutdown.on_shutdown`, run by every graceful shutdown
  after its own hooks.
- **`get "/"` inside a scope is the scope's path.**
  `r.scope(":locale") { |s| s.get "/", HomeController, :index }` now
  registers `/:locale` (it was `/:locale/`, so `/pt` was a 404), and
  `root` inside `namespace :admin` is `/admin` (was `/admin/`), as in
  Rails. `mount` joins prefixes the same way (an engine's root is
  `/blog`), relative paths get their separator (`get "posts"` under
  `/admin` is `/admin/posts`, it was `/adminposts`), and `saci routes`
  shows the same paths. A top-level `"/"` stays `/`. Requests still match
  exactly: `/pt/` does not match `/:locale`. New `Router.join_path`.
- **Named `around_action` filters may be public.** A block-taking method
  (`def with_locale(&)`, or any method that `yield`s) is no longer
  treated as a zero-argument action, so `around_action :with_locale` with
  a public `with_locale(&)` compiles (it failed with "is expected to be
  invoked with a block") in the defining controller, its subclasses and
  with `skip_around_action`.
- **CLI runners use the app's databases.** `saci runner`, `console`,
  `task`, `initializers`, `db:seed` and `db:seed:replant` connect through
  the new `Saci::Record.connect_app(env, default_url)`: a block
  registered with `Saci::Record.connect_with { |env| ... }` (from an
  initializer, for apps that connect through their own code), else
  `config/database.yml`, `DATABASE_URL`, then the `db/<app>_<env>.db`
  default. Without a block the connection opens on the first database
  lookup, so a seed file that connects by itself no longer creates an
  empty default database (and the runners no longer create `db/` up
  front). Like `runner`, `task` now loads `config/initializers/*` and
  `db:seed:replant` loads `config/environments/*` and
  `config/initializers/*`.

- **Per-database `db:version`, `db:migrate:status` and `db:schema:dump`.**
  They take `--database=NAME` (or `--database NAME`) like `db:migrate` /
  `db:rollback`, and each database is read against its own migrations:
  `db/migrate/` for primary, `db/<name>_migrate/` for a named database
  (`--all` reports every database, each with its own list). Without a
  flag they report on primary only, as before. A named database's URL is
  `DATABASE_URL_<NAME>`, falling back to the `<app>_<name>_<env>`
  convention. `db:schema:dump --database=NAME` writes that database alone
  to `db/<name>_schema.cr` (it connects through `DATABASE_URL_<NAME>`),
  and `db:schema:load --database=NAME` replays it.
  `Saci::DBTasks.target_names` now honors its `all` argument (it always
  returned every registered database), so `db:seed:replant` and the
  PostgreSQL/MySQL runners for `db:version`, `db:migrate:status` and
  `db:schema:cache:dump` no longer cover `DATABASE_URL_<NAME>` databases
  without `--all`.
- **Schema dump/load round-trips FTS5 virtual tables.** `Schema.dump` /
  `Schema.introspect` no longer treat SQLite virtual tables and their
  shadow tables (`<fts>_data`, `<fts>_idx`, …) as ordinary tables; loading
  a dump used to recreate `questions_fts` as a plain table and then abort
  on `questions_fts_idx` ("more than one primary key"). Shadow tables are
  skipped and each virtual table is dumped verbatim as its `CREATE
  VIRTUAL TABLE` statement plus the triggers that write to it (the FTS
  sync triggers) in a `SCHEMA_VIRTUAL_TABLES` constant, recreated by
  `Schema.load_virtual_tables` after the base tables (also for `--all`
  sections). New `Schema.virtual_tables(db)`; detection reuses
  `Introspection.sqlite_virtual_tables`. SQLite only: loading such a dump
  into PostgreSQL/MySQL skips the virtual tables with a warning.
- **`FTS.setup` no longer rebuilds on every call (and is deprecated).**
  When `<table>_fts` already exists with the same definition (columns,
  `tokenize:`, `external_content:`), its three sync triggers match and
  the index is in sync with the base table (same primary keys for an
  own-content index, a passing FTS5 `integrity-check` for external
  content), `Record::FTS.setup` only registers the columns: no DDL and no
  rebuild. Missing or changed triggers are recreated and the index
  rebuilt; a changed definition drops and recreates the index.
  `force: true` always rebuilds. `FTS.setup` is deprecated in the docs:
  use the `create_fts_table` migration helper plus `fts_search` instead.
- **`clean_database!` inside a transaction: self-references covered.**
  Specs now clean nullable and `NOT NULL` self-referencing
  `ON DELETE RESTRICT` rows inside an open SQLite transaction, with no
  nulling first: `PRAGMA defer_foreign_keys`, which `clean_database!`
  switches on there, also suspends SQLite's immediate `RESTRICT` check
  until commit. The docs no longer say such rows can fail. The caller's
  own `defer_foreign_keys` setting is kept.

- **`?foreign_keys=off` honored through `Record.connection=`.**
  `Saci::Record.connection = DB.open("sqlite3://...?foreign_keys=off")`
  no longer re-enables SQLite foreign keys: crystal-db's `DB::Database`
  does not keep its URL, so Saci now records it when the database is
  opened (`DB::Database#saci_uri`, set by every `DB.open`) and the
  default `PRAGMA foreign_keys=ON` skips databases whose own URL sets
  `foreign_keys` explicitly. A database built directly with
  `DB::Database.new` has no URI; opt out there with
  `Record.sqlite_foreign_keys = false`.

- **`model_enum` labels in hash conditions.** `where(status: :live)`,
  `where(status: "live")` and `where(status: [:draft, :live, 0])` map
  enum labels to their stored values (scalar `=` and array `IN`, mixed
  with raw values and `nil`). Applies everywhere hash conditions go
  through the query value mapping: `where`, `not`, `rewhere`,
  `find_by`/`find_by!` (model and scoped), `exists?(**)`, `count` on the
  resulting relation. Symbols must name a label; Strings may be a label or
  a stored value of a string-backed enum (labels win); other values pass
  through unchanged. An unknown label raises `ArgumentError`
  (`:archived is not a valid status for Post (valid: draft, live)`)
  instead of silently matching nothing. Labels are mapped before
  deterministic encryption.
- **Array hash conditions build `IN`.** `where(id: [1, 2, 3])` binds one
  `?` per element (`col IN (?, ?, ?)`) instead of raising in `to_db`;
  `nil` elements add `col IS NULL` (`(col IS NULL OR col IN (...))`), an
  empty array matches nothing (`1 = 0`), and `not(...)` negates the same
  way (`NOT IN`, `IS NOT NULL`). Elements convert like scalar values
  (including deterministic encryption). Applies to `where`, `rewhere`,
  `not`, `having`, grouped `where`, `exists?(**)`, `find_by` and scoped
  `update_all`/`delete_all`. `Array(String)` string-array columns still
  compare the whole array. Lists are not chunked, so very large arrays
  are bound by the adapter's bind-parameter limit. `not(**)` now also
  encrypts values for deterministic columns.
- **Scoped finders.** `Query#find_by` / `find_by!` and
  `Query#exists?(**conds)` chain on relations
  (`User.active.find_by(email: x)`), and `Model.find?(id)` returns nil
  instead of raising `RecordNotFound`.
- **`clean_database!` handles FTS5/virtual tables and foreign keys.**
  `Saci::Record.clean_database!` (and `clean_all!`, `db:clean`,
  `Saci::Testing.clean_database!`) no longer runs `DELETE` on SQLite
  virtual tables' shadow tables (`<fts>_data`, `<fts>_config`, …): wiping
  them destroyed the index, so every new connection failed with `vtable
  constructor failed: questions_fts` (a generated app with an FTS index
  failed its own `spec/app_spec.cr`). Base tables are emptied first (FTS
  sync triggers keep their indexes in step), then each virtual table
  through its module: `DELETE` for own-content FTS and R*Tree,
  `'rebuild'` for external-content FTS, `'delete-all'` for contentless
  FTS5. SQLite foreign keys are switched off on the cleaning connection
  and restored afterwards (deferred, deleting children first, inside an
  open transaction), so `RESTRICT` parents and self-references no longer
  fail. PostgreSQL uses one `TRUNCATE ... CASCADE` (sequences are not
  restarted, as before); MySQL deletes with `FOREIGN_KEY_CHECKS` off.
  `AUTOINCREMENT`/`AUTO_INCREMENT` counters are kept, as before. The
  virtual/shadow table detection is shared through
  `Introspection.sqlite_virtual_tables`.
- **`schema:check` respects `connects_to`.** `Saci::Record.check_schema!`
  only compares the models that live in the checked database (their
  `connects_to database:` name, inherited from an abstract base such as
  `PlatformRecord`; `"primary"` without one), so a multi-database app no
  longer reports every model as missing in the other databases.
  `has_and_belongs_to_many` join tables are known only in their owner's
  database. The database name is resolved from the registered connection;
  pass `database_name:` to override it.

## 0.10.0 — 2026-11-21

SQLite gets stricter and multi-database apps get real separation: each
database has its own migration set, SQLite foreign keys are enforced by
default, migrations run in a transaction with a foreign-key check, and
`create_table strict: true` opts into STRICT tables. Full-text search gains
FTS5 tokenizers, external content and a migration helper; `schema:check`
stops flagging virtual and join tables; CLI runners read
`config/database.yml` and load base classes first. Also in this release:
same-host Cable push, a tokenizing `views:check`, browser-driven system
tests with uploads and dialogs, and a generated API reference.

**Behavior change:** SQLite connections now run `PRAGMA foreign_keys=ON`
(opt out with `Saci::Record.sqlite_foreign_keys = false` or
`?foreign_keys=off` in the URL). A data migration that relied on cascades
to delete child rows now fails the foreign-key check instead. Existing
apps should run `saci app:update` to get the per-database `db/migrate.cr`.

- **Quieter `schema:check`.** SQLite virtual tables (FTS5, FTS3/4,
  R*Tree) and their shadow tables (`*_data`, `*_idx`, `*_config`,
  `*_docsize`, `*_content`, ...) no longer warn about a missing model, and
  neither do `has_and_belongs_to_many` join tables (explicit `join_table:`
  or the default derived name) declared on a checked model.
- **FTS5 tokenizers, external content and a migration helper.**
  `create_fts_table :posts, [:title, :body], tokenize: "...",
  external_content: true` creates `posts_fts` and its triggers in a
  migration, backfills existing rows once, and drops both on rollback
  (`drop_fts_table` for `up`/`down`). `tokenize:` passes an FTS5
  tokenizer such as `unicode61 remove_diacritics 2` for accent-insensitive
  search. With `external_content: true` the index reads text from the base
  table (`content=`/`content_rowid=`); its triggers use the FTS5
  `'delete'` command and `FTS.rebuild!` uses `'rebuild'`. `fts_search
  [:title, :body]` on the model enables `search_fts` without DDL or a
  rebuild, so booting no longer reindexes the table. `FTS.setup` keeps
  working and accepts the same `tokenize:`/`external_content:` options.
- **SQLite `STRICT` tables.** `create_table :x, strict: true` creates a
  SQLite `STRICT` table, which rejects values of the wrong storage class.
  Every logical type maps to `INTEGER`, `REAL`, `TEXT` or `BLOB`
  (`Migration.sqlite_strict_type`), so models round-trip unchanged.
  `add_column`, the SQLite table rebuild behind `change_column_null` and
  `change_column_default`, and `db:schema:dump`/`load` keep the flag.
  Off by default; PostgreSQL and MySQL ignore it.
- **Runners load base classes before app globs.** `saci runner`,
  `saci task` and the initializer check now require
  `models/application_record` (and the other `application_*` bases)
  before `src/<dir>/**`, like the boot file and `db/migrate.cr`, so a model
  sorting before it (`answer.cr`) no longer fails with
  `undefined constant ApplicationRecord`. Subdirectories load too.
- **Per-database migrations.** Named databases get their own migration
  set in `db/<name>_migrate/` (primary stays in `db/migrate/`). `saci
  generate migration X --database=NAME` writes there, `db/migrations.cr`
  gains a `SACI_<NAME>_MIGRATIONS` constant per database plus
  `SACI_MIGRATION_SETS`, and `db:migrate`/`db:rollback` take
  `--database=NAME`. `--all` now runs each database's own list instead of
  `SACI_MIGRATIONS` everywhere (regenerate `db/migrate.cr` with `saci
  app:update`). Single-database apps are unchanged.
- **SQLite foreign keys are enforced by default.** Saci-managed SQLite
  connections now run `PRAGMA foreign_keys=ON` on every pooled
  connection, so `foreign_key: true` constraints actually hold. Opt out
  with `Saci::Record.sqlite_foreign_keys = false` before connecting; an
  explicit `?foreign_keys=` in the URL always wins. SQLite migrations now
  run in a transaction (unless `disable_ddl_transaction!`) with foreign
  keys switched off on that connection and checked with
  `PRAGMA foreign_key_check` before commit, so rolling back a
  self-referencing `RESTRICT` table, or rebuilding a referenced table
  (`change_column_null`/`change_column_default`), no longer fails or
  cascades into child rows.
- **Same-host Cable push for SQLite and MySQL.** `Cable::DbServer` sends
  one loopback UDP wake datagram after each broadcast, so pollers in other
  processes on the same host fetch it immediately instead of waiting for
  `poll_interval` (250ms by default). It is on by default
  (`local_wake: true`); `wake_key:` namespaces the channel and derives a
  deterministic port, `wake_port:` pins it, and `local_wake: false` keeps
  polling only. Polling remains the fallback, so dropped datagrams, rows
  written by external tools and hosts that block loopback broadcast are
  still delivered. Uses only the stdlib `socket` module and is same host
  only; across machines use Redis or PostgreSQL `LISTEN/NOTIFY`.
- **`saci views:check` now tokenizes templates.** The linter reads ECR
  through `ECR::Lexer`, so multiline tags, `<%# %>` comments, `<%%`
  escapes and `<%- -%>` trim markers are handled like the compiler handles
  them; tags inside Crystal strings are still reported, and an unclosed
  tag becomes an issue instead of a crash. It also checks explicit
  `layout: "name"` options in templates and `src/controllers/**/*.cr`
  against `src/views/layouts/name.ecr`. Dynamic names (`"#{...}"`) and
  `layout: false` are skipped, and the implicit `application` layout is
  left alone.
- **Browser-driven system tests.** `Saci::SystemTest.serve(router)` boots
  the real stack and drives headless Chrome/Chromium through the DevTools
  protocol: `visit`, `fill_in`, `check`, `uncheck`, `choose`,
  `select_option`, `click_on`, `within`, `assert_text`,
  `assert_selector`, `screenshot` and `execute_script`. `saci generate
  system_test NAME` writes a `spec/system/` skeleton and
  `saci destroy system_test` removes it. Chrome comes from `CHROME_BIN` or
  the usual `google-chrome`/`chromium` commands; specs `pending!` when
  `SystemTest.available?` is false. No new shard or Node dependency.
- **Generated API reference.** `script/docs.sh` runs `crystal docs` into
  the gitignored `docs/api/`, and the new `docs` CI job rebuilds and
  uploads it. CLI command internals and spec-only testing plumbing are
  marked `:nodoc:` so the generated site describes the app-facing API.
- **System tests upload files and handle dialogs.** `attach_file` finds a
  file input by label, name, id or placeholder and sets it through the
  DevTools DOM domain, falling back to an in-page `DataTransfer` when a
  sandboxed browser cannot read the file path. Native JS dialogs are
  answered automatically so `alert`/`confirm`/`prompt` no longer hang
  `click_on`; `dismiss_dialog` and `accept_dialog` choose the response for
  the next dialog, and `last_dialog_message` exposes its text.
- **Fixed: CLI runners ignored `config/database.yml`.** `saci db:seed`,
  `saci runner`, `saci task`, `saci initializers`, the PG/MySQL `db:*`
  runners, `db:schema:dump` and the generated `db/schema.cr` now resolve
  the URL like `db/migrate.cr` (`config/database.yml`, then
  `DATABASE_URL`, then the default), so they use the database
  `db:migrate` migrated. `saci about`, `dbconsole` and the in-process
  SQLite `db:*` tasks read it too.

## 0.9.0 — 2026-11-21

The developer loop and the compiler-time tooling are the focus of this
release: `saci test` reuses its build, app specs write to
`log/test.log`, generators insert their routes and require the model,
`saci views:check` lints ECR, and `assigns` removes the ivar annotations
Crystal used to demand. Models gain attribute encryption; jobs get a
durable Redis adapter; storage signs S3 keys correctly and has a live
RustFS spec.

- **Attribute encryption.** `encrypts :ssn` stores a `String` column as
  an AES-256-GCM envelope and decrypts it on load, so in memory it holds
  plaintext. Every write uses a fresh IV. `encrypts :email,
  deterministic: true` derives the IV from the value instead, so
  `where`, `find_by` and uniqueness validations match; `downcase: true`
  lowercases the stored value. Keys come from
  `Saci::Record::Encryption.primary_key=`/`deterministic_key=`, then the
  credentials `record_encryption.primary_key`/`deterministic_key`, then
  `secret_key_base`. `previous_keys` keeps old keys readable during
  rotation, and saving a record re-encrypts it with the current ones. A
  value that does not decrypt raises `Encryption::DecryptionError`;
  `support_unencrypted_data = true` passes plaintext through while
  existing rows are migrated. `update_all`, `insert_all` and raw SQL
  bypass encryption.
- `MessageEncryptor.encrypt_and_sign` takes an optional `iv:` (12 bytes).
- **Redis queue adapter for jobs.** `Job.queue_adapter = :redis` stores
  jobs in Redis through the built-in RESP2 client (no new shard or link
  requirement). `Job::Redis.configure(url:, prefix:, concurrency:,
  lock_timeout:, queues:)` sets it up; `work_once`, `drain`,
  `pending_count`, `dead_jobs`, `retry_dead`, `drop_dead` and
  `prune_dead` match `Job::Db`. Every state change is a single Lua
  script, claims follow priority, then run time, then enqueue order, and
  `unique`, `retry_on`, batches, continuation checkpoints and
  `enqueue_after_transaction_commit` work as with `:db`.
  `Mailer#deliver_later(queue:)` uses the adapter directly too, and the
  job dashboard shows its pending and dead jobs.
- **Fixed: S3 keys with spaces, `+`, `=`, accents or other characters
  that need encoding failed.** `S3Service` sent the key unencoded and
  signed a path encoded differently from SigV4's rules, so the request
  was refused or the URL was invalid. Keys and query values are now
  percent-encoded the way SigV4 canonicalizes them, and requests go out
  with that exact path. `S3Service.encode_key` is public.
- `live/s3.sh` runs `live/s3_live_spec.cr` against RustFS in Docker, or
  against any S3 endpoint given in `S3_*` variables. CI runs it in the
  `live` job.
- **Fixed: Cable channels were tracked only through their streams.**
  A channel with no `stream_from` never received client messages, a
  channel with several streams only unsubscribed from one and ran
  `unsubscribed` once per stream on disconnect, and subscribing twice
  under one identifier created a duplicate channel. Channels are now
  tracked by identifier.
- **Fixed: clients that disconnected mid-response logged unhandled
  errors.** `HTTP::Server::ClientError` and closed responses are now
  treated as routine disconnects, and errors raised after headers were
  flushed report to `Saci.error_reporter` without attempting to rewrite
  the status line.
- **Faster `runner`, `console`, `task`, `ci` and `db:*` rebuilds.** These
  commands used to write their generated wrapper to a new file name on
  every run (`tmp/.saci-runner-<pid>-<random>.cr`). Crystal keys its
  object cache by the entry file's path, so every run recompiled the
  whole app and left another directory in `~/.cache/crystal`. Each
  command now builds from one fixed path (`tmp/.saci-runner.cr`,
  `tmp/.saci-task.cr`, `tmp/.saci-db-<task>.cr`, ...) and reuses the
  previous build's objects. On a freshly generated app, a repeated
  `saci runner -e` (and so each `console` line) drops from about 9s to
  about 4s. A lock file next to the source keeps concurrent commands from
  overwriting each other's wrapper while it compiles.
- **`saci test` reuses its build.** The suite compiles once into
  `tmp/.saci-test/specs`, and the binary is reused until a file in
  `src/`, `spec/`, `config/`, `db/` or `shard.yml`/`shard.lock` changes.
  Running one file, a directory or a `file:line` now only changes the
  `--location` filters and needs no compile. The runner keeps a fixed
  path, so the compiler cache is reused too, and per-run cache
  directories no longer pile up. `--watch` reruns the same selection
  after every change, and `--rebuild` forces a compile. Spec runner
  options (`--fail-fast`, `-e`, `--order`, `--tag`, `-v`, ...) go to the
  binary, and other options go to the compiler. The first run of a single
  file now compiles the whole suite.
- **`TestSession#sign_in_as(user)`.** It writes the session
  `Controller#login` would write and sends its cookie with the following
  requests. `TestSession` now has a `cookies` jar, plus `track_cookies`
  to keep `Set-Cookie` responses (`sign_in_as` turns it on) and
  `sign_out`.
- **Generated specs work with authentication.** `saci generate
  authentication` writes `spec/support/authentication_helper.cr`
  (`sign_in(app)`, `create_spec_user`) and requires it from
  `spec/spec_helper.cr`. Request specs generated afterwards call
  `sign_in(app)`, so they pass behind `require_login`. Existing specs need
  the line added by hand, and the generator says so.
- **Fixed: SQLite `-wal`/`-shm` files triggered rebuilds.** `saci serve
  --watch` now ignores them, as well as `.sqlite3` files and their
  journals.
- **`saci generate admin` and `scaffold_controller` now require the
  model to exist.** They stop before writing anything and name the
  missing `src/models/...` file and the `saci generate model` command.
  `admin` also resolves a plural name (`Posts`) to the existing model.
- **`saci views:check`.** Lints ECR templates (default `src/views`) for
  block helpers written as `<%= helper do %>` (they need `<% %>`), ECR
  tags inside Crystal string literals, and `render_partial`/`render
  partial:` targets that do not exist. It prints `file:line` for each
  issue and exits 1, so it can gate CI.
- **App specs write their logs to `log/test.log`.** In the test
  environment the spec hook appends Saci's text (or JSON) format to
  `log/test.log` instead of printing between the runner's dots.
  `saci new` now sets `APP_ENV=test` before loading
  `config/environments/*`, so the test settings apply under plain
  `crystal spec`, and `saci test` exports it for the spec binary.
  `LOG_LEVEL` still selects the level and `SACI_LOG_SETUP=0` keeps
  Crystal's backend.
- **`assigns` declares view-facing instance variables.** `assigns posts:
  [] of Post, post: Post.new` gives each slot a typed class-body default,
  so actions can assign `@posts`/`@post` without Crystal making them
  nilable. `assigns current_user : User?` declares a nilable slot. Generated
  admin and scaffold_controller controllers use it, and COMING_FROM_RAILS
  documents the inference rules. Assigning from an action only sets a slot
  declared in the class body.
- **Generators insert their routes into the router.** `saci generate
  controller`, `scaffold`, `scaffold_controller`, `admin`, `resource` and
  `authentication` write into the app's `Router.new.draw` block (or
  `src/routes.cr` when present), reuse an existing `/admin` namespace,
  respect the block variable (`|r|` or `|router|`) and never duplicate a
  route on rerun. Resource routes use `only:` matching the actions each
  generator wrote (no phantom `new`/`create`), and `saci routes` expands
  the `Routes.draw_*` helper. `--no-route` skips the insertion,
  `--pretend` shows the lines, and apps without a draw block still get
  the old copy-paste hint. `saci destroy` removes the lines it added.
  Route insertion also exposed
  and fixed the generated authentication controllers' untyped/nilable
  `@token`, `@user` and `@error` slots.

## 0.8.0 — 2026-11-14

Models gain single-table inheritance and `default_scope`/`unscoped`.
Storage ships image variant processors (vips, ImageMagick) with PDF and
video previews, and the PostgreSQL Cable adapter can push broadcasts
with `LISTEN/NOTIFY` instead of waiting for the next poll. Specs keep
Saci's log format.

- **Fixed: specs switched to Crystal's log format halfway through.**
  `crystal spec` resets logging right before the examples run, so log
  lines printed during the examples lost Saci's format. Saci now
  reinstalls its backend before the suite. Specs stay quiet unless
  `LOG_LEVEL` is set, and `SACI_LOG_SETUP=0` still keeps Crystal's
  backend. `Saci.setup_logging` takes a `default_level:`.
- **PostgreSQL `LISTEN/NOTIFY` for Cable.** `Cable::PostgresServer`
  accepts `listen_notify: true` once the app requires `pg` and
  `saci/cable_pg`. Each broadcast runs `pg_notify` after its INSERT, and a
  listener connection wakes the peers' pollers, so cross-process delivery
  no longer waits for the poll interval. In this mode the poll interval
  defaults to 5 seconds and only acts as a safety net. The listener
  reconnects with backoff when its connection drops, and also when its
  own pings (every `listen_heartbeat`, 10 seconds by default) stop
  arriving. `DbServer#wake` triggers an immediate poll. Without
  `saci/cable_pg`, `listen_notify: true` still raises, and the error now
  names the requires to add.
- **Image variants and previews work out of the box.**
  `Storage::Processors::Vips` (`vipsthumbnail`) and
  `Storage::Processors::ImageMagick` (`magick`/`convert`) handle
  `resize_to_limit`, `resize_to_fit`, `resize_to_fill`, `format:`,
  `quality:` and `strip:`. `Storage::Processors.detect` picks whichever
  is installed. Previews render the first page of a PDF (`pdftoppm`) or
  the first frame of an MP4/WebM (`ffmpeg`) as PNG, and take the same
  options: `blob.preview(resize_to_limit: [400, 400])`. The tools run as
  child processes. Each one gets its input format named explicitly,
  sniffed from the bytes. Images over `max_pixels` are refused and each
  command has a `timeout`. Install one with
  `Storage.variant_processor = Storage::Processors::Vips.new`.
- **Fixed: every `variant(...).url` call processed and uploaded a new
  blob.** A variant is now stored under a key derived from the original's
  key and its options. The next request, from any process, finds it and
  skips processing. `Blob#purge` also deletes the original's variants.
  The order of options no longer changes the variant's filename.
- Variants that change the format (`format: "webp"`, or a preview of a
  PDF) get the new content type and file extension. `Variant::Processor`
  has three new methods with defaults: `output_content_type`, `variable?`
  and `previewable?`. Attachments have `preview`, `variable?` and
  `previewable?`, and so does `Blob`. Variant blobs now record their
  dimensions in `metadata`.
- **`default_scope` and `unscoped`.** `default_scope { where(deleted_at:
  nil) }` applies to every query on the model (`find`, `count`, `where`
  chains, scopes, association queries); several combine, and subclasses
  inherit them. `Model.unscoped` returns a query without them, and
  `Model.unscoped { ... }` turns them off for that model inside the
  block, on the current fiber. `unscope(:where)` drops their conditions.
  Uniqueness validations and `reload` ignore the default scope, as in
  Rails.
- **Single-table inheritance.** Subclassing a model whose table has a
  `type` column (`class Car < Vehicle`) makes the subclass share the
  table. It stores its class name in `type`, and its queries only return
  its own rows and its subclasses' rows (`WHERE type IN (...)`). The base
  class sees every row and loads each one as the class `type` names,
  with the columns subclasses declare. A `type` that names no loaded
  subclass raises `Saci::Record::SubclassNotFound`. `inheritance_column
  :kind` uses another column, and `inheritance_column nil` keeps a
  `type` column as plain data. Uniqueness validations check the whole
  table. Models whose table has no `type` column behave as before. If an
  app subclasses a model that has a `type` column and gives the subclass
  its own table, add `inheritance_column nil` to the parent.

## 0.7.0 — 2026-11-14

Models get the rest of the Rails callback chain, `throw_abort` to halt
it, and a chainable `scope` macro. Every generator's output now
compiles, passes its own specs and is formatted, and `form_with` takes
ECR blocks. Read the callback entries before upgrading:
`after_commit on: :update` no longer runs after `destroy`, and
timestamps are set after `before_create`/`before_update`.

- **More model callbacks.** `before_create`, `before_update`,
  `after_update`, `before_destroy` and `around_save`, `around_create`,
  `around_update`, `around_destroy` join the existing ones and run in
  Rails order. `around_*` takes method names that `yield` or a
  `|record, proceed|` block. `after_commit` accepts `on: :destroy`.
- **Halting callbacks.** `throw_abort` (Rails `throw :abort`) in
  `before_validation`, any `before_*` callback, or an `around_*` one
  before it yields stops the save or destroy without writing: `save` and
  `destroy` return false, `save!` raises `RecordNotSaved` and `destroy!`
  raises `RecordNotDestroyed`. An `around_*` callback that never yields
  halts the same way, and `halted?` tells a halt from a validation
  failure. `before_destroy` runs before `dependent:` cleanup, so a halt
  keeps the children.
- **`scope` macro.** `scope :published, -> { where(published: true) }`
  defines `Post.published` and a chainable `Query#published`, so
  `Post.where(...).published`, `author.posts.published` and scopes
  calling other scopes work. Arguments need types
  (`->(id : Int64) { ... }`); a body that returns nil leaves the query
  unchanged; a name that would shadow a `Query` method is a compile
  error.
- **Fixed: `after_commit on: :update` callbacks also ran after
  `destroy`.** They now run only after updates; use `on: :destroy` for
  destroys.
- Timestamps are now set after `before_create`/`before_update`, as in
  Rails.
- **Fixed: `saci generate authentication` wrote views that did not
  compile.** ECR has no `<%= helper do %>` tag. `form_with` now takes an
  ECR block written with `<% %>` and puts the form into the page:
  `<% form_with("/login") do |f| %> … <% end %>`. A block that returns
  the fields as a String still works with `<%= %>`. The scaffold, admin
  and password views use the new form.
- **Fixed: generated code that did not compile or failed its own
  specs.** `scaffold_controller` and `admin` controllers now declare
  typed defaults for their instance variables. `admin` controllers under
  `src/controllers/admin/` are loaded, because the entrypoint,
  `spec/spec_helper.cr` and `db/migrate.cr` now use recursive `**`
  globs. The `db:*` runners load `application_record.cr` before the
  other models. Migration and controller-spec templates are indented the
  way `crystal tool format` expects, and every generated file ends with a
  newline.
- `render_template` treats a name with a slash (`"shared/feed"` or
  `:"admin/posts/index"`) as a path from `src/views/`, as in Rails. Bare
  names stay relative to the controller.
- `saci generate authentication` keeps the stock `HomeController` and
  `HealthController` public with `allow_unauthenticated_access`, so the
  welcome page and the `/up` probe are not redirected to `/login`.
  Edited controllers get a note instead, and `saci destroy
  authentication` restores the stock files.
- A smoke spec (`SACI_SMOKE=1 crystal spec
  spec/generated_app_smoke_spec.cr`, CI job `smoke`) generates an app,
  runs every generator, then checks that the app is formatted, compiles
  and passes its own specs.

## 0.6.2 — 2026-11-14

App code can drop the `Saci::` prefix, the generators lean on
`Application*` base classes, and the CLI shows progress while it
compiles. The repository now passes `crystal tool format --check`, and
CI enforces it.

- **Framework types without the `Saci::` prefix.** `require "saci"` now
  includes `Saci` at the top level, so app code can write
  `class PostsController < Controller`, `rescue Record::RecordNotFound` or
  `TestSession.serve(router)`. Top-level names from the app or the stdlib
  still win (an app `Session` model stays the app's, `Time` and `DB` are
  the stdlib/crystal-db ones), and the full `Saci::` path keeps working.
  Compile with `-Dsaci_namespaced` to turn the include off.
- `saci new` generates `ApplicationJob`, `ApplicationMailer` and
  `ApplicationChannel`, and `saci generate job/mailer/channel` (and the
  authentication mailer) subclass them, creating the base file in older
  apps. Base classes, `config/`, `spec/spec_helper.cr` and `db/migrate.cr`
  keep the prefix; generated models, controllers, jobs, mailers,
  channels, migrations, specs and routes use the short names. Apps whose
  installed Saci predates the include still get prefixed code.
- **Fixed: generated apps failed to compile when a model, controller, job,
  mailer or channel sorted before its base class** (`account.cr`,
  `admin_controller.cr`). The entrypoint, `spec/spec_helper.cr` and
  `db/migrate.cr` now require the `application_*` files before the globs.
  Existing apps can add the same requires.
- The CLI shows a progress line while it compiles: `serve` (and each
  `--watch` rebuild), `test`, `runner`, `console`, `routes --boot`,
  `db:migrate` and the other `db:*` commands print `⠹ Compiling …` with
  the elapsed time, then `✓ Compiled … in 11.8s` or `✗ … failed`, with the
  compiler output right below. It animates only on a terminal
  (`SACI_SPINNER=0|1` overrides; `CI` and `TERM=dumb` turn it off).
  These commands now build with `crystal build` and run the binary
  (`saci test` builds what `crystal spec` would, `file:line` filters
  included) instead of `crystal run`, and no longer print the full
  compiler command line.

## 0.6.1 — 2026-11-14

- **Fixed: `HEAD` requests returned 404.** A `HEAD` with no route of its
  own now runs the `GET` route, as in Rails, and the new
  `Middleware::Head` (first in the stack) sends that route's headers,
  including `Content-Length`, without the body. Crystal's server writes
  the body even for `HEAD`, which would also desync keep-alive
  connections. Uptime monitors and crawlers that probe with `HEAD` now get
  the page's real status.

## 0.6.0 — 2026-11-14

Fixes from building and deploying a real app with Saci (phvsz.com), plus
adaptive GC pacing, Cable and router throughput work, and safer threading.
Read the behavior changes before upgrading an app that runs behind a proxy.

### Behavior changes

- `saci serve` and `Application#listen` / `#listen_gracefully` no longer
  stop when the port is taken: they bind the next free port (up to 100
  tries) and print which one they picked.
- Saci installs its own log backend when required. Text lines start with
  the local time as `2026/11/14 03:15:02.494236`, have colored severities
  on a terminal (`NO_COLOR` / `SACI_LOG_COLOR` control it), and every SQL
  statement is logged with its duration (`Saci.log_queries = false` or
  `SACI_LOG_QUERIES=0` turns that off). `SACI_LOG_SETUP=0` keeps Crystal's
  default backend.
- `JsonLogFormatter` lines carry microsecond timestamps and the entry's
  data fields (`duration_ms`, `adapter` on query lines).

- **Security: `Throttle.client_ip` no longer reads `X-Forwarded-For`.** It
  returns the address `Middleware::RemoteIp` resolved, which honors the
  header only from `config.trusted_proxies`. Before, any client could send
  a new address in the header on every request and get past rate limits.
  Apps behind a proxy or CDN that is not listed in `trusted_proxies` now
  see the proxy's address for every request, so add its ranges there.
- The CSRF cookie is set only when a page asks for a token, not on every
  GET. It is now `HttpOnly` and, on HTTPS requests or with `force_ssl` /
  `assume_ssl`, `Secure`.
- `Static` sends `Cache-Control: no-cache` in development and test and
  `public, max-age=3600` elsewhere, unless `cache_control` is set.
  Fingerprinted files get `public, max-age=31536000, immutable`.
- Unknown routes render `public/404.html` (or a built-in HTML page) for
  browsers instead of JSON, and the production exceptions app uses the
  app's `public/<status>.html` pages.
- `saci new` depends on Saci from GitHub (`version: ~> 0.5.0`) instead of
  an absolute `path:`. `--saci-path PATH` keeps the local checkout.

### Added

- `saci assets:precompile` / `assets:clobber` (`Saci::Assets.precompile`,
  `Saci::Assets.clobber`) and `Middleware::DevAssets`, which serves
  `src/assets` under `/assets/` in development.
- Development warnings for markup the response's CSP blocks (inline
  styles and scripts, `style` attributes, `on*` handlers, other hosts such
  as Google Fonts), logged once per path.
- `saci routes --boot`, which prints the routes the compiled app actually
  draws, including those drawn in loops.
- `saci credentials:set` / `credentials:get` / `credentials:unset` and
  `Saci::Credentials.set` / `unset`.
- `http_basic_authenticate_with credentials: "key"`. Nil or empty
  credentials deny every request.
- `attach(..., public:)`, and `DiskService.new(public: true)` now applies
  to attachments.
- I18n keys for `paginate_nav` labels (`saci.pagination.*`).
- `Middleware::RemoteIp::PRIVATE_NETWORKS`.
- Adaptive GC pacing under a memory budget: `SACI_MEMORY_LIMIT` (whole
  resident set) or `SACI_GC_HEAP_LIMIT` (GC heap only) picks Boehm's
  free-space divisor, and the bytes allocated between collections, from
  the live heap.
- `saci serve --host` with no value exposes the app on the local network
  and prints the network URLs (not inside containers).
- `serve --watch` also watches path dependencies.
- Cable connections expose the handshake request, cookies and session.

### Performance

- Cable: each broadcast is encoded once for all subscribers, remote
  broadcasts without local listeners are not decoded, Redis uses one
  channel per stream with pipelined publishes, frame workers are bounded,
  and idle sockets and connection stacks are trimmed.
- Router: routes are indexed by method and idle per-request work is
  skipped. `Static` skips the filesystem for paths outside the public
  root.
- Smaller per-socket and WebSocket buffers; memoized cookie key
  derivation and verified encrypted cookies.

### Fixed

- `content_for` and `capture` with ECR blocks wrote the block's markup to
  the page instead of the slot.
- Length and numericality validation messages showed the constant's name
  (`maximum is NICKNAME_MAX characters`) instead of its value.
- `db:schema:check` warned about framework models (`Saci::*`) and their
  `saci_*` tables in apps that do not use them.
- The database pool could hand one connection to two threads under
  `-Dexecution_context`.
- `saci runner` loads services and initializers.
- The GC tuner subtracted memory unmapped to the OS twice and could raise
  `OverflowError` while sampling the heap.
- Generated Dockerfile: builds with SQLite, installs from `shard.lock`,
  precompiles assets, runs on the Crystal image's Ubuntu release (the
  older base could not start the binaries), and copies the encrypted
  credentials. `config/deploy.yml` declares named volumes and passes
  `RAILS_MASTER_KEY`; `.kamal/secrets` reads it from `config/master.key`.
- Generated apps ship a layout with a viewport and stylesheet tag,
  `src/assets/application.css`, and initializers for the CSP and trusted
  proxies.

## 0.5.0 — 2026-10-21

The largest release so far. It covers most of the surface a Rails
developer expects day to day: configuration and middleware, named routes,
a much deeper ORM, frontend tooling, inbound email, storage attachments,
GraphQL, office documents, a testing kit, and deployment scaffolding.
Verified against SQLite and live PostgreSQL 16, MySQL 8.0 and Redis 7,
both single-threaded and with `-Dexecution_context`.

- **Core**: fixed the invalid `shard.yml` generated by
  `saci new --db=postgres|mysql`; dirty tracking (`changed?`/`changes`/
  `previous_changes`/`saved_changes`/`*_changed?`); exact BigDecimal-backed `Decimal` (`TEXT_DECIMAL` on SQLite,
  real `NUMERIC`/`DECIMAL` on PG/MySQL); configurable middleware stack with
  `use`/`insert_before`/`insert_after`/`swap`/`delete`; CORS; named route
  helpers (`Saci::Routes.define` compile-time `posts_path`, runtime
  `path_for`/`url_for`); initializer lifecycle (`before_configuration`,
  `to_prepare`, `after_initialize`, `reload!`); central `Saci::Configuration`.
- **HTTP**: host authorization, trusted-proxy `RemoteIp`, static `public/`
  serving (ETag/304/traversal guards), gzip, built-in `/up`, request body
  limits, exceptions app + production error pages, SSL/assume-SSL options,
  `X-Request-Id`/request tags, error reporter.
- **ORM**: `insert_all`/`upsert_all`/`insert_all!`, `find_in_batches`/
  `in_batches`, `merge`/`rewhere`/`unscope`/`none`/`left_joins`/
  `find_or_create_by`/`find_sole_by`/`pick`/`in_order_of`/`ids`/predicates/
  ordinals/`explain`, `define_finders`, MySQL dialect helpers; model enum
  (`model_enum`), validator objects, `length: {is:}`, dynamic inclusion,
  timestamps honoring explicit assignment, `update_attribute`/`update_column`/
  `increment!`/`decrement!`/`toggle!`/`destroy!`; nested attributes
  (`accepts_nested_attributes_for`), pessimistic (`lock!`/`with_lock`/
  isolation transactions) and optimistic (`lock_version`/`StaleObjectError`)
  locking, `no_touching`, `has_one :through`, through-association preloading
  (including polymorphic sources), autosave associations, and HABTM.
- **Migrations**: `execute`/`reversible`/`change_table`/`revert`/
  `disable_ddl_transaction!`; `change_column_null/default`, `remove_columns`,
  `add_reference`, join tables, timestamps; idempotent DDL; concurrent
  indexes/check constraints/views; introspection (`table_exists?`,
  `columns`, `indexes`, `foreign_keys`, …); UUIDs and native PG types
  (`hstore`, `inet`, `cidr`, `macaddr`, `interval`, `money`, `bit`, `point`,
  range, `xml`, `oid`, `bytea`); binary/generated columns.
- **Controllers**: `around_action`, `prepend_before_action`, `redirect_back`,
  open-redirect protection, HTTP basic/token auth, `allow_browser`, `render
  body:/file:/template:/action:/partial:` + `render_to_string`, parameter
  wrapping, `params.expect`, `rate_limit`, request host/subdomain helpers,
  `UploadedFile` API, `rescue_responses`.
- **Views/assets/frontend**: manifest+digest asset pipeline, importmap
  (`Saci::Importmap` + CLI), Turbo Drive and a minimal Stimulus loader
  (vendored JS), PWA manifest/service worker, asset tag helpers,
  `tag`/`content_tag`/`button_to`/`div_for`, `content_for`/`capture`,
  form tag/option/collection helpers, number/date/time/text/sanitize
  helpers, `link_to_if`/`mail_to`/`phone_to`, `dom_id`/`dom_class`, cache
  helpers, CSRF/CSP meta tags.
- **Security**: session store abstraction (cookie/memory/cache/DB),
  cookie serializers + rotations, masked/per-form CSRF tokens, CSP nonces,
  Permissions-Policy, HSTS/extra default headers, configurable dispatch
  defaults.
- **Routing**: compile-time named helpers for resources/nesting/namespaces/
  member/collection/shallow, runtime `path_for`/`url_for`, polymorphic
  path/url, `recognize_path`, mapper `concern`/`direct`/`resolve`/`mount`/
  `shallow`, route introspection, `model_name`.
- **Jobs**: callbacks + middleware, queue priority, unique jobs, batches,
  GlobalID args, continuations/checkpoints, `SKIP LOCKED` DB claiming,
  adapter registry, queue selectors.
- **Cable**: `stream_for`/`broadcasting_for`, `periodically`, identifiers,
  remote disconnect, test helpers, DB-backed adapter (polling), bounded
  writer fibers + backpressure.
- **Mail/storage/text**: mail attachments + inline MIME, callbacks,
  parameterized mailers, `deliver_later(wait:/queue:)`, SendGrid/Mailgun/
  Postmark/SES adapters, DKIM, mail test helpers; Action Mailbox (MIME
  parsing, routing, ingress, persistence, incineration); blob/attachment
  models + `has_one_attached`/`has_many_attached`, mirror/S3-signing service,
  direct uploads, metadata analysis, variants/previews interface, Action
  Text attachables.
- **Deploy/config**: `config/database.yml` + `Saci::ConfigFile` ENV
  interpolation, per-env `cache/queue/cable/recurring/storage/server` YAML,
  `ServerConfig`, graceful SIGTERM/SIGINT shutdown, Kamal 2 (`config/deploy.yml`,
  `.kamal/secrets`, `bin/kamal`), Thruster docs/wrapper, `--devcontainer`,
  environment doctor, generated `config/ci.cr`.
- **Data/API extras**: XLSX/PDF/CSV generation (`Saci::Office`, controller
  `send_xlsx`/`send_pdf`/`send_csv`); GraphQL schema/type DSL, parser,
  executor, mutations, introspection, batching, HTTP `/graphql` + GraphiQL.
- **Testing/support/auth**: fixtures, factories, transactional tests,
  mailer/job/cable assertions, time travel, `assert_changes`/`_difference`/
  `_queries`, `assert_select`, test DB lifecycle, parallel worker helper;
  time zones/DST, durations, inflections, core extensions, CurrentAttributes,
  I18n fallbacks/plurals/formats, notifications + structured/JSON logging,
  Rails 12-key filter parameters; password-reset tokens, JWT (HS256/384/512),
  TOTP; serializers, audit trail, policy DSL, Ransack-style search, OpenAPI
  skeleton.
- **CLI/scaffold**: Rails-like scaffold (`bin/*`, Dockerfile, CI, public
  error pages, test tree, runtime dirs, `/up`); `destroy` + auth/task/helper/
  resource/scaffold_controller/test generators; `lib/tasks` DSL; `db:prepare/
  setup/reset/version/migrate:status/fixtures:load/seed:replant/schema:cache:
  dump/test:prepare/create/drop`; `about/stats/notes/middleware/initializers/
  dbconsole/dev:cache/log:clear/tmp:clear/time:zones/restart/routes --grep`;
  `credentials:fetch`; local CI DSL; `app:update`.

See [ROADMAP.md](docs/roadmap.md) for what is still open.

## 0.4.0 — Metrics, schema snapshots, Redis fan-out

- Metrics endpoint (`Saci::Metrics`: request/status/route/job/cache counters,
  DB gauges; JSON + Prometheus; mountable controller).
- Schema snapshots (`db:schema:dump/load`, adapter-aware, byte-stable) +
  drift check (model registry, `check_schema!`, `db:schema:check`,
  post-migrate warnings).
- Redis Cable + throttle stores (vendored RESP2, fail-open, live-verified).
- `Saci::Cache` + fragment caching (record/collection keys, versions).
- Migration depth: foreign keys, renames, `change_column`, `references`,
  PG enums/arrays/precision.
- CLI: `routes`, `runner`, `console`, `db:seed`, `--pretend`/`--force`,
  staging scaffold; `Saci.staging?`, staging secret refusal.
- Mailer previews + RFC 2047 subjects; URL rotation + public-file mode.
- Production refuses to boot without `SECRET_KEY_BASE`.
- Live PostgreSQL/MySQL test harness (`live/`), with three adapter bugs fixed; CI services job.

## 0.3.0 — Auth helpers, pagination, cache

- Auth shelf: `has_secure_token` / `regenerate_x!`, `signed_id` /
  `find_signed` (purpose + expiry), `authenticate_by` (no-enumeration,
  timing parity); controller `login`/`logout`/`current_user`/`logged_in?`,
  `require_login` (redirect-target saving), `require_no_login`,
  `allow_unauthenticated_access`, `Saci::Auth.configure`, typed
  `memoize_current_user`.
- `Saci::Pagination` (`paginate` + `Page` + `paginate_nav`, clamped pages,
  per-page cap) and `saci g admin` (namespaced CRUD with search/sort/
  pagination views, deny-by-default admin gate, real-verb specs).
- `Saci::Cache` (Memory + Redis stores, namespaces, stampede-grace fetch,
  typed values) + view fragment caching (`cache` blocks, record/collection
  keys, `:vN` versions, fail-open).
- Migration depth: `references`, inline + standalone foreign keys
  (`on_delete` cascade/nullify/restrict), `rename_table/column`
  (auto-invert), `change_column` (PG `USING`, MySQL `MODIFY`, honest
  SQLite error + irreversible rollback).
- CLI: `routes` (static, no boot), `runner -e/file`, `console` (documented
  per-line recompile), `db:seed` (+ starter file in `saci new`).
- Redis Cable + throttle stores (vendored RESP2, zero new deps, fail-open,
  live-verified two-instance fan-out, `REDIS_URL` scaffold).
- Fixes: single-run validations via intermediate bases, same-controller
  filter halt, `RoutingError`→404, partial buffer scoping, PG jsonb reads,
  MySQL JSON→TEXT mapping + all-default inserts.

## 0.2.0 — Associations, callbacks, routing depth

Shaped by building a full link-aggregator application on top of the
framework:

- ORM: `has_one`, `has_many :through`, polymorphic `belongs_to` / `has_many
  as:`, model callbacks (`before_validation/save`, `after_save/create/commit/
  destroy`), case-insensitive uniqueness, inclusion/numericality/custom
  `validate`, `if:/unless:`, `select/distinct/group` + aggregates,
  `or`/`not`/range `where`, symbol + string `joins`, nested `includes`
  preloading, `upsert`/`update_columns`/`touch`/`touch_all`/`reset_counters`,
  `decimal/date/json` columns, `counter_cache` + `touch:` + full `dependent:`
  set (`destroy/delete_all/nullify/restrict_with_exception`).
- Web: route constraints, `member/collection`, nested resources, `new/edit`,
  optional segments, `(.:format)`, defaults, redirects, fallback, `~:user`
  prefix segments; `rescue_from`, `after_action` + skips, `respond_to`
  html/json/rss/xml, `render xml/status/template-status`; nested params
  (`require().permit(tags: [] of String)`), `dig/array/file` uploads;
  partial locals/collections, model forms + errors, markdown/pagination/RSS
  helpers; CSP defaults + escape hatch.
- Jobs/mailers/caching: FTS5 helper + triggers, file page-cache writer,
  per-key job concurrency limits, mailer layouts + `reply_to` + threading
  headers, multi-window throttles + login throttle.
- CLI: `add_index` generator, `db:migrate --all` + `clean_all!`, `new
  --db=postgres|mysql`, real verbs in generated request specs, CI workflow.

## 0.1.0 — Initial import

Router + Controller, SQLite ORM, CLI, Cable channels, I18n, CSRF/sessions,
jobs (`:async/:inline/:test/:db`), mailers (file/test/sendmail/SMTP),
ECR views, HTTP caching, throttle, disk storage, credentials, multidb,
PG/MySQL SQL adapters, and the Forem Lite example app.
