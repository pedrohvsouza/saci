# Saci

Saci is a full-stack web framework for [Crystal](https://crystal-lang.org).
It borrows the conventions and vocabulary of Ruby on Rails (MVC,
`resources` routing, Active Record-style models, migrations, jobs,
mailers, channels) and builds them on Crystal's stdlib `HTTP::Server`,
with compile-time code generation in place of runtime metaprogramming.

You get one shard and a single compiled binary. SQLite works out of the
box, PostgreSQL and MySQL are supported, and Redis is optional. Every
subsystem is built with the standard library: Saci vendors small
pure-Crystal implementations instead of linking extra C libraries.

```crystal
require "saci"

class PostsController < Controller
  def index
    render json: Post.where(published: true).order(created_at: :desc).limit(20).to_a
  end
end

router = Router.new.draw do |r|
  r.resources "posts", PostsController, only: [:index]
end

Application.new(router).listen(3000)
```

- [What's included](#whats-included)
- [Installation](#installation)
- [Quick start](#quick-start)
- [Framework names](#framework-names)
- [CLI](#cli)
- [Configuration and middleware](#configuration-and-middleware)
- [Routing](#routing)
- [Controllers](#controllers)
- [Models (`Saci::Record`)](#models-sacirecord)
- [Databases](#databases)
- [Schema snapshots and drift check](#schema-snapshots-and-drift-check)
- [Views](#views)
- [Frontend: Turbo, Stimulus, importmap](#frontend-turbo-stimulus-importmap)
- [Rich text](#rich-text)
- [WebSockets](#websockets)
- [Background jobs](#background-jobs)
- [Mailers](#mailers)
- [Inbound email](#inbound-email)
- [Storage and attachments](#storage-and-attachments)
- [Caching](#caching)
- [Rate limiting](#rate-limiting)
- [Security](#security)
- [Authorization, serializers, search, audit](#authorization-serializers-search-audit)
- [GraphQL](#graphql)
- [Spreadsheets, PDF and CSV](#spreadsheets-pdf-and-csv)
- [Localization and time zones](#localization-and-time-zones)
- [Logging and metrics](#logging-and-metrics)
- [Multithreading](#multithreading)
- [Environments, credentials, deployment](#environments-credentials-deployment)
- [Testing](#testing)
- [How Saci differs from Rails](#how-saci-differs-from-rails)
- [Developing Saci](#developing-saci)

## What's included

| Area | What you get |
|---|---|
| HTTP | Router with resources, namespaces, constraints and optional segments; named route helpers; controllers with filters, `rescue_from`, `respond_to`; a configurable middleware stack (CORS, host authorization, trusted proxies, static files, gzip, `/up`, body limits) |
| Data | `Saci::Record` ORM for SQLite, PostgreSQL and MySQL: associations, validations, callbacks, dirty tracking, exact decimals, enums, nested attributes, locking, bulk writes, migrations, introspection, schema snapshots, full-text search (PostgreSQL `tsvector`, SQLite FTS5), pgvector; optional PostGIS module (`saci/geo`) |
| Views | ECR templates, layouts, partials, form builders, asset pipeline with fingerprinting, fragment caching, Turbo Frames/Streams, Turbo Drive, Stimulus, importmap, PWA assets |
| Background | Jobs (`:async`, `:inline`, `:test`, durable `:db`) with retries, priorities, uniqueness, batches and continuations; recurring jobs (cron); dashboard |
| Messaging | Mailers (SMTP, sendmail, SendGrid, Mailgun, Postmark, SES, DKIM, attachments, previews); inbound email (mailboxes, routing, ingress) |
| Realtime | ActionCable-compatible WebSocket channels, with in-process, Redis or database fan-out |
| Security | CSRF, CSP with nonces, secure headers, signed and encrypted cookies, pluggable session stores, `has_secure_password`, auth helpers, signed IDs, JWT, TOTP 2FA, rate limiting, encrypted credentials |
| Extras | Storage with signed URLs, blobs, attachments, direct uploads and S3; rich text; GraphQL; XLSX/PDF/CSV; serializers; policies; search; audit trail; I18n; time zones; metrics; structured logging |
| Tooling | `saci` CLI (new app scaffold, generators, `db:*` tasks, routes, runner, console, hot reload, credentials, local CI) and a testing kit (fixtures, factories, transactional tests, assertions, time travel, `assert_select`, browser system tests) |

## Installation

Requirements:

- Crystal >= 1.0.0 (developed against 1.22)
- `libpcre2`, `libssl`, `libgc` and `zlib` available to the linker

Build the CLI from a checkout:

```sh
git clone https://github.com/pedrohvsouza/saci.git
cd saci
shards install
shards build saci      # -> bin/saci
```

Or add Saci to an existing shard:

```yaml
dependencies:
  saci:
    github: pedrohvsouza/saci
```

`saci new` writes a `path:` dependency pointing at the checkout the CLI was
built from, so freshly generated apps compile right away.

## Quick start

```sh
saci new blog                     # --db=postgres|mysql, --geo, --devcontainer
cd blog
saci generate scaffold Post title:string body:text published:boolean
saci db:migrate
saci serve --watch                # http://127.0.0.1:3000
```

The generated app is a regular Crystal project:

```text
blog/
  src/blog.cr                 # entrypoint: requires, configuration, routes, listen
  src/controllers/            # ApplicationController + your controllers
  src/models/                 # ApplicationRecord + your models
  src/jobs/ src/mailers/ src/channels/  # ApplicationJob, ApplicationMailer, ApplicationChannel
  src/views/                  # ECR templates and layouts
  config/                     # environments, initializers, database.yml, credentials
  db/migrate/ db/migrations.cr db/migrate.cr db/seed.cr
  spec/                       # model and request specs
  bin/                        # saci, ci, docker-entrypoint, kamal, ...
  public/ Dockerfile config/deploy.yml .github/workflows/
```

The repository also contains runnable examples:

```sh
crystal run examples/basic_app.cr          # JSON API
crystal run examples/record_example.cr     # ORM
crystal run examples/cable_example.cr      # WebSocket chat
crystal run examples/forem_lite_app.cr     # demo community app using most subsystems
```

## Framework names

Framework types live in the `Saci` module, and `require "saci"` includes
that module at the top level, so app code uses them without the prefix.
Module methods keep it, like `Rails.logger`:

```crystal
class Post < Record::Base                      # Saci::Record::Base
end

class PostsController < Controller             # Saci::Controller
  rescue_from Record::RecordNotFound do |_ex|
    Saci.logger.warn { "not found" }
    head :not_found
  end
end
```

Names your app defines at the top level win over Saci's: an app `Session`
model stays the app's, and `Time` and `DB` are always the stdlib and
crystal-db ones. The full `Saci::` path always works. Compile with
`-Dsaci_namespaced` to skip the include and keep every framework type
behind `Saci::`.

Generated apps follow Rails: the prefix appears once per kind, in the base
classes (`ApplicationRecord < Saci::Record::Base`, `ApplicationController`,
`ApplicationJob`, `ApplicationMailer`, `ApplicationChannel`), and in the
files under `config/`, `spec/spec_helper.cr` and `db/migrate.cr`. Those
files then still compile if the app adds a model named like a framework
type, such as `Session` or `Job`. Generated models, controllers, jobs,
mailers, channels, migrations, specs and routes use the short names.

## CLI

```sh
saci new NAME [--db=sqlite|postgres|mysql] [--geo] [--devcontainer] [--saci-path PATH] [--skip-git] [--skip-shards]
saci generate KIND NAME [fields...] [--pretend] [--force]
saci destroy KIND NAME
saci serve [--port 3000] [--host] [--watch] [--mt [--workers N]] [-- crystal flags]
saci test [spec paths|file:line] [--watch] [--rebuild] [--fail-fast ...] [-- crystal flags]
saci routes [--grep PATTERN] [--boot [-- crystal flags]]
saci views:check [PATH]
saci runner -e CODE | saci runner FILE [args]
saci console [-e CODE]
saci db:migrate [--all|--database=NAME] | db:rollback [STEPS] [--all|--database=NAME] | db:seed
saci db:prepare | db:setup | db:reset | db:create | db:drop | db:version | db:migrate:status
saci db:schema:dump [--all|--database=NAME] | db:schema:load [--database=NAME] | db:schema:check [--all]
saci credentials:show | credentials:edit | credentials:keygen
saci credentials:get KEY | credentials:set KEY VALUE|--stdin | credentials:unset KEY
saci assets:precompile [--source DIR] [--output DIR] | assets:clobber
saci task NAME | task:list
saci importmap:install | importmap:pin | importmap:json
saci ci | app:update | secret | about | stats | notes | middleware | initializers
```

Generators: `model`, `controller`, `migration`, `scaffold`,
`scaffold_controller`, `resource`, `admin`, `authentication`, `otp`,
`channel`, `job`, `mailer`, `task`, `helper`, `test`, `integration_test`,
`system_test`, `benchmark`, `application_record`.

- Generators write the files, rebuild `db/migrations.cr` from
  `db/migrate/*.cr`, and insert the routes into the app's
  `Router.new.draw` block (or `src/routes.cr` when present), reusing an
  existing `/admin` namespace. They print the copy-paste hint only when
  no draw block is found, and `saci destroy` removes the inserted lines.
  Migration names starting with `AddIndex...` (or `--unique`) generate
  `add_index`.
- If a target file already exists with different content, the generator
  asks `overwrite? [y/n/a/q]` on a TTY. Piped input never blocks: EOF
  skips with a warning. Use `--force` in CI. `--pretend` shows what would
  be created, with a preview of each file, and writes nothing.
- `destroy` removes only files the matching generator owns. It prompts
  when a file differs from what the generator would produce now.
- `db:migrate` and `db:rollback` run the standalone `db/migrate.cr`
  runner, which loads the models but never boots the web server. `--all`
  also covers every named database registered through
  `DATABASE_URL_<NAME>`, and `--database=NAME` targets one named
  database. After each run the runner prints schema drift warnings.
  `db:version` and `db:migrate:status` take the same flags and read each
  database against its own migrations (`db/<name>_migrate/`); without
  either flag they report on primary only.
- `routes` parses the route DSL statically, with no compilation, and
  prints `VERB PATH -> Controller#action`. Routes drawn in loops or
  helper methods are invisible to that parse; `routes --boot` compiles
  the app and prints the router it actually builds (it sets
  `SACI_ROUTES_DUMP`, so the app prints its routes and exits before
  binding a port).
- `views:check` reads templates through Crystal's `ECR::Lexer`, so
  multiline tags, `<%# %>` comments, `<%%` escapes and `<%- -%>` trim
  markers are interpreted the same way the compiler interprets them. It
  flags block helpers written as `<%= helper do %>`, ECR tags inside
  Crystal string literals, `render_partial`/`render partial:` targets
  with no file, and explicit layouts (`layout: "admin"`) with no
  `src/views/layouts/admin.ecr`. When PATH is a `views` directory, layout
  options in the sibling `src/controllers/**/*.cr` are checked too.
  Dynamic names (`"#{...}"`) and `layout: false` are skipped; the
  implicit `application` layout is not checked. Each issue prints as
  `file:line` and the command exits 1, so it can gate CI (for example
  `Saci::CI.run "Views", "saci views:check"` in `config/ci.cr` where the
  `saci` binary is installed).
- When the port is taken, `serve` (before compiling) and
  `Application#listen` move on to the next free port and print which one
  they picked, instead of raising `Address already in use`.
- `saci new` depends on Saci from GitHub (`version: ~> X.Y.Z`), so the app
  builds on any machine and in Docker. `--saci-path PATH` uses a local
  checkout (`path:`) instead.
- `credentials:set` writes one dotted key without an editor
  (`saci credentials:set admin.password --stdin < secret.txt`), which
  works in scripts and CI. `credentials:get` prints one value;
  `credentials:unset` removes it.
- `assets:precompile` copies `src/assets` into `public/assets` with
  SHA-256 fingerprints plus a manifest, so `asset_path` returns digested
  URLs. `assets:clobber` removes only what it wrote.
- `runner` and `console` compile a temporary wrapper under `tmp/` with
  models, initializers and the database connection loaded. Crystal has
  no runtime eval, so `console` recompiles on every line. Put multi-line
  code in a file. The wrapper is always written to the same path
  (`tmp/.saci-runner.cr`), so each compile reuses the compiler's object
  cache from the previous one; the same goes for `task`, `ci` and the
  `db:*` commands.
- `serve --watch` polls the source tree, rebuilds with `crystal build` and
  restarts a single supervised binary. Build failures wait for the next
  save. Path dependencies (such as a local Saci checkout) are watched too.
- Every command that compiles (`serve`, `test`, `runner`, `console`,
  `routes --boot`, `db:*`) shows a progress line while the compiler runs
  (`⠹ Compiling app… 4.2s`, then `✓ Compiled app in 11.8s`) and prints
  the compiler's warnings or errors after it. The animation only runs on
  a terminal; pipes and CI get two plain lines. `SACI_SPINNER=0` turns it
  off, `SACI_SPINNER=1` forces it.
- `ci` runs the steps declared in `config/ci.cr` with `CI.step` and
  `CI.run`. `app:update` re-applies the scaffold, prompting before
  it changes any file you edited.
- Inside an app, commands read `shard.lock` and print a one-line warning
  on stderr when its `saci` version differs from the CLI's own version,
  suggesting the app's own CLI (`crystal run lib/saci/src/cli.cr -- ...`)
  or installing the locked version.

## Configuration and middleware

```crystal
Saci.configure do |config|
  config.hosts = ["example.com", "www.example.com"]
  config.trusted_proxies = ["10.0.0.0/8"]
  config.assume_ssl = true
  config.force_ssl = true
  config.max_request_body = 10.megabytes
  config.cors do |cors|
    cors.allowed_origins = ["https://app.example.com"]
  end

  config.middleware.use MyAuthHandler.new(secret: ENV["SECRET"])
  config.middleware.use TimingHandler, header: "X-Timing"
  config.middleware.insert_before Middleware::Static, RequestId.new
  config.middleware.delete Middleware::HostAuthorization
end
```

A middleware is a plain `HTTP::Handler`. Built-in handlers can be disabled
at runtime and still work as `insert_before` / `insert_after` / `swap`
targets. `saci middleware` prints the resolved chain. The built-in health
check (`config.healthcheck_path`, `/up` by default) answers only when the
router has no route for that path; an app route, such as the generated
`HealthController`, takes precedence.

With `force_ssl` on, plain-HTTP requests other than loopback hosts redirect
to HTTPS. `config.healthcheck_path` is excluded automatically, and
`ssl_options.redirect_exclude` adds more paths or a proc:

```crystal
Saci.configure do |config|
  config.ssl_options.redirect_exclude = ["/health", "/metrics"]
end
# or
config.ssl_options.redirect_exclude = ->(request : HTTP::Request) {
  request.path.starts_with?("/webhooks/")
}
```

Static files and `send_file` answer single byte ranges (`bytes=a-b`,
`bytes=a-`, `bytes=-n`) with `206 Partial Content` and `Content-Range`,
and ranges past the end with `416`. Both send `Accept-Ranges: bytes`, a
strong `ETag` and `Last-Modified`, and honor `If-Range` (a changed file
gets the whole body again). `HEAD` gets the headers `GET` would get.
Requests with several ranges get the whole file. This is what range
readers such as PMTiles need, so a `.pmtiles` archive in `public/` works
without a separate file server. The gzip middleware never compresses a
`206`; when it compresses a full response it drops `Accept-Ranges` and
makes the `ETag` weak. It also writes non-compressible bodies (binary
files, event streams) straight through instead of buffering them.

Content types come from `Saci::MimeTypes`, which adds `.geojson`
(`application/geo+json`), `.mvt` (`application/vnd.mapbox-vector-tile`)
and `.pmtiles` (`application/vnd.pmtiles`) to Crystal's list; register
more with `Saci::MimeTypes.register(".fgb", "application/vnd.flatgeobuf")`.
`send_file` uses it when you pass no `content_type:`. GeoJSON and vector
tiles are in the gzip middleware's default `content_types`. Fingerprinted
files get `public, max-age=31536000, immutable`; `digest_pattern` decides
which names count, e.g. tiles named with a short hash:

```crystal
config.public_file_server.digest_pattern = /-[0-9a-f]{8,}\.(pmtiles|mvt)\z/
```

Boot hooks:

```crystal
Initializers.before_configuration { Saci.log_level = :debug }
Initializers.to_prepare { }          # re-run on reload; keep it idempotent
Initializers.after_initialize { }    # once, after configuration
```

Generated apps load `config/initializers/*.cr` and
`config/environments/<APP_ENV>.cr`. Declarative YAML lives in `config/`
(`database.yml`, `cache.yml`, `queue.yml`, `cable.yml`, `storage.yml`,
`server.yml`). ERB-style `<%= ENV["X"] %>` tags in those files are
interpolated before parsing. Read them with
`Saci.config_for(:name)`.

## Routing

```crystal
router = Router.new.draw do |r|
  r.root HomeController, :index
  r.resources "posts", PostsController do |s|
    s.member { |m| m.post :upvote }          # POST /posts/:id/upvote
    s.collection { |c| c.get :search }       # GET  /posts/search
    s.resources "comments", CommentsController
  end
  r.resource "profile", ProfileController    # singular resource
  r.namespace :admin do |a|
    a.resources "posts", Admin::PostsController
  end
  r.get "/top(/:length(/page/:page))", StoriesController, :top
  r.get "/~:username", UsersController, :show
  r.constraints(id: /\d+/) { |c| c.get "/s/:id", StoriesController, :show }
  r.redirect("/u/:username", to: "/~%{username}", status: 301)
  r.get("/ping") { |ctx, _params| ctx.response.print("pong") }
  r.fallback ErrorsController, :not_found
end
```

- `resources` generates the seven REST actions (`only:` and `except:`
  filter them). Nested resources become `/posts/:post_id/comments`.
- Inside `scope`/`namespace`, `get "/"` (and `root`) is the scope's own
  path: `r.scope(":locale") { |s| s.get "/", HomeController, :index }`
  answers `/pt`. Paths match exactly, so `/pt/` is a different path and
  does not match.
  `shallow`, `concern`, `direct`, `resolve` and `mount` behave as in Rails.
- Segments can carry literal prefixes and suffixes (`/~:user`,
  `/avatars/:name.png`). Parenthesized groups such as `(.:format)` are
  optional. `*splat` captures the rest of the path.
- POST forms can tunnel PUT, PATCH and DELETE through a hidden `_method`
  parameter.

Named helpers come in two flavors. Compile-time helpers are generated from
the same DSL, so a typo is a compile error:

```crystal
Routes.define AppRoutes do |r|
  r.resources "posts", PostsController do |s|
    s.member { |m| m.post :upvote }
  end
end

AppRoutes.post_path(12)          # "/posts/12"
AppRoutes.edit_post_path(12)     # "/posts/12/edit"
AppRoutes.upvote_post_path(4)    # "/posts/4/upvote"
```

Runtime lookup works on any drawn router and from controllers and views:
`path_for(:post, 12)`, `url_for(...)`, `polymorphic_path(post)`,
`polymorphic_path([post, comment])`, `dom_id(post)`, and
`router.recognize_path("/posts/1")`.

## Controllers

```crystal
class PostsController < ApplicationController
  before_action :require_login, except: [:index, :show]
  around_action :with_timing
  rescue_from Record::RecordNotFound do |_ex|
    render json: {error: "not found"}, status: :not_found
  end

  def index
    respond_to do |f|
      f.html { render_template :index }
      f.json { render json: Post.all.to_a }
      f.rss { render xml: rss_feed(title: "Posts", link: "/posts", description: "latest", items: items) }
    end
  end

  def create
    post = Post.new(title: params["title"]?, body: params["body"]?)
    if post.save
      redirect_to path_for(:post, post.id)
    else
      render_template :new, status: 422
    end
  end

  private def with_timing(&)
    elapsed = Time.measure { yield }
    Saci.logger.info { "took #{elapsed}" }
  end
end
```

- Filters: `before_action`, `after_action`, `around_action`, the
  `prepend_*` variants and `skip_*_action`, all with `only:` / `except:`.
  A before filter that renders or redirects halts the chain.
- Rendering: `render json:/html:/text:/plain:/xml:/body:/file:`,
  `render_template`, `render_partial`, `render_to_string`, `head`,
  `redirect_to`, `redirect_back(fallback_location:)`, `send_file` and
  `send_data`. `status:` accepts integers or symbols (`:created`,
  `:unprocessable_content`, ...).
- `redirect_to` rejects cross-host URLs unless you pass
  `allow_other_host: true`.
- Params: path, query, JSON, form and multipart bodies are merged into one
  tree: `params.require(:post).permit(:title, tags: [] of String)`,
  `params.expect(...)`, `params.dig`, `params.array`, `params.file`.
  `wrap_parameters` nests JSON bodies under a root key.
- Raw body and webhooks: `request.raw_body` / `raw_body` returns the exact
  request body bytes buffered once before params parsing (within
  `config.max_request_body`). `verify_hmac_signature(header:, secret:,
  prefix: "sha256=", algorithm:)` checks a GitHub-style signature in
  constant time; `header:` can be a header name or its value, and
  `algorithm:` accepts an `OpenSSL::Algorithm`, symbol or name.
- HTTP auth: `authenticate_or_request_with_http_basic`,
  `authenticate_with_http_token`, `http_basic_authenticate_with`.
- Also available: `rate_limit to: 10, within: 1.minute`,
  `allow_browser versions: :modern`, request host helpers (`request.host`,
  `request.subdomain`, `request.ssl?`), and conditional GET (see
  [Caching](#caching)).
- Any public method that takes no arguments is an action. Keep helpers
  private or give them parameters (see
  [How Saci differs from Rails](#how-saci-differs-from-rails)).

## Models (`Saci::Record`)

```crystal
class CreatePosts < Record::Migration
  def change
    create_table :posts do |t|
      t.string :title, null: false
      t.decimal :price, precision: 10, scale: 2
      t.enum :status, values: ["draft", "published"]
      t.references :user, foreign_key: true
      t.timestamps
    end
    add_index :posts, :title
  end
end

class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column price : Decimal
  column status : String
  column user_id : Int64
  column tags : Array(String)
  column meta : JSON
  timestamps

  validates :title, presence: true, length: {maximum: 200}
  validates :title, uniqueness: {scope: :user_id, case_sensitive: false}
  validates :price, numericality: {greater_than_or_equal_to: 0}
  validate :title_is_fine, on: :create

  belongs_to :user, counter_cache: true, touch: true
  has_many :comments, dependent: :destroy
  has_many :taggings
  has_many :tags, through: :taggings
  has_one :moderation
  accepts_nested_attributes_for :comments, allow_destroy: true

  before_save :normalize
  after_commit :reindex, on: :create
end

post = Post.create!(title: "Hi")
post.title = "Hello"
post.changes                                   # {"title" => ["Hi", "Hello"]}
post.save
post.saved_change_to_title                     # ["Hi", "Hello"]

Post.where(status: "published").where("views > ?", 5).order(created_at: :desc).limit(10).to_a
Post.where(created_at: 1.day.ago..Time.utc).or(Post.where(pinned: true))
Post.all.not(user_id: nil).includes(:user).includes(comments: :user).to_a
Post.joins(:user).group(:user_id).count
Post.insert_all([{title: "a"}, {title: "b"}])
Post.upsert_all(rows, unique_by: :slug)
Post.find_each(batch_size: 500) { |p| ... }
Post.find_or_create_by(title: "x")
Post.where(status: "draft").pluck(:id)
Post.transaction(isolation: :serializable) { post.lock!; ... }
```

- **Types**: `Int16`, `Int32`, `Int64`, `Float32`, `Float64`, `String`,
  `Bool`, `Time`, `Bytes` and `UUID`, plus `Decimal` (exact,
  `BigDecimal`-backed), `Date`, `JSON` (with `<col>_json` helpers),
  `Array(String)`, `Array(Int32)`, `Array(Int64)`, `Array(Float64)` and
  `Hash(String, String)`. Every attribute is nilable. `model_enum status:
  {draft: 0, live: 1}` maps labels to stored values. Migrations also cover
  UUIDs, binary, generated and virtual columns, check constraints, views,
  and PostgreSQL native types (`hstore`, `inet`, `cidr`, ranges,
  `interval`, `money`, ...). See [UUIDs and other column
  types](#uuids-and-other-column-types) below.
- **Queries**: hash conditions take arrays (`where(id: [1, 2])` builds
  `IN (...)`, `nil` elements add `IS NULL`, `[]` matches nothing; `not`
  negates them), scoped `find_by`/`find_by!`/`exists?`
  (`User.active.find_by(email: x)`), nil-returning `find?(id)`,
  `select`, `distinct`, `group` with aggregates, `having`,
  `joins` (symbol or SQL), `left_joins`, `includes`/`preload` (batched,
  including through and polymorphic), `eager_load` (one query: an
  `INNER JOIN` that also reads the associated records), `merge`,
  `rewhere`, `unscope`,
  `none`, `in_order_of`, `sole`, `pick`, `ids`, `explain`, `in_batches`,
  `annotate`, `lock`.
- **Associations**: `belongs_to` (with `polymorphic:`, `counter_cache:`,
  `touch:`, `autosave:`), `has_many` / `has_one` (with `through:`, `as:`,
  and `dependent:` set to `:destroy`, `:delete_all`, `:nullify` or
  `:restrict_with_exception`), and `has_and_belongs_to_many`. Records
  loaded through a `has_many`/`has_one` (lazily or with `includes`) get
  their inverse `belongs_to` filled, so `post.comments.each(&.post)` runs
  no extra query. `size`, `empty?` and `any?` read loaded records first,
  then the owner's counter cache column, and only then run SQL.
- **Strict loading**: `Post.strict_loading`, `post.strict_loading!` and
  `strict_loading_by_default` make a lazy association load raise
  `StrictLoadingViolationError`; preloaded associations keep working.
  With `mode: :n_plus_one_only` only records loaded together with
  others raise.
- **Single-table inheritance**: subclasses of a model whose table has a
  `type` column share its table and only see their own rows
  (`inheritance_column :kind` picks another column).
- **Persistence**: `update_columns`, `update_column` and `touch` skip
  validations and callbacks. `upsert` runs no validations. `increment!`,
  `toggle!` and `destroy!` are available, and optimistic locking turns on
  when the table has a `lock_version` column.
- **Migrations**: `change` reverses automatically. Operations that cannot
  be reversed raise `IrreversibleMigration`; use `up`/`down` or
  `reversible` for those. Also available: `change_table`, `revert`,
  `execute`, `if_not_exists:`, `disable_ddl_transaction!` and
  `algorithm: :concurrently`.
- **Column types Saci does not model** keep their SQL type verbatim:
  `t.column :geom, sql_type: "geometry(MultiPolygon,4674)"` (also
  `add_column :t, :c, sql_type: "citext"`). `t.smallint`, `t.real`,
  `t.timestamptz` (time zone kept on PostgreSQL) and typed arrays have
  their own helpers: `t.array :scores, of: :integer` renders `INTEGER[]`
  (logical `:integer_array`; likewise `:bigint_array` and `:float_array`,
  other element types as `:array`) and JSON text off PostgreSQL.
- **Index options**: a string that is not a column name is an expression
  index on every adapter (`add_index :schools, "lower(name)"`). On
  PostgreSQL, `add_index`/`t.index` also take `using:` (`:gist`, `:gin`,
  `:brin`, `:hash`, `:spgist`, `:hnsw`, `:ivfflat`), `opclass:` (one
  operator class, or per column: `opclass: {name: :gin_trgm_ops}`),
  `include:` (covering columns) and `with:` (storage parameters, e.g.
  `with: "lists = 100"`); they raise on SQLite and MySQL.

  ```crystal
  add_index :sectors, :geom, using: :gist
  add_index :schools, :name, using: :gin, opclass: :gin_trgm_ops
  add_index :readings, :measured_at, using: :brin
  add_index :orders, :customer_id, include: [:total], where: "total > 0"
  ```
- **PostgreSQL schemas**: `create_schema :staging` / `drop_schema
  :staging, cascade: true` in migrations (PostgreSQL only). A dotted name
  is quoted part by part (`"staging.sectors"` → `"staging"."sectors"`), so
  `create_table "staging.sectors"`, `add_index "staging.sectors", ...`
  and `table_name "curated.sector_indicators"` (alias of `table`) on a
  model all work. Generated index and constraint names drop the dot
  (`index_staging_sectors_on_geom`).
- **SQLite `STRICT` tables**: SQLite accepts any value in any column
  unless the table is `STRICT`. `create_table :posts, strict: true` opts
  in: the wrong storage class raises instead of being stored. Columns are
  declared as `INTEGER` (integer, bigint, boolean, serial and references),
  `REAL` (float), `BLOB` (binary) or `TEXT` (everything else, including
  decimal, dates, JSON, UUIDs, enums and string arrays), so models read
  and write the same values as on a regular table. Rebuilds
  (`change_column_null`/`change_column_default`), `add_column` and schema
  snapshots keep the flag. It is off by default and ignored on PostgreSQL
  and MySQL, which already enforce column types.
- **Blind indexes**: `blind_index :national_id, key: :national_id_index,
  normalize: ->(v : String) { v.gsub(/\D/, "") }` keeps only an HMAC of
  the value in `national_id_bidx` (the clear value lives in memory and is
  never written). `where(national_id: "...")`, `find_by` and `exists?`
  query through the index. Keys come from `hmac_keys.<name>` in the
  credentials (see `Saci::Crypto.hmac_hex`). Stored values start with the
  key version (`v1:`); after adding a `v2` key, lookups match both
  versions and assigning the value again rewrites the row with `v2`.
  `t.blind_index :national_id` (or `add_blind_index`) creates the column
  with a unique index.
- **Full-text search**: in a migration, `create_fts_table :posts,
  [:title, :body]` creates an FTS5 virtual table with sync triggers and
  backfills it; rollback drops both. `tokenize: "unicode61
  remove_diacritics 2"` (or `"porter unicode61"`, `"trigram"`) picks the
  tokenizer and `external_content: true` reads text from `posts` instead
  of storing a copy. `fts_search [:title, :body]` in the model only
  registers the columns (no DDL, no rebuild), and
  `Post.search_fts("crystal")` returns a ranked, chainable query (SQLite
  only; `search_scope`, below, also covers PostgreSQL). `Record::FTS.setup(Post, [...])` is deprecated in favor of
  `create_fts_table` + `fts_search`; it still does it all at runtime, but
  only creates and rebuilds what is missing, changed or out of sync
  (`force: true` always rebuilds).
- **Raw SQL**: `Record.select_all(sql, args)` returns one
  `Hash(String, Value)` per row, `select_value` the first column of the
  first row, `select_values` the first column of every row and
  `select_rows` arrays of values, or typed tuples with
  `as: {String, Float64}` (named tuples with `as: {name: String}`).
  `Post.find_by_sql(sql, args)` loads models; columns the model does not
  declare are kept as extras (`post["distance"]`). All of them take `?`
  placeholders (as an array or as trailing arguments), run on the current
  connection (`connected_to` and open transactions apply, `db:` picks
  another handle) and are logged like every other query.

  ```crystal
  Record.select_rows("SELECT name, ST_Area(geom) FROM sectors WHERE city_id = ?", [id], as: {String, Float64})
  Record.select_value("SELECT ST_AsMVT(t, 'sectors') FROM (...) t", z, x, y).as(Bytes)
  Sector.find_by_sql("SELECT s.*, ST_Area(s.geom) AS area FROM sectors s WHERE s.city_id = ?", [id])
  ```
- **Bulk loads**: `Record.copy_from(table, columns, source)` streams an
  IO (`format: :csv`, `:text` or `:binary`, with `header:`,
  `delimiter:` and `null:` as in `COPY`) or an `Enumerable` of row
  arrays into PostgreSQL through `COPY ... FROM STDIN` and returns the
  row count. A server error or an exception raised while producing rows
  aborts the whole load. `Model.copy_from(rows)` (hashes, named tuples
  or positional rows with `columns:`) and `Model.copy_from(io, header:
  true)` convert values to the model's column types first (`"42"`, `"t"`,
  `"2024-05-01 10:00:00"`, enum labels), encrypt `encrypts` columns and
  fill timestamps. SQLite and MySQL have no `COPY`: there the rows go
  through multi-row `INSERT`s (`batch_size:`) in one transaction, and a
  raw IO is parsed in Crystal (values inserted as text, an empty CSV field
  or the `null:` string is `NULL`, no `:binary`).

  ```crystal
  File.open("db/raw/sectors.csv") { |io| Record.copy_from("raw_sectors", %w[code name population], io, header: true) }
  School.copy_from(rows.each.map { |r| {code: r[0], name: r[1]} }, columns: [:code, :name])
  ```
- **Read-only models and materialized views**: `read_only` in a model
  (typically one backed by a view) makes `save`, `update`,
  `update_columns`, `touch` and `destroy` raise `ReadOnlyRecord`;
  `Post.readonly.to_a` and `record.readonly!` do the same per record.
  On PostgreSQL, migrations get `create_materialized_view(name, sql,
  with_data: true)` (reversible), `drop_materialized_view` and
  `refresh_materialized_view(name, concurrently: false)`; at runtime use
  `Record.refresh_materialized_view(name)` or `Model.refresh_materialized_view`
  (`concurrently: true` keeps the view readable but needs a unique
  index, added with `add_index`). `Record.materialized_view_exists?` and
  `Record.materialized_views` introspect them, schema dumps keep them
  with their indexes (recreated after tables and views), and
  `check_schema!` compares a view-backed model with the view's columns.
  Materialized views raise `ArgumentError` on SQLite and MySQL.

  ```crystal
  create_materialized_view :sector_indicators, <<-SQL
    SELECT s.id AS sector_id, count(e.id) AS enrolled FROM sectors s LEFT JOIN enrollments e ON e.sector_id = s.id GROUP BY s.id
  SQL
  add_index :sector_indicators, :sector_id, unique: true

  class SectorIndicator < ApplicationRecord
    read_only
    column sector_id : Int64, primary: true
    column enrolled : Int64
  end

  SectorIndicator.refresh_materialized_view(concurrently: true)
  ```
- **Partitioned tables** (PostgreSQL): `create_table :readings,
  partition_by: {range: :measured_at}` (also `list:`, `hash:`, several
  columns or a raw `"RANGE (...)"` clause) creates a partitioned table;
  with `id: true` the primary key becomes `(id, measured_at)`, as
  PostgreSQL requires. `create_partition` takes `from:`/`to:` (upper bound
  exclusive; `Time`, numbers, strings, `:minvalue`/`:maxvalue`), `in:`,
  `modulus:`/`remainder:` or `default: true`, and `partition_by:` for
  sub-partitions; `detach_partition` (`concurrently:`) and
  `attach_partition` complete the set, and all three are reversible
  (`detach_partition` when its bounds are given). `Record.partitioned?`,
  `Record.partition_key` and `Record.partitions` introspect them; schema
  dumps keep the parent with its partitions, sub-partitions and
  partition-only indexes, and `clean_database!` empties them.
  `Record.create_time_partitions(:readings, every: :month, ahead: 3)`
  (also a migration helper) creates the current and next three monthly
  partitions (`readings_2026_12`, ...) and skips existing ones;
  `Recurring.maintain_partitions(:readings, ahead: 3)` runs it daily.
  When the `timescaledb` extension is installed, `create_hypertable(table,
  time_column, chunk_time_interval:)` is also available (it raises
  otherwise; hypertables are not part of schema dumps). On SQLite and
  MySQL these helpers raise `ArgumentError`.

  ```crystal
  create_table :readings, partition_by: {range: :measured_at} do |t|
    t.bigint :sensor_id, null: false
    t.float :value
    t.timestamptz :measured_at, null: false
    t.index [:sensor_id, :measured_at]
  end
  create_partition :readings, :readings_default, default: true
  create_time_partitions :readings, every: :month, ahead: 3

  Saci::Recurring.maintain_partitions(:readings, every: :month, ahead: 3) # in the app
  ```

### N+1 detection

`require "saci/n_plus_one"` adds a Bullet-style detector for development
and test: N+1 queries, eager loading nobody reads and per-record counts,
with the app call site and the fix to apply.

```crystal
Saci::NPlusOne.enable!(raise_errors: Saci.env.test?)
app.middleware.use(Saci::NPlusOne::Middleware.new) # footer on HTML pages
```

Requests, jobs, Cable channel actions and tasks are tracked once it is
enabled. See [docs/n_plus_one.md](docs/n_plus_one.md) for the spec
integration, allow lists and the hooks it is built on.

### UUIDs and other column types

```crystal
class CreateAccounts < Record::Migration
  def change
    create_table :accounts, id: :uuid do |t|  # gen_random_uuid() default on PostgreSQL
      t.string :name
      t.smallint :rank                         # Int16
      t.real :ratio                            # Float32
      t.integer_array :zones                   # Array(Int32); also bigint_array, float_array
      t.hstore :labels                         # Hash(String, String)
    end
    create_table :invoices, id: :uuid do |t|
      t.references :account, type: :uuid, foreign_key: true
    end
  end
end

class Account < ApplicationRecord
  column id : UUID, primary: true
  column name : String
  column rank : Int16
  column ratio : Float32
  column zones : Array(Int32)
  column labels : Hash(String, String)
  has_many :invoices
end

class Invoice < ApplicationRecord
  column id : UUID, primary: true
  column account_id : UUID
  belongs_to :account
end

account = Account.create!(name: "Acme")  # id assigned on insert
Account.find(params["id"])               # String ids are parsed; invalid ones are not found
Account.where(id: [a.id, b.id])
```

Storage per adapter:

| Model type             | PostgreSQL           | SQLite                         | MySQL      |
|------------------------|----------------------|--------------------------------|------------|
| `UUID`                 | `uuid`               | `TEXT`, canonical lowercase    | `CHAR(36)` |
| `Int16`                | `smallint`           | `INTEGER`                      | `SMALLINT` |
| `Float32`              | `real`               | `REAL`                         | `FLOAT`    |
| `Array(Int32/Int64/Float64)` | `integer[]`/`bigint[]`/`double precision[]` | JSON text | JSON text |
| `Hash(String, String)` | `hstore` (`enable_extension :hstore`) | JSON text   | JSON text  |

A `UUID` primary key left nil is filled on insert: by the column default
on PostgreSQL, by `UUID.v4` in the application on SQLite and MySQL (also
in `insert_all`/`upsert_all`). String values compared with a `UUID`
column (`find`, `where`, `find_by`) are parsed first, so case does not
matter. Fixtures for UUID tables get a stable id from the label
(`UUID.v5_oid(label)`) when the row has none, and `*_id` columns accept
UUID literals as well as labels. `hstore` NULL values are dropped on read.

Custom types: subclass `Saci::Record::Type(T)` and register it once at
boot. Conditions, dirty tracking, bulk inserts, fixtures and JSON all go
through the converter:

```crystal
record Money, cents : Int64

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

  def as_json(value : Money) : JSON::Any # optional, defaults to to_s
    JSON::Any.new(value.cents)
  end
end

Saci::Record.register_type(Money, MoneyType.new, migration_type: :money_cents)

class Product < ApplicationRecord
  column id : Int64, primary: true
  column price : Money                  # migration: t.column :price, :money_cents
end

Product.where(price: Money.new(1999))
```

`from_db` receives stored values and user input alike (form strings,
fixture values) and returns nil when it cannot convert. Override
`read(rs, adapter)` to decode a driver-specific object. A column whose
type is neither built in nor has a `Saci::Record::Type(T)` converter
(for `T` or one of its ancestors) fails to compile; a converter that is
defined but never registered raises `ArgumentError` on first use.
Serializer `attributes` that expose a custom value directly need the type
to define `to_json(JSON::Builder)`; `record.as_json`/`to_json` use the
converter.

### Full-text search

`search_scope` is one API for both databases: PostgreSQL `tsvector` on
PostgreSQL, an FTS5 index on SQLite.

```crystal
class AddBillSearch < Record::Migration
  def change
    # PostgreSQL: stored generated tsvector column `search_vector` + GIN index.
    # SQLite: FTS5 index `bills_fts` over title and body, kept in sync by triggers.
    add_search_index :bills, {title: "A", body: "B"}, config: "portuguese", unaccent: true
  end
end

class Bill < ApplicationRecord
  search_scope :search, against: {title: "A", body: "B"}, config: "portuguese",
    unaccent: true, prefix: true, column: :search_vector
end

Bill.search("creche municipal")              # best match first
Bill.where(status: "open").search("cre").limit(20)
bill.search_rank                             # Float64 (higher is better)

hit = Bill.search("educacao", highlight: :body).first
hit.search_highlight(:body)                  # "Vagas na <mark>Educação</mark> infantil"
```

- The query is user input. It is split into words, every word is quoted
  (no operator syntax reaches the database) and the words are combined
  with AND (`any_word: true` uses OR). `prefix: true` matches word
  prefixes. A blank query matches nothing.
- `against:` lists the searched columns, with weights `"A"` to `"D"`
  (a Hash or NamedTuple) or without (an Array). `config:` is the
  PostgreSQL text search configuration (default `"simple"`).
- `column:` points PostgreSQL at a stored `tsvector` column, which can
  use a GIN index. Without it the vector is computed from `against:` on
  every query.
- `unaccent: true` makes accents irrelevant. On PostgreSQL it uses the
  `<config>_unaccent` configuration (a copy of `config` whose word
  mappings run the `unaccent` dictionary first), which `add_search_index`,
  `t.tsvector ..., unaccent: true` and `create_unaccent_search_config
  :portuguese` create, with the `unaccent` extension, when missing.
  Stored vectors, queries and highlights all use it. On SQLite the index
  tokenizer folds accents (`unicode61 remove_diacritics 2`).
- Ranking: `ts_rank` (default) or `ts_rank_cd` (`ranked_by: :rank_cd`),
  with `normalization:`; SQLite uses `bm25` with the same weights.
- `highlight:` (a column or a list) selects an excerpt per column:
  `ts_headline` on PostgreSQL, `snippet` on SQLite. Tune it with
  `highlight: {max_words: 20, min_words: 5, max_fragments: 2}` on the
  scope. `search_highlight(:body, start: "<b>", stop: "</b>")` returns
  HTML-escaped text with the matches wrapped (`<mark>` by default).
- MySQL is not supported (the scope raises).

The PostgreSQL column can also be declared directly:

```crystal
create_table :bills do |t|
  t.string :title
  t.text :body
  t.tsvector :search_vector, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true
  t.index :search_vector, using: :gin
end
```

`t.tsvector` without `against:` is a plain `tsvector` column. Generated
columns do not need a model declaration (`schema:check` does not report
them), and schema dumps keep the generation expression and recreate the
text search configurations it depends on.

### Vector search (pgvector)

```crystal
class CreateReports < Record::Migration
  def change
    enable_extension :vector
    create_table :reports do |t|
      t.text :description
      t.vector :embedding, dimensions: 1024
      t.index :embedding, using: :hnsw, opclass: :cosine, with: "m = 16, ef_construction = 64"
    end
  end
end

class Report < ApplicationRecord
  column embedding : Saci::Vector
end

report.embedding = Saci::Vector.new(floats)  # any numbers; stored as float4
similar = Report.where(status: "open").nearest_neighbors(:embedding, query, k: 10, distance: :cosine)
similar.first.try(&.neighbor_distance)        # Float64
```

`distance:` is `:cosine` (`<=>`), `:l2` (`<->`, the default),
`:inner_product` (`<#>`; `neighbor_distance` is the inner product itself)
or `:l1` (`<+>`). Rows with a NULL vector are skipped and `k:` limits
the result. For `hnsw` and `ivfflat` indexes, `opclass:` takes the same
distance names (`:cosine` renders `vector_cosine_ops`; also
`vector_*_ops` verbatim), and `with:` the index parameters (`"lists =
100"` for IVFFlat). `Saci::Vector` is registered with
`Saci::Record.register_type`; on SQLite and MySQL `t.vector` is a `TEXT`
column holding `[1,2,3]`, so models still round-trip vectors there, but
`nearest_neighbors` needs PostgreSQL. `add_column :reports, :embedding,
:vector, size: 1024` adds a column to an existing table.

### Tenant scoping

`acts_as_tenant` scopes a model to `Saci::Tenant.current` (Rails
`acts_as_tenant`). The column can hold any key type: integer, string or
UUID.

```crystal
class School < ApplicationRecord
  column id : Int64, primary: true
  column municipality_code : String
  belongs_to :municipality, foreign_key: :municipality_code
  acts_as_tenant :municipality_code
end

Saci::Tenant.with_tenant("1234567") do
  School.count                     # WHERE "schools"."municipality_code" = '1234567'
  School.create!(name: "Centro")   # municipality_code filled in
  Network.joins(:schools).count    # the JOIN is scoped too
end

School.count                                  # raises Saci::Tenant::NoTenantSet
Saci::Tenant.without_tenant { School.count }  # every tenant (ETL, admin, seeds)
Saci::Tenant.with_tenant(municipality) { }    # a record stands for its primary key
```

- Every query on the model gets the tenant condition when it runs: `all`,
  `where`, `find`, aggregates, `update_all`, `delete_all`, association
  readers, `includes` and symbol `joins` / `left_joins`. `unscoped`,
  `unscope(:where)`, `or` and `invert_where` keep it. Only
  `without_tenant` removes it.
- New records take the column from the current tenant. A value for another
  tenant fails validation. A `belongs_to` whose foreign key is the tenant
  column must point to an existing row.
- Changing the column of a saved record (`save`, `update_columns`,
  `update_all`) raises `Saci::Tenant::TenantImmutable`; `update_all` may
  move rows inside `without_tenant`.
- `insert_all` / `upsert_all` fill the column, raise
  `Saci::Tenant::TenantMismatch` for rows of another tenant, and an upsert
  never updates a conflicting row that belongs to another tenant.
- Uniqueness validations are checked within the tenant.
- Raw SQL is never scoped: `find_by_sql`, `select_all` and friends,
  `joins("...")` strings and `copy_from`. Add the condition yourself.

The tenant lives on the current fiber. Concurrent requests and jobs cannot
see each other's tenant, and a fiber started with `spawn` starts without
one. Controllers set it per request, and the router clears it when the
request ends:

```crystal
class ApplicationController < Saci::Controller
  set_current_tenant_by { request.headers["X-Municipality"]? }  # runs before other filters
end

class ReportsController < ApplicationController
  def show
    set_current_tenant(params["city"])   # or set it in an action
    render json: {tenant: current_tenant}
  end
end
```

Jobs enqueued inside a tenant run inside the same tenant on every adapter.
The `:test` adapter records it in `Saci::Job.enqueued_jobs[i][:tenant]`.

## Databases

```crystal
Record.connect("sqlite3://./db/app.db")      # adapter detected from the scheme
Record.establish_connection("analytics", "postgres://localhost/analytics")

class Event < ApplicationRecord
  connects_to database: "analytics"
end

Record.connected_to("analytics") { Event.count }
```

- **Each database has its own migrations** (Rails' `migrations_paths`):
  `db/migrate/` for primary, `db/<name>_migrate/` for a named database.
  `saci generate migration CreateEvents --database=analytics` (also
  `model`/`scaffold`) writes to `db/analytics_migrate/`, and
  `db/migrations.cr` gets one constant per database (`SACI_MIGRATIONS`,
  `SACI_ANALYTICS_MIGRATIONS`) plus `SACI_MIGRATION_SETS`. `db:migrate
  --all` runs each database's own list; a named database without a
  directory gets none. Class names stay unique across databases.
  `db:migrate:status --database=analytics` and `db:version
  --database=analytics` report on that database alone, and `db:schema:dump
  --database=analytics` writes its snapshot to `db/analytics_schema.cr`.
- **CLI runners connect like the app.** `saci runner`, `console`, `task`,
  `initializers`, `db:seed` and `db:seed:replant` load the app's
  initializers and call `Record.connect_app(env, default)`.
  An app that connects through its own code registers that code from an
  initializer:

  ```crystal
  # config/initializers/databases.cr
  require "../databases"
  Saci::Record.connect_with { |env| MyApp::Databases.connect!(env) }
  ```

  Without one, primary comes from `config/database.yml`, then
  `DATABASE_URL`, then `db/<app>_<env>.db`, opened on first use, so a
  seed file that connects by itself never creates the default file.
- **CLI runners load the same app code.** Those runners (and the seed
  step of `db:setup` / `db:prepare`) require one list of load paths:
  every directory under `src/` that holds `.cr` files (`src/etl/`
  included). `helpers`, `concerns` and `lib` directories load first (so a
  base class can include their modules), then the `application_*` base
  classes, then every other path in order; the app's entry point
  (`src/<app>.cr`) is left out. To
  change it, list directories and `.cr` files, relative to the app root,
  in `config/application.yml`:

  ```yaml
  load_paths:
    - src/models
    - src/services
    - src/etl
    - lib/geo/reader.cr
  ```

  Globs work (`src/*`), and `src` or `src/**` mean everything under
  `src/` except the entry point. The app's own boot file still lists its
  requires explicitly.
- Write `?` placeholders and double-quoted identifiers everywhere. Saci
  rewrites placeholders, quoting, auto-increment keys, `RETURNING` inserts
  and DDL for each adapter.
- **Your app owns the drivers.** Add `will/crystal-pg` or
  `crystal-lang/crystal-mysql` to your `shard.yml` and require them
  yourself; `saci new --db=...` does this for you. Saci never requires a
  driver itself, so SQLite-only apps link nothing extra. The CLI detects
  the adapter from `config/database.yml` (`adapter:` for `APP_ENV`), then
  those `shard.yml` dependencies, then the entrypoint's driver require, so
  moving the requires into another file keeps `db:*` tasks on the right
  driver.
- **PostgreSQL `search_path`** per connection: add
  `?search_path=staging,public` to the URL, or pass
  `Record.establish_connection("etl", url, search_path: ["staging",
  "public"])` (also `Record.connect(url, search_path: ...)`). Every pooled
  connection runs `SET search_path` when it opens; other adapters raise.
- SQLite connections are tuned for web workloads (WAL and
  `busy_timeout`). Transactions are scoped per fiber and per database;
  there is no atomicity across databases.
- SQLite foreign keys are enforced (`PRAGMA foreign_keys=ON` on every
  pooled connection). Opt out with `Record.sqlite_foreign_keys = false`
  before connecting, or per database with `?foreign_keys=off` in the URL
  (an explicit URL param always wins, also on a `DB.open(url)` handed to
  `Record.connection=`). Each SQLite migration runs in a
  transaction with foreign keys checked once before commit
  (`PRAGMA foreign_key_check`), so table rebuilds and rollbacks of
  self-referencing tables work with data in place.
- **Advisory locks**: `Record.with_advisory_lock("etl:census") { ... }`
  keeps two processes from running the block at once (`timeout:` raises
  `AdvisoryLockTimeout` instead of waiting forever), and
  `Record.try_advisory_lock(key) { ... }` returns false without waiting
  when the lock is taken. PostgreSQL uses session advisory locks
  (`pg_advisory_lock`, string keys hashed to 64 bits) and MySQL
  `GET_LOCK`, both on one pinned connection; SQLite uses a row in
  `saci_advisory_locks`, polled while waiting, and reclaims rows left by
  dead processes on the same host. Nested calls for the same key re-enter.
  Handles opened directly with `DB.open(url)` are detected from the URL
  scheme even when not registered with `Record`; pass `adapter:` to either
  helper for a connection whose adapter cannot be inferred.
- `saci db:create` creates missing databases and reports an existing one as
  `already exists` with exit status 0 on SQLite, PostgreSQL and MySQL, so
  setup scripts can run it more than once.
- **Statement timeouts**: `Record.with_statement_timeout(2.seconds) { ... }`
  runs the block in a transaction where any slower statement is cancelled
  and raises `StatementTimeout` (PostgreSQL `statement_timeout`; MySQL
  `max_execution_time`, SELECTs only; SQLite raises `ArgumentError`). In
  a controller, `statement_timeout 2.seconds, only: [:show]` wraps those
  actions the same way (`database:` for a named database) and is skipped
  on SQLite.
- On OpenSSL ≥ 3.2, `crystal-pg` needs a two-symbol link shim (see
  [`live/README.md`](live/README.md)). `crystal-mysql` requires the server
  to accept `mysql_native_password`.

## Schema snapshots and drift check

```sh
saci db:schema:dump [--all]   # write db/schema.cr
saci db:schema:dump --database=NAME  # write db/<name>_schema.cr (one named DB)
saci db:schema:load [--database=NAME]  # recreate tables, indexes, checks and views
saci db:schema:check [--all]  # exit 1 when the database and the models disagree
```

`db/schema.cr` is a standalone Crystal program. It connects the same way
`db/migrate.cr` does and replays an embedded snapshot through
adapter-aware DDL. The snapshot is data, not raw SQL, so one file loads on
SQLite, PostgreSQL and MySQL. `schema_migrations` is never dumped; the
durable job tables are. SQLite stores several logical types in the same
storage class, so booleans reload as `:integer` and dates and JSON as
`:text`. Saci's own `t.decimal` reloads as `:decimal`. SQLite virtual
tables (the FTS5 indexes from `create_fts_table`) are the SQLite-only
exception: each is kept as its `CREATE VIRTUAL TABLE` statement plus its
sync triggers, and their shadow tables are skipped. Re-dumping a loaded
database produces the same bytes.

On PostgreSQL the snapshot covers every non-system schema. Tables outside
the default schema (`current_schema()`, normally `public`) are named
`"schema.table"`, and the file creates those schemas, the installed
extensions (`postgis`, `pg_trgm`, ...) and the enum and domain types
before the tables. Objects owned by an extension (PostGIS
`spatial_ref_sys`, `geometry_columns`) are skipped. Columns of types Saci
does not model (`geometry(...)`, `vector(n)`, `citext`, enums, domains)
are kept verbatim through `sql_type:` instead of collapsing to `TEXT`;
`smallint`, `timestamptz`, typed arrays and `numeric(p,s)` keep their
types. Indexes keep their method, operator classes, expressions,
`INCLUDE` columns, storage parameters and partial `WHERE`.

Every model registers itself, so `Record.check_schema!(db)` can
return one warning per mismatch: a table without a model, a model without
a table, or a column missing on either side. Only names are compared.
Columns whose type Saci does not model are not drift:
`Record.check_schema_notes(db)` lists them, and `db:schema:check` prints
them as `note` lines without failing.

## Views

```crystal
class PostsController < ApplicationController
  assigns post: Post.new

  def show
    @post = Post.find(params["id"])
    render_template :show            # src/views/posts/show.ecr inside layouts/application.ecr
  end

  def feed
    render_template "shared/feed"    # a name with a slash is a path from src/views/
  end
end
```

```erb
<h1><%= h(@post.title) %></h1>
<%= render_partial("comments/comment", collection: @post.comments.to_a) %>
<%= cache(cache_key(@post)) { render_partial("posts/sidebar", post: @post) } %>
<% form_with("/posts/#{@post.id}", method: :patch, model: @post, scope: "post") do |f| %>
  <%= f.error_messages %>
  <label>Title <%= f.text_field("title") %></label>
  <%= f.submit %>
<% end %>
<%= link_to("Delete", path_for(:post, @post.id), method: :delete) %>
```

- `assigns name: default` declares view-facing instance variables once
  with a type, so an action can assign them without Crystal making the
  slot nilable (`assigns posts: [] of Post, post: Post.new`). Use
  `assigns current_user : User?` for nilable state. The declaration must
  be in the controller class body; see
  [COMING_FROM_RAILS](COMING_FROM_RAILS.md#instance-variables-and-ecr).
- `form_with` with an ECR block uses `<% %>`, not `<%= %>` (ECR has no
  block output tag), and writes the form into the page. A block that
  returns the fields as a String works with `<%= %>`:
  `<%= form_with("/search", method: :get) { |f| f.text_field("q") } %>`.

- `<%= %>` does **not** escape. Use `h()` for user input. Helpers that
  build HTML escape their own arguments.
- Layouts use `<%= content %>`. `render_template(:x, layout: false)`
  renders without a layout.
- `content_for` and `capture` take ECR blocks, so markup inside them goes
  to the slot instead of the page:

  ```erb
  <% content_for(:head) do %>
    <link rel="preload" href="/fonts/inter.woff2" as="font" crossorigin>
  <% end %>
  ```

  The layout prints it with `<%= content_for(:head) %>`.
- `<% case x %>` followed by `<% when %>` tags works as in Crystal: the
  whitespace between `case` and the first `when` is not written to the
  page.
- Partials have **no** leading underscore: `render_partial("shared/header")`
  reads `src/views/shared/header.ecr` (Rails would look for `_header`).
- Forms: `form_with`, `fields_for`, `collection_select`, the `*_tag`
  helpers, HTML5 input types, CSRF tokens, and `_method` overrides.
  `link_to(..., method: :delete)` renders a small form with class
  `saci-inline-form` instead of an inline `style` attribute, so it works
  without JavaScript under the default CSP. The generated `application.css`
  includes `.saci-inline-form{display:inline}`; add that rule to a custom
  stylesheet to keep the form inline.
- Text and number helpers: `truncate`, `simple_format`, `sanitize`,
  `strip_tags`, `highlight`, `pluralize`, `number_to_currency`,
  `number_with_delimiter`, `distance_of_time_in_words`, `markdown`
  (escape-first), `page_numbers`, `rss_feed`, `tag`, `content_tag`,
  `button_to`, `mail_to`.
- Assets live in `src/assets`. In development and test,
  `Middleware::DevAssets` serves them under `/assets/` with
  `Cache-Control: no-cache`, so edits show up on reload. For production,
  `saci assets:precompile` (run by the generated Dockerfile) writes
  fingerprinted copies to `public/assets`. `asset_path`,
  `stylesheet_link_tag`, `javascript_include_tag` and `image_tag` resolve
  through its manifest and fall back to `/assets/...` without one.
  Fingerprinted files are served `public, max-age=31536000, immutable`;
  other static files get `no-cache` in development and test and
  `public, max-age=3600` elsewhere unless you set
  `config.public_file_server.cache_control`.
  A file under `public/` answers before the router, so in development
  the server warns at boot about each parameterless GET route that a
  file shadows (`Application#shadowed_routes` lists them).
- Pagination: `Pagination.paginate(query, page:, per_page:, max_per_page:)`
  returns a page object, and `paginate_nav` renders windowed links.
  `per_page` is capped at `max_per_page` (default 100). Its labels come
  from I18n: `saci.pagination.prev`, `saci.pagination.next`,
  `saci.pagination.gap` and `saci.pagination.label` (the `aria-label`).

## SEO

```crystal
Saci::SEO.base_url = "https://tools.example"   # canonical host (default: the request's)
Saci::SEO.site_name = "Tools"                  # appended to titles: "CPF | Tools"

def cpf
  seo.title = "Gerador de CPF"
  seo.description = "Gera CPFs válidos para testes."
  seo.image = "/og/cpf.png"
  seo.json_ld({"@context" => "https://schema.org", "@type" => "WebApplication", "name" => "Gerador de CPF"})
  render_template :cpf
end
```

```erb
<head>
  <%= seo_tags %>
</head>
```

`seo_tags` writes `<title>`, the description, a canonical URL (the
current path without its query, unless `seo.canonical` is set or
`SEO.auto_canonical = false`), one `hreflang` alternate per locale the
page exists in plus `x-default` (from `Router#locales`, or
`seo.alternate(lang, url)`), Open Graph and Twitter card tags, and each
JSON-LD block. `seo.og(...)`, `seo.twitter(...)` and `seo.meta(...)` add
or override tags; `seo.robots = "noindex"` and `seo.full_title = true`
cover the rest. JSON-LD gets the CSP nonce and escapes `<`, `>` and `&`,
so data cannot close the script element; `json_ld(data)` writes one block
anywhere in a view.

### Sitemaps

```crystal
r.sitemap "/sitemap.xml", expires_in: 1.hour do |s|
  s.localized_routes                                   # every page under r.locales, with hreflang alternates
  s.localized "/blog/#{post.slug}", locales: ["pt"]   # one dynamic page, per locale
  s.url "/about", lastmod: Time.utc, changefreq: :monthly, priority: 0.5
end
```

The route also answers `/sitemap.xml.gz`. Past 50,000 URLs or 50 MB,
`/sitemap.xml` becomes an index of `/sitemap-1.xml`, `/sitemap-2.xml`, ...
URLs are joined to `base_url:`, `Saci::SEO.base_url` or the request's
host. `Saci::Sitemap.new(base_url).files` builds the same files without a
route (to write them to disk, for example). Declare the route outside
`r.locales`, and delete the generated `public/robots.txt` if a
`/robots.txt` route should point at the sitemap.

## Frontend: Turbo, Stimulus, importmap

```crystal
turbo_frame_tag("profile") { "<p>Ada</p>" }
render turbo_stream: Turbo.append("msgs", "<p>#{h(text)}</p>")
Turbo.broadcast_append("room:1", "msgs", "<p>hi</p>")    # over Cable

Importmap.draw do |map|
  map.pin "application", to: "app/javascript/application.js", preload: true
  map.pin_all_from "app/javascript/controllers", under: "controllers"
end
```

`pin_all_from` also reads the precompiled asset manifest when the source
directory is not on disk, so its pins keep resolving in a release binary
built without `src/`.

In a layout: `<%= importmap_tags %>`, `<%= turbo_drive_tags %>`,
`<%= stimulus_tags %>`, `<%= pwa_tags %>`. Turbo Drive and Stimulus ship
as small vendored, dependency-free subsets of the Hotwire libraries. For
the full libraries, pin them from a CDN through the importmap. Turbo
stream payloads go into `<template>` unescaped, so escape user input
yourself.

Saci serves the Turbo Drive and Stimulus scripts itself, as fingerprinted
same-origin files (`/saci/turbo_drive-<sha256>.js`,
`/saci/stimulus-<sha256>.js`, `Cache-Control: immutable`), so browsers
download them once and the default `default-src 'self'` policy allows them
with no nonce. `turbo_drive_tags(inline: true)` / `stimulus_tags(inline:
true)` embed them instead. When the response's CSP uses `'nonce'`, the
controller helpers (`turbo_drive_tags`, `stimulus_tags`, `importmap_tags`,
`pwa_tags`) add the request's nonce to their script tags; the
`Views.*` forms take `nonce:`.

Stimulus controller identifiers follow the Stimulus conventions:
`spike_map_controller.js` is `spike-map`, and subdirectories become `--`
(`admin/spike_map_controller.js` is `admin--spike-map`). The loader treats
`-` and `_` as equivalent when matching the manifest, registered classes
and `data-controller` values.

Pins and Stimulus controllers can be assigned to a group:

```crystal
Importmap.draw do |map|
  map.pin "admin", to: "app/javascript/admin.js", group: :admin, preload: true
  map.pin_all_from "app/javascript/admin", under: "admin", group: :admin
end

Stimulus.draw do |map|
  map.controller "admin_panel", path: "controllers/admin_panel_controller", group: :admin
end
```

`<%= importmap_tags(groups: [:admin]) %>` and
`<%= stimulus_tags(groups: [:admin]) %>` include the default group plus the
requested groups. Without the group, the admin pins and controllers leave no
trace in the HTML. The controller helpers and `Saci::Views` accept the same
`groups:` keyword.

### Vite and islands

`saci new myapp --frontend=solid` adds a `frontend/` package (Vite,
SolidJS, Vitest) whose build goes to `public/islands`. Interactive parts
of a server-rendered page are islands:

```erb
<!-- layout <head>: stimulus_tags first, it carries the island controller -->
<%= stimulus_tags %>
<%= vite_tags %>

<!-- a page -->
<%= island_tag("counter", {start: 3}, fallback: "<p>Loading...</p>") %>
```

```ts
// frontend/src/islands.ts
const islands = import.meta.glob(["./islands/*.tsx", "!./islands/*.test.tsx"]);
window.SaciIslands?.register(islands);

// frontend/src/islands/counter.tsx
export const mount = (element: HTMLElement, props: Record<string, unknown>) =>
  render(() => <Counter start={props.start as number} />, element);   // returns dispose
```

`vite_tags(entry = "src/islands.ts")` reads `public/islands/.vite/manifest.json`
(re-read when it changes) and writes the entry script with the CSP nonce,
`modulepreload` links for its static imports and its CSS. With
`SACI_VITE_DEV_SERVER=http://localhost:5173` it points at the Vite dev
server instead (allow that origin in the CSP while developing).
`Saci::Vite.root`, `.base` and `.default_entry` change the defaults.

The `island` Stimulus controller ships in Saci's Stimulus loader: it
mounts each island once `SaciIslands.register` has its loader (load order
does not matter), calls the returned dispose function when the element
leaves the page, and puts the server-rendered fallback back before Turbo
caches the page, so cached snapshots never hold a live island.

`saci serve --watch` runs `npm run watch` in `frontend/` next to the app,
and `saci assets:precompile` runs `npm run build` first
(`--skip-frontend` skips it). The generated Dockerfile builds `frontend/`
in a Node stage.

## Rich text

```crystal
class Post < ApplicationRecord
  column body : String
  has_rich_text :body
end

post.body_rich_text.to_s            # sanitized HTML
post.body_rich_text.to_plain_text   # for search indexes and notifications
```

The column stores raw HTML and is sanitized on every read, using an
allowlist and escape-first approach. `rich_text_area` renders a plain
`<textarea data-rich-text>` that Trix (loaded from a CDN) can enhance.
`<action-text-attachment>` tags that point at storage blobs are rendered
with `render_attachments`.

## WebSockets

```crystal
class ChatChannel < ApplicationChannel
  def subscribed
    stream_from "room:#{params["room"]?.try(&.as_s?) || "lobby"}"
  end

  def receive(data)
    Cable.broadcast("room:1", {text: data["text"]?})
  end
end

Cable.identify do |connection|
  connection.reject_unauthorized_connection unless connection.session.try(&.["user_id"])
end

router = Router.new.draw do |r|
  r.cable "/cable", ChatChannel
end
```

- The wire protocol is compatible with ActionCable clients. Channels also
  support `stream_for record`, `periodically 5.seconds { }`, `transmit`,
  `reject`, and `identified_by`.
- Fan-out uses a single process by default. For several processes, set
  `Cable.server` to `Cable::RedisServer.new(ENV["REDIS_URL"])`
  (built-in RESP2 client, no extra dependency) or to `Cable::DbServer`
  (database polling, Solid Cable style). If Redis is down, broadcasts
  still reach local subscribers.
- `Cable::DbServer` also wakes peer processes on the same host: after the
  INSERT it sends one loopback UDP datagram, so SQLite and MySQL (and
  PostgreSQL without `listen_notify`) poll immediately instead of waiting
  for `poll_interval`. Polling stays the fallback, so a dropped datagram
  only delays a message. The channel is keyed by `wake_key:` (default
  `<adapter>:<table>`) and derives a deterministic port; set `wake_port:`
  to pin it, or `local_wake: false` to turn it off. It is same host only:
  across machines use Redis or PostgreSQL `LISTEN/NOTIFY`.
- On PostgreSQL, `Cable::PostgresServer.new(db, listen_notify: true,
  listen_url: ENV["DATABASE_URL"])` replaces polling with
  `LISTEN/NOTIFY`: peers fetch a broadcast as soon as it commits, and a
  5-second poll remains as a safety net. It needs `require "pg"` and
  `require "saci/cable_pg"` in the app, plus a direct connection
  (PgBouncer in transaction mode does not support `LISTEN`). The local
  wake channel is off in this mode unless `local_wake: true` is passed.
- Writes go through a shared pool of writer fibers with bounded
  per-connection queues, so idle sockets stay cheap and slow readers get
  disconnected instead of piling up memory.
- `Cable::TestClient` and `Cable::TestServer` support specs, and
  `saci g channel` generates both.

## Background jobs

```crystal
class WelcomeJob < ApplicationJob
  queue_as :mailers
  queue_with_priority 10
  unique :until_executed
  retry_on IO::Error, attempts: 3, wait: :exponential
  discard_on Record::RecordNotFound

  def perform(payload : JSON::Any) : Nil
    UserMailer.welcome(payload["email"].as_s).deliver_now
  end
end

Job.queue_adapter = :db
WelcomeJob.perform_later({email: "a@b.c"})
WelcomeJob.set(wait: 5.minutes, queue: :low).perform_later({email: "a@b.c"})
```

- Adapters: `:async` (fiber, the development default), `:inline`,
  `:test` (records jobs instead of running them), and `:db` (durable,
  persisted in `saci_jobs` with a dead-letter table and claims via
  `FOR UPDATE SKIP LOCKED`). `Job::Db.start_worker(poll_interval:
  1.second)` runs them continuously in background fibers (up to
  `concurrency` at once, `queues:` to select) and stops after requests
  drain in `listen_gracefully`; generated apps call it from the boot file
  when the adapter is `:db`. `work_once` and `drain` remain for custom
  loops and scripts.
- `:redis` is the durable alternative when the app already runs Redis:
  `Job::Redis.configure(url: ENV["REDIS_URL"])`, then
  `Job::Redis.work_once`/`drain` the same way. It uses the built-in RESP2
  client, moves jobs with atomic Lua scripts, and keeps the same
  priorities, retries, dead set, `unique` modes and continuation
  checkpoints. Jobs claimed by a worker that dies run again after
  `lock_timeout` (10 minutes by default). The job dashboard reads it
  too.
- Payloads cross a JSON boundary. Records are serialized as GlobalID
  references. Delivery is at-least-once, so jobs must be idempotent.
- Also available: callbacks and middleware, `limits_concurrency`, batches
  (`Job::Batch`), and resumable jobs (`continuable` + `step`).
- Recurring jobs:
  `Recurring.cron("*/5 * * * *", "refresh") { RefreshJob.perform_later({}) }`
  and `Recurring.every(1.hour, "cleanup") { ... }`, then
  `Recurring.start`. Missed ticks collapse into a single run. Each cron
  entry has a time zone (`time_zone: "America/Sao_Paulo"`, a sixth field
  as in `"0 3 * * * America/Sao_Paulo"`, or `Recurring.time_zone`;
  `Recurring.daily("03:00 America/Sao_Paulo", "etl") { ... }` and
  `Recurring.monthly("03:00 America/Sao_Paulo", "billing", day: 1) { ... }`
  (`day:` 1..28 or `:last`) are short for the matching cron expression).
  Across DST changes a skipped time runs shifted by the gap and a repeated
  time runs once.
- `Recurring.configure(store: :db)` keeps schedule state and a run log
  in the database (`saci_recurring_tasks`, `saci_recurring_runs`, created
  on first use). Every replica can run `Recurring.start`: each slot is
  claimed with one conditional `UPDATE`, so it runs once, and a restart
  neither repeats a finished slot nor skips one that came due while the
  app was down. `Recurring.runs("etl")` and `Recurring.last_run("etl")`
  return start, end, status and error; runs older than `run_retention:`
  (30 days by default) are pruned by the scheduler. Without a database
  the default `:memory` store keeps the old single-process behaviour and
  a bounded in-memory log.

```crystal
Saci::Recurring.configure(store: :db, run_retention: 90.days)
Saci::Recurring.daily("03:00 America/Sao_Paulo", "etl:census") { CensusImportJob.perform_later({}) }
Saci::Recurring.start
Saci::Recurring.last_run("etl:census").try(&.finished_at) # when the source was last refreshed
```

- Dashboard: mount `Job::DashboardController` to see pending and
  dead jobs (`:db` or `:redis`), with retry and drop actions, plus the
  recurring tasks (last run, status, next due) and their run log at
  `/saci/jobs/recurring` (`:recurring` action). It is disabled in
  production by default.

## Mailers

```crystal
class UserMailer < ApplicationMailer
  default_from "noreply@example.com"
  layout "mailer"

  def self.welcome(email : String) : Mailer::Mail
    attachments["terms.pdf"] = {mime_type: "application/pdf", path: "public/terms.pdf"}
    mail(to: email, subject: "Welcome!") do |format|
      format.text { "Welcome, #{email}!" }
      format.html { "<h1>Welcome, #{email}!</h1>" }
    end
  end
end

UserMailer.welcome("a@b.c").deliver_later
UserMailer.with(user: user).digest.deliver_now
```

- Delivery adapters: `:file` (development, writes `tmp/mails/*.eml`),
  `:test`, `:sendmail`, `:smtp` (built-in STARTTLS client), and HTTP
  providers (SendGrid, Mailgun, Postmark, Amazon SES with SigV4). DKIM
  signing is optional.
- `deliver_later` renders the mail immediately and sends the result
  through the job system.
- Previews: register them with `Mailer::Preview.register` and mount
  `PreviewController` (development only). Non-ASCII subjects are
  RFC 2047-encoded on the wire.

## Inbound email

```crystal
class SupportMailbox < Mailbox::Base
  def process
    Ticket.create!(subject: mail.subject, body: mail.text_body)
  end
end

Mailbox.router = Mailbox::Router.new.draw do |r|
  r.route SupportMailbox, to: "support@example.com"
  r.route all: :backup
end

router = Router.new.draw { |r| Mailbox.mount(r) }
```

Includes a MIME parser (multipart, RFC 2047/2231, charsets), persisted
`InboundEmail` records deduplicated by Message-ID, `bounce_with` and
`relay_to`, incineration of processed mail, an HTTP ingress endpoint for
providers, and test helpers.

## Storage and attachments

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  has_one_attached :avatar
end

user.avatar.attach(io, filename: "me.png")
user.avatar.url                                   # expiring signed URL
user.photo.attach(io, filename: "a.png", public: true)  # unsigned public/ key

r.get "/files/*key", Storage::FilesController, :show
r.post "/direct_uploads", Storage::DirectUploadsController, :create
```

- `DiskService` stores files under sharded keys. Private files are served
  through expiring HMAC-signed URLs. Signing keys can be rotated: old URLs
  keep working until they expire. A `public/` key prefix is served
  without signatures. `DiskService.new(public: true)` makes that the
  default for every upload to the service; `attach(..., public:)` overrides
  it per file. Variants keep their original's visibility.
- `S3Service` works with AWS, MinIO, R2 and other S3-compatible stores,
  using its own SigV4 signer. `MirrorService` writes to several services
  at once.
- Blobs have checksums and metadata. Image dimensions come from a
  pure-Crystal analyzer.
- Variants and previews need a processor. Without one they return the
  original file. Two are bundled. They run the command-line tools, so
  nothing extra is linked into the app:

  ```crystal
  Storage.variant_processor = Storage::Processors::Vips.new        # apt install libvips-tools
  Storage.variant_processor = Storage::Processors::ImageMagick.new # apt install imagemagick
  Storage.variant_processor = Storage::Processors.detect           # whichever is installed

  user.avatar.variant(resize_to_limit: [300, 300]).url
  user.avatar.variant(resize_to_fill: [64, 64], format: "webp", quality: 80).url
  doc.file.preview(resize_to_limit: [400, 400]).url  # PDF page 1 (poppler-utils), video frame 1 (ffmpeg)
  ```

  `resize_to_limit` only shrinks, `resize_to_fit` also enlarges, and
  `resize_to_fill` crops to the exact size. The other options are
  `format:` (png, jpeg, gif, webp, avif), `quality:` and `strip: true`.
  A variant is processed on first use and stored under a key derived
  from the original and the options, so later requests reuse it.
  `purge` deletes the variants along with the original. Inputs must be
  PNG, JPEG, GIF or WebP, detected from the bytes. Images over 50
  megapixels are refused, and each command is killed after 30 seconds
  (`max_pixels:` and `timeout:` change both). Animated GIFs keep only
  their first frame. A custom processor subclasses
  `Storage::Variant::Processor`.
- Uploads with content types that browsers execute are rejected by
  default, and upload size is capped.

## Caching

```crystal
Cache.fetch("stats", expires_in: 5.minutes) { compute_stats }
Cache.store = Cache::RedisStore.new(ENV["REDIS_URL"])
Cache.store = :db                         # database-backed store (Solid Cache style)

def show
  @post = Post.find(params["id"])
  return unless stale?(@post)                   # ETag / Last-Modified, 304 when fresh
  expires_in 60.seconds, public: true
  render_template :show
end
```

- `stale?` and `fresh_when` emit weak ETags (`W/"<hash>"`, FNV-1a) by
  default; pass `strong: true` (`stale?(etag: digest, strong: true)`) for a
  SHA-256 strong `"<hash>"` validator, as CDNs and range requests expect.
  `If-None-Match` is still compared weakly for GET and HEAD.
  `weak_etag(fragment)` and `strong_etag(fragment)` format an ETag directly.
- Stores: `MemoryStore` (LRU, with stampede protection through
  `race_condition_ttl:`), `RedisStore`, and `DbStore` (one portable table;
  `trim` and `prune_expired` handle cleanup).
- Fragment caching: `cache(key) { ... }` in views, keyed by
  `cache_key(record)`, `cache_key(records)` or `version:`. If the store is
  down, the fragment is rendered but not stored.
- `PageCache` writes whole pages to disk.

## Rate limiting

```crystal
Throttle.throttle("logins/ip", limit: 5, period: 1.minute) do |ctx|
  ctx.request.path == "/login" ? Throttle.client_ip(ctx) : nil
end
Throttle.safelist { |ctx| Throttle.client_ip(ctx) == "127.0.0.1" }
Throttle.store = Throttle::RedisStore.new(ENV["REDIS_URL"])
Throttle.store = :db                       # database-backed, no Redis needed

# Outside a request (per phone, per account, background work):
if retry_after = Throttle.hit("otp/phone", phone, limit: 3, period: 10.minutes)
  # over the limit; retry_after is in seconds
end
```

Fixed windows. Throttled requests get 429 with `Retry-After`; blocklisted
requests get 403. With `headers: true` (on `throttle`, `multi` or a
controller's `rate_limit`) every counted response also carries the IETF
`RateLimit-Policy` and `RateLimit` headers, such as
`"api";q=30;w=60` and `"api";r=12;t=41`, so API clients can pace
themselves. If the store is unreachable, requests are allowed and a
warning is logged. In controllers, `rate_limit to:, within:` uses the
same store.

Stores: `MemoryStore` (the default, one process), `RedisStore`, and
`DbStore`, which shares counters between processes through any
SQLite, PostgreSQL or MySQL database. `Throttle.store = :db` uses the
primary database (the same default as `:db` jobs and the cache);
`DbStore.new(url: ...)` or `DbStore.new(database: "cache")` use another
one. Each hit is a single upsert into `saci_throttle_counters`; ended
windows are pruned by the store about once a minute, or with
`store.prune` from a recurring job. The table is created on first use, or
from a migration with `Saci::Throttle::DbStore.create_table(self)`.

`client_ip` is the address `Middleware::RemoteIp` resolved. It never reads
`X-Forwarded-For` itself, because clients can send any value there. Behind
a proxy or CDN, list its addresses in `config.trusted_proxies` (generated
apps trust private networks in `config/initializers/trusted_proxies.cr`;
add your CDN's published ranges there). Otherwise every request is keyed
on the proxy's address.

## Security

```crystal
class ApplicationController < Controller
  protect_from_forgery
end

class User < ApplicationRecord
  column password_digest : String
  has_secure_password
  has_secure_token :api_token
  generates_token_for :password_reset, expires_in: 15.minutes do |user|
    user.password_salt
  end
end

User.authenticate_by(email: params["email"], password: params["password"])
user.signed_id(purpose: "login", expires_in: 15.minutes)
```

- **CSRF**: double-submit cookie, with masked and per-form tokens checked
  in constant time. The cookie is only set when a page asks for a token
  (`form_authenticity_token`, forms, `csrf_meta_tags`), so plain GETs stay
  cookie-free and cacheable. It is always `HttpOnly`, and `Secure` on
  HTTPS requests or with `force_ssl` / `assume_ssl`.
- **Headers**: secure defaults (`X-Frame-Options`, `nosniff`,
  `Referrer-Policy`, CSP `default-src 'self'`), CSP nonces
  (`content_security_policy_nonce`), Permissions-Policy, and HSTS. Change
  them per action with `csp` / `skip_csp`. Generated apps keep the policy
  in `config/initializers/content_security_policy.cr`, with
  `script-src 'self' 'nonce'` enabled so `importmap_tags` and the other
  Saci script tags work there by default; uncomment `img-src 'self' data:`
  for MapLibre GL controls (see [docs/geo.md](docs/geo.md)).
- **CSP warnings**: in development, each HTML response is checked against
  its policy, and anything the browser would block (inline `<style>`,
  `style=""` attributes, `on*` handlers, stylesheets, scripts, images or
  fonts from other hosts, such as Google Fonts) is logged once per path.
  Toggle with `SecureHeaders.csp_warnings = true|false`.
- **CSP nonces and HTTP caching**: a nonce changes on every response. A
  `304` from `stale?` carries the new nonce in its header, but the browser
  reuses the cached body with the old one, so nonced styles and scripts
  stop applying. On pages you cache with ETags, use external files under
  `'self'` instead of nonces.
- **Errors**: error pages render the app's `public/<status>.html` (the
  generated 404, 422 and 500 pages) when it exists. Unknown routes answer
  browsers with that page and API clients with a JSON body; in production
  the exceptions app answers non-HTML clients with plain text instead.
  Production error pages only replace responses produced by an exception or
  router error; a controller's rendered 400/404/422 response keeps its body.
- **HTTP basic auth**: `http_basic_authenticate_with credentials: "admin"`
  reads `admin.name` (or `admin.user`) and `admin.password` from encrypted
  credentials, and nil or empty values deny every request instead of
  opening the action.
- **Sessions and cookies**: `session`, `flash`, `cookies.signed` and
  `cookies.encrypted` (AES-256-GCM). Signing keys can be rotated. Session
  stores: cookie (the default), memory, cache, or database.
- **Authentication helpers**: `login(user)` resets the session first to
  prevent fixation. Also `logout`, `current_user`
  (`memoize_current_user User`), `require_login`,
  `allow_unauthenticated_access`, and `after_authentication_url`.
  `saci g authentication` generates a complete flow with password
  resets.
- **User ids**: the session stores the id as a String, and the finder's
  parameter type picks the conversion: `find_current_user(id : Int64)`,
  `id : UUID` or `id : String` (ids that do not parse never reach the
  finder). Sessions written by older versions with an Int64 id still
  resolve.
- **Auth scopes**: several identities can be signed in from one browser
  at once, Devise style. Each scope has its own session keys
  (`staff_id`, `staff_session_token`, `staff_redirect_to`), login path
  (`/staff/login` by default), finder and return-to target. The default
  scope (`:user`) keeps the unscoped API.

  ```crystal
  Saci::Auth.scope(:staff) { |c| c.after_authentication_path = "/staff" }
  Saci::Auth.scope(:citizen) { |c| c.login_path = "/sign_in" }

  class StaffController < ApplicationController
    require_login :staff
    memoize_current_user Staff, scope: :staff

    private def find_current_staff(id : UUID) : Staff?
      Staff.find?(id)
    end

    def show
      render plain: current_user(:staff).try(&.name) # typed as Staff?
    end
  end
  ```

  `login(staff, :staff)`, `logout(:staff)` (other scopes stay signed
  in; `logout_all` resets everything), `logged_in?(:staff)`,
  `after_authentication_url(:staff)`, `require_no_login :staff,
  only: [:new]` and `allow_unauthenticated_access :staff, only: [...]`
  (without a scope it skips every login filter). `current_user(:staff)`
  is the typed `current_staff`; with a runtime symbol it returns the
  union of the scopes' types. Cable connections resolve the same session
  with `connection.authenticated_user(:staff) { |id| Staff.find?(UUID.new(id)) }`.
  `saci g authentication --scope=staff` generates the model,
  `StaffAuthentication`, staff sessions and password-reset controllers,
  views, routes under `/staff` and a `sign_in_staff(app)` spec helper.
- **Tokens**: `JWT` (HS256/384/512), `TOTP` (codes,
  provisioning URIs, backup codes), and `has_two_factor` for models.
- **Phone codes**: `OTP.send_code(phone, purpose: "login", ip: ip)` sends
  a one-time code by SMS or WhatsApp, and `OTP.verify(phone, code,
  purpose: "login", ip: ip)` checks it. Only HMACs of the code and the
  phone are stored (`saci_otp_codes`). Codes expire (`expires_in`), lock
  after `max_attempts`, work once and cannot be resent before
  `resend_cooldown`. Each send counts against `Throttle` per phone and per
  IP (`phone_limit`, `ip_limit`), and each check per IP and per phone
  (`verify_ip_limit`, `verify_phone_limit`), across IPs and codes. Use
  `Throttle.store = :db` when several processes send codes. Delivery
  adapters work like the mailer ones: `:log` (the default), `:test`
  (`OTP.last_code(phone)`, `OTP::TestHelpers`), `OTP::TwilioDelivery`,
  `OTP::WebhookDelivery`, or a subclass of `OTP::HttpDeliveryMethod`.
  `saci generate otp` writes a migration calling
  `OTP.create_table(self)`, and `OTP.prune` deletes expired codes. The
  table is created on first use unless `OTP.auto_create_table = false`;
  then a missing table raises `OTP::MissingTableError` asking for the
  migration.
- **Secrets**: `SECRET_KEY_BASE` or encrypted credentials. Production
  refuses to boot without a secret.
- **Keyed hashes**: `Crypto.hmac_hex(:national_id_index, value)` is an
  HMAC-SHA256 with a key from the credentials (`hmac_keys.<name>`, a
  single secret or `v1:`/`v2:` versions, the highest one current), for
  values you must match but never store, like the `blind_index` model
  macro. A missing key raises `Crypto::MissingKey`.

Saci vendors a small AES-GCM binding and pure-Crystal digests. On systems
with OpenSSL ≥ 3.2, the stdlib `OpenSSL::Cipher` and `Digest` modules
fail to link because they reference symbols that were removed.

## Authorization, serializers, search, audit

```crystal
class PostPolicy < Policy
  resource Post
  allow :read
  role :editor do
    can :update, Post
  end
  scope { scope.where(status: "published") }
end

authorize!(:update, post)                      # in a controller
policy_scope(Post)

class PostSerializer < Serializer(Post)
  attributes :id, :title
  has_many :comments, serializer: CommentSerializer
end
render json: PostSerializer.new(post, root: "post", key_transform: :camel)

class Post < ApplicationRecord
  searchable_attributes :title, :status, :created_at
  include Auditable
  audited only: [:title, :status]
end
Post.search(params).page                       # Ransack-style q[title_cont]=...
post.audits
```

## GraphQL

```crystal
class PostType < GraphQL::ObjectType
  source Post
  field :id, GraphQL::ID, null: false
  field :title, String
end

class QueryType < GraphQL::ObjectType
  graphql_name "Query"
  field :posts, [PostType], null: false do |_source, _args, _ctx|
    Post.order(id: :asc).to_a
  end
end

class AppSchema < GraphQL::Schema
  query QueryType
end

GraphQL.mount(router, path: "/graphql", schema: AppSchema)
```

Supports queries, mutations, input objects, enums, variables, fragments,
introspection, batched requests and GraphiQL. Types are compile-time
classes and resolvers are typed blocks.

## Spreadsheets, PDF and CSV

```crystal
require "saci/office"

xlsx = Office::XLSX.from_records(User.all, columns: [:id, :email, :created_at])
send_xlsx xlsx, filename: "users.xlsx"

pdf = Office::PDF.table(title: "Users", headers: ["Name", "Email"], rows: rows)
send_pdf pdf, filename: "users.pdf"

send_csv rows, filename: "users.csv"
```

XLSX is written as a ZIP package using the stdlib DEFLATE implementation.
PDFs use the standard Helvetica fonts. CSV follows RFC 4180.

## Fetching remote data

`Saci::Fetch` is a small HTTP client for ingesting public data. Every
result carries the status, headers, body (or file path), SHA-256 of the
body, size and fetch time.

```crystal
result = Saci::Fetch.get("https://example.org/data.json")
result.body     # => "{...}"
result.sha256   # => "9f86d0..."
result.bytes    # => 1834
result.fetched_at

head = Saci::Fetch.head("https://example.org/census.zip")
head.status          # => 200
head.etag
head.last_modified
head.content_length  # => 734003200 (nil when the server omits it)
head.url             # => final URL after redirects

local = Saci::Fetch.get("file:///srv/mirror/data.json", allow_file_urls: true)
Saci::Fetch.download("file:///srv/mirror/census.csv", to: "data/raw/census.csv", allow_file_urls: true)

cache = Saci::Fetch::FileCache.new("tmp/fetch", ttl: 1.day) # or MemoryCache.new
census = Saci::Fetch.download("https://example.org/census.zip",
  to: "data/raw/census.zip", cache: cache, max_bytes: 2_000_000_000)
census.path           # => "data/raw/census.zip"
census.not_modified?  # => true when the server answered 304 (the file is kept)

# Within the TTL the cached body is served without a request; after it the
# stored ETag revalidates. offline: true (on FileCache or Client) never
# touches the network.
offline_cache = Saci::Fetch::FileCache.new("tmp/fetch", ttl: 1.day, offline: true)
cached = Saci::Fetch.get(url, cache: offline_cache)

# Paging (limit/offset + hasMore, or next links) with retries and pacing:
Saci::Fetch.get_paginated(url, {"q" => "census"}, limit: 1000, delay: 1.second) do |page|
  page.items.each { |row| import(row) }
end
slow_client = Saci::Fetch::Client.new(min_interval: 200.milliseconds) # same-host spacing

# Conditional GET with validators kept elsewhere (e.g. a raw-data table):
Saci::Fetch.get(url, etag: row.etag, last_modified: row.last_modified).not_modified?

# Other methods, form bodies and a cookie jar shared across calls:
jar = HTTP::Cookies.new
Saci::Fetch.request("GET", "https://example.org/login", cookies: jar)
page = Saci::Fetch.request("POST", "https://example.org/export",
  form: {"year" => "2026"}, cookies: jar)
Saci::Fetch.request("PUT", api_url, body: payload,
  headers: HTTP::Headers{"Content-Type" => "application/json"})

# Servers with a private CA or an omitted intermediate certificate:
Saci::Fetch.get("https://example.org/data.json", ca_file: "cert/intermediate.pem")
```

- **Retries**: network errors, timeouts, truncated bodies, 5xx and 429 are
  retried (`retries: 3`) with exponential backoff and jitter (`base_delay:`,
  `max_delay:`). A `Retry-After` header (seconds or date, capped by
  `max_retry_after:`) replaces the computed delay. Other statuses, and a 5xx
  that survives the retries, raise `Saci::Fetch::HTTPError` (its `result`
  holds the response). Pass `raise_on_error: false` to get the result
  instead. A network error on every attempt raises `Saci::Fetch::NetworkError`.
- **Timeouts**: `connect_timeout:` (10 s) and `read_timeout:` (60 s).
- **Redirects**: followed up to `max_redirects:` (5), then
  `Saci::Fetch::TooManyRedirects`. `Authorization` and `Cookie` are not
  sent to another origin, and redirects to non-HTTP locations are refused.
- **Conditional GET**: with a cache (or explicit `etag:` /
  `last_modified:`) the request sends `If-None-Match` /
  `If-Modified-Since`; explicit validators are sent even when a download's
  `to:` file does not exist yet. A 304 returns the cached body or file, with
  `not_modified?` set, and leaves `to:` untouched.
- **Downloads**: `to:` streams the body into `<to>.part` and hashes it
  while writing. The file is renamed into place when it is complete. After
  a dropped connection, in the same call or a later one, the download
  resumes with `Range` and `If-Range` (strong `ETag` or `Last-Modified`).
  If the file changed on the server, it starts over. `file://` URLs are
  copied through the same `<to>.part` path with the same SHA-256 result;
  they need `allow_file_urls: true`, so a URL that comes from a user can
  never read local files.
- **Other requests**: `Saci::Fetch.request(method, url, form:, body:,
  headers:, cookies:)` shares the retries, timeouts and redirects. `form:`
  is URL-encoded and sets `Content-Type: application/x-www-form-urlencoded`.
  Pass an `HTTP::Cookies` jar as `cookies:` to keep `Set-Cookie` values across
  calls and send them back on later requests.
- **TLS**: every call (and `Saci::Fetch::Client.new`) accepts `tls:` with an
  `OpenSSL::SSL::Context::Client`, or `ca_file:` pointing at a PEM file with
  extra trusted CA certificates, including an intermediate the server does
  not send.
- **Size limit**: `max_bytes:` checks `Content-Length` and the streamed
  size and raises `Saci::Fetch::TooLarge`, deleting the partial file.

`Saci::Fetch::Client.new(**options)` keeps the options for several calls.
`client.sleeper` replaces the wait between retries, which is useful in
specs.

## Maps and PostGIS

PostGIS support is an optional module, not part of `require "saci"`:

```crystal
require "pg"
require "saci"
require "saci/geo"

create_table :sectors do |t|
  t.geometry :geom, type: :multi_polygon, srid: 4674
  t.index :geom, using: :gist
end

class Sector < ApplicationRecord
  column id : Int64, primary: true
  column geom : Saci::Geo::Geometry
end

Sector.intersects(:geom, Saci::Geo::BBox.new(-47.1, -23.0, -46.9, -22.8, 4674))
School.dwithin(:location, point, 500).nearest(:location, point, 5)
render_mvt Sector.to_mvt(z, x, y, columns: [:code])
render_geojson Sector.where(city_id: id)
```

It adds `t.geometry` / `t.geography` (dumped and reloaded exactly),
geometry values with WKB/EWKB, WKT and GeoJSON codecs, the
`Saci::Geo::Geometry` column type, `within` / `intersects` / `in_bbox` /
`dwithin` / `nearest` query helpers, `ST_AsMVT` vector tiles and the
`render_mvt` / `render_geojson` controller helpers. `saci new myapp
--db=postgres --geo` sets an app up with it. See
[docs/geo.md](docs/geo.md).

## Localization and time zones

```crystal
I18n.load_path << "config/locales/*.yml"
I18n.t("greeting", name: "Ada")
I18n.t("items", count: 3)
I18n.with_locale(:es) { I18n.t("hello") }
I18n.l(Time.utc, format: :short)

Time.use_zone("America/Sao_Paulo") { Time.current }
3.days.from_now
Date.current
```

For strings that JavaScript fills in, `I18n.raw("tool.parts")` returns the
translation with its `%{count}` placeholders untouched, and
`I18n.tree("tool.counts")` returns a whole subtree. In views, `raw_t` and
`i18n_json` wrap them; `i18n_json` is HTML-escaped for an attribute:

```erb
<div data-controller="counter" data-counter-labels-value="<%= i18n_json("tool.counts") %>"></div>
```

Locale-prefixed sites declare their locales in the router:

```crystal
r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
  l.get "/", HomeController, :index, as: :home         # /pt, /en
  l.get "/password-generator", ToolsController, :password, as: :password
  l.only_locales(:pt) do |pt|
    pt.get "/cpf-generator", ToolsController, :cpf     # /pt only; /en/cpf-generator is a 404
  end
end
```

Each request runs with `I18n.locale` set from the prefix, `password_path`
fills `:locale` from the current locale, and `/` redirects to the
`locale` cookie, then the best `Accept-Language` match, then the default
(`redirect_root: false` turns that off). `available_locales` and
`locale_path(:en)` in controllers and views give the locales the current
page exists in and its URL in another one;
`router.available_locales_for(path)` and `router.localized_routes` give
the same for any path, and feed `seo_tags` and `Saci::Sitemap`.

Locale files use the same nested YAML layout as Rails. Features include
fallback chains, pluralization rules, localized date and time formats,
and the `Accept-Language` header. Durations, calendar helpers, a small
`Date` type, inflections and `CurrentAttributes` are included too.

## Logging and metrics

```crystal
Saci.logger.info { "booted" }
Saci.filter_parameters += ["token", /^secret_/, "=code"]
Saci.unfiltered_path_parameters = ["code"]
Saci.tagged("worker-1") { ... }

r.get "/metrics", Metrics::Controller, :index    # JSON, or Prometheus with ?format=prom
```

Every request logs one line with the status, duration, method, path,
filtered params and request id. Filter entries are case-insensitive
substring matches, `Regex` entries match the key as given, and a leading
`=` matches the whole key (`"=code"` filters `code` without hiding
`postal_code`). `unfiltered_path_parameters` lists route parameter names
whose path value stays visible (for example `/sectors/:code`) while a
form or query field with the same name remains filtered. Every SQL
statement logs one line
with its duration (source `saci.sql`; turn it off with
`Saci.log_queries = false` or `SACI_LOG_QUERIES=0`). Text lines start with
the local time as `2026/11/14 03:15:02.494236` and are colored on a
terminal (`NO_COLOR` or `SACI_LOG_COLOR=0` disables, `SACI_LOG_COLOR=1`
forces). Set `SACI_LOG_FORMAT=json` for structured output, or
`SACI_LOG_SETUP=0` to keep Crystal's default log backend. In the test
environment specs append the same format to `log/test.log` instead of
printing between the runner's dots; `LOG_LEVEL` still selects the level
(`LOG_LEVEL=debug crystal spec`). `Notifications` publishes instrumentation events
(`process_action.saci`, `sql.saci`, `perform.saci`, ...) and the
slow-query logger subscribes to them. Metrics are kept in process
(requests, routes, jobs, cache, database gauges) and have no built-in
auth, so mount them behind your own gate.

### Production diagnostics

The opt-in diagnostics endpoint reports process RSS/threads from
`/proc/self/status`, `GC.stats` (heap size, free bytes, total bytes,
unmapped bytes, bytes since GC), the fiber count (single-threaded builds),
DB pool stats per registered database, and the largest in-process caches
Saci owns: per-model SQL text cache sizes, asset/Vite/importmap/Stimulus
manifest sizes and the I18n table size. It is disabled by default and
costs nothing unless you mount the route:

```crystal
# config/initializers/diagnostics.cr
Saci::Metrics.diagnostics_enabled = true
# Optional: require a token instead of trusting loopback only.
Saci::Metrics.diagnostics_token = ENV["SACI_DIAGNOSTICS_TOKEN"]?

# routes
r.get "/diagnostics", Saci::Metrics::DiagnosticsController, :index
```

`SACI_DIAGNOSTICS=1` enables it without an initializer and
`SACI_DIAGNOSTICS_TOKEN` sets the token. While disabled it answers `404`.
With a token configured, requests must send it in
`X-Saci-Diagnostics-Token` or `?token=` (timing-safe comparison). Without a
token only loopback clients (`127.0.0.0/8`, `::1`) are allowed; setting
`diagnostics_local_only = false` without a token denies every request.
The JSON response has `process` (`pid`, `rss_bytes`, `rss_kb`,
`vm_hwm_kb`, `vm_hwm_bytes`, `threads`), `gc`, `fibers`, `db.pools` and
`caches` (`sql`, `manifests`, `i18n`).

## Multithreading

```sh
saci serve --mt [--workers 4]     # compiles with -Dexecution_context
```

Generated entrypoints call `Saci.enable_multithreading!`. Without the
compile flag the call does nothing, so the same code runs single-threaded.
Transactions, locales, time zones and the auth context are scoped per
fiber, and shared registries are mutex-guarded.

## Environments, credentials, deployment

- `APP_ENV` selects `config/environments/<env>.cr` (`development`,
  `test`, `production`, `staging`). `Saci.env`, `Saci.production?` and
  `Saci.staging?` are available. Production and staging refuse to boot
  without a secret and never show detailed errors.
- In development and test, `.env` and `.env.<APP_ENV>` are loaded from
  the app root before any config file is read, both in the CLI and when
  the app boots (`require "saci"`), so commands such as `saci serve`,
  `saci runner` and `db:*` see the values. Real environment variables
  always win; `.env.<APP_ENV>` overrides `.env` for keys that are not
  already set. The files accept `KEY=value`, `export KEY=value`, single
  and double quotes (double quotes support `\n`, `\r`, `\t`, `\"` and
  `\\`), `#` comments and blank lines. Production and staging ignore
  `.env` files. `Saci::Dotenv.parse` and `Saci::Dotenv.load!` are
  available for custom loading.
- `config/credentials.yml.enc` plus `config/master.key` (or
  `RAILS_MASTER_KEY`). Read values with
  `Credentials.dig("aws.access_key")` and edit them with
  `saci credentials:edit`, or one key at a time with
  `saci credentials:set` (no editor needed).
- `saci new` generates a multi-stage Dockerfile, `bin/docker-entrypoint`,
  a Kamal 2 configuration (`config/deploy.yml`, `.kamal/secrets`), a
  GitHub Actions workflow, `config/server.yml`, public error pages and an
  optional devcontainer. `bin/thrust` documents the proxy setup; Saci
  does not bundle an HTTP/2 proxy.
- `saci new --db=postgres` (and `--geo`, which uses `postgis/postgis`)
  writes a `docker-compose.yml` database service on a free non-default
  `127.0.0.1` port, points the `config/database.yml` `DB_*` defaults at
  it, and makes `bin/setup` start it with `docker compose up -d --wait db`
  when Docker is available.
- The generated image builds on the same Ubuntu release as the Crystal
  image (so the binaries find their glibc), precompiles assets, runs as a
  non-root `saci` user and reads `RAILS_MASTER_KEY`. `config/deploy.yml`
  declares named volumes for `storage/` (and `db/` on SQLite) and notes
  `forward_headers: true` for proxies such as Cloudflare. See the
  generated README for `docker run`.
- `app.listen_gracefully(port, host, shutdown: Deploy::GracefulShutdown.new(timeout: 10.seconds))`
  waits for in-flight requests on SIGTERM. `Deploy.doctor` checks
  the secret, the database URL and writable directories.
- The generated Docker image, `config/deploy.yml` and systemd unit set
  `GC_MARKERS=2` for Boehm's parallel GC markers (the default starts one per
  core: 7 threads at boot in a small app; 2 keeps RSS and thread count lower
  without losing throughput). Generated apps can override it in
  `config/deploy.yml` or their unit file; the end-of-request diagnostics
  endpoint reports RSS, GC stats, threads and cache sizes when enabled (see
  [Logging and metrics](#logging-and-metrics)).

## Testing

```crystal
require "saci/testing"

load_fixtures :all
fixture :users, User

factory :post, Post do
  title { "Post #{Testing::Factory.sequence(:post)}" }
end

describe "posts" do
  transactional_tests

  it "publishes" do
    post = Testing::Factory.create_post
    assert_enqueued_jobs(1) { PublishJob.perform_later({id: post.id}) }
    travel_to(Time.utc(2026, 1, 1)) { Time.utc.year.should eq(2026) }
  end

  it "renders the index" do
    TestSession.serve(router) do |app|
      response = app.get("/posts")
      assert_select response, "h1", text: "Posts"
    end
  end
end
```

- `TestSession.serve(router)` starts the full middleware and
  router stack over real HTTP on an ephemeral port.
  `app.sign_in_as(user)` logs a user in for the following requests
  without posting the login form (`app.sign_in_as(staff, scope: :staff)`
  for a named scope; `app.sign_out(:staff)` signs out of one scope). After
  `saci generate authentication`, generated request specs call
  `sign_in(app)` from `spec/support/authentication_helper.cr`.
  `app.cable_client` sends the session's cookies along.
- `saci test` compiles the whole suite once into `tmp/.saci-test/specs`
  and reuses it until a file changes, so running one file or one line
  needs no compile. `saci test --watch` reruns the same specs after every
  change.
- `Saci::SystemTest.serve(router)` boots the real stack and drives
  headless Chrome/Chromium through the DevTools protocol. `saci generate
  system_test Checkout` writes a `spec/system/` skeleton:
  ```crystal
  Saci::SystemTest.serve(router) do |page|
    page.visit "/posts"
    page.fill_in "Title", with: "Hello"
    page.attach_file "Cover", "spec/fixtures/cover.png"
    page.click_on "Create"
    page.assert_text "Post created"
    page.assert_selector "h1", text: "Posts"
    page.within("form") { page.assert_selector "input[name=title]" }
    page.screenshot "tmp/posts.png"
  end
  ```
  `attach_file` finds the input by label, name, id or placeholder and
  sets it through the DevTools DOM domain. Native JS dialogs (`alert`,
  `confirm`, `prompt`) are accepted automatically so they do not hang
  `click_on`; call `dismiss_dialog` before the action that opens one
  (`page.dismiss_dialog` then `page.click_on "Delete"`), or
  `accept_dialog` to restore the default. `last_dialog_message` returns
  the message of the most recent dialog.
  Chrome comes from `CHROME_BIN` or the usual `google-chrome`/`chromium`
  command. Specs should `pending!` when `Saci::SystemTest.available?` is
  false, so the suite still runs on machines without a browser.
- Includes YAML fixtures (label references, ERB), factories with traits
  and associations, transactional tests with savepoints, assertions for
  mail, jobs, cable, changes and queries, time travel, `assert_select`,
  test database preparation, and per-worker databases for parallel runs.
- Generated apps run their specs with `APP_ENV=test` against a separate
  database.

## How Saci differs from Rails

Crystal is compiled and statically typed, which changes a few things:

- **No autoloading or in-process reload.** Files are required explicitly
  (generated apps use globs) and `saci serve --watch` rebuilds and
  restarts the binary. `saci console` compiles every line.
- **No `send`, `constantize` or `method_missing`.** Controllers, routes,
  jobs, mailboxes and models generate their dispatch code at compile time
  through macros and `inherited` hooks. Any public method on a controller
  that takes no arguments and no block becomes an action (block-taking
  methods, such as named `around_action` filters, never do). Avoid public
  zero-argument class methods in controllers.
- **Templates are compiled.** ECR is compiled into the binary and
  `<%= %>` does not escape.
- **Static types at the edges.** Columns, route helpers and job payloads
  are typed, and job arguments cross a JSON boundary.
- **No gem ecosystem.** Features that Rails apps usually get from gems
  (pagination, authorization, serializers, search, audit, fixtures and
  factories, JWT, 2FA, rate limiting, GraphQL) ship with the framework.

[COMING_FROM_RAILS.md](COMING_FROM_RAILS.md) maps Rails APIs and common
gems to their Saci equivalents and lists what is not supported.

## Developing Saci

```sh
shards install
crystal spec                                   # full suite (SQLite)
CRYSTAL_WORKERS=4 crystal spec -Dexecution_context
crystal tool format --check src spec
live/run.sh                                    # live PostgreSQL + MySQL harness
```

Specs that need Redis, PostgreSQL or MySQL are skipped unless
`REDIS_URL`, `PG_URL` or `MYSQL_URL` is set. See
[`live/README.md`](live/README.md) for the live database harness,
[ROADMAP.md](ROADMAP.md) for planned work and
[CHANGELOG.md](CHANGELOG.md) for release notes.

Source layout: `src/saci.cr` requires everything. Each subsystem lives in
`src/saci/<name>.cr`, with larger ones in a matching directory
(`record/`, `cli/`, `storage/`, `mailer/`, `mailbox/`, `graphql/`,
`office/`, `testing/`, `support/`, `middleware/`, `deploy/`). Specs
mirror that layout under `spec/`.

### Benchmarks

`bench/*.cr` are in-process allocation and throughput benchmarks. Each
scenario prints one tab-separated line:

```text
<scenario>\tbytes/op=<float>\tops/s=<float>
```

Run one directly with
`crystal build --release bench/http.cr -o /tmp/http-bench && /tmp/http-bench`
(add `--quick` or `SACI_BENCH_QUICK=1` for fewer iterations).
`bin/bench-check` builds every benchmark with `--release`, runs it and
compares `bytes/op` with `bench/baseline.json`:

```sh
bin/bench-check                 # fail above 10% growth
bin/bench-check --quick         # fewer iterations, used by the CI bench job
bin/bench-check --threshold 5   # change the threshold percentage
bin/bench-check --update        # regenerate bench/baseline.json
```

`ops/s` is printed but never gated. New scenarios and baseline entries no
longer printed warn without failing; `BENCH_THRESHOLD` configures the
default threshold. Allocation counts depend on the Crystal version and
target, so when Crystal is upgraded regenerate and commit the baseline
with `bin/bench-check --update` (CI uses Crystal 1.22). To add a
benchmark, add `bench/<name>.cr` printing the format above and run
`bin/bench-check --update`; every `bench/*.cr` is picked up except
`bench/check.cr` (the checker source). A scenario that cannot be made
stable can carry its own tolerance in the baseline as
`{"bytes_per_op": N, "tolerance": PCT}`.

## API documentation

The API reference is generated from the doc comments in `src/`:

```sh
shards install
script/docs.sh
```

It writes HTML to `docs/api/` (open `docs/api/index.html`, or serve the
directory with `python3 -m http.server -d docs/api`). The output is
gitignored and rebuilt by the `docs` CI job, which uploads it as the
`api-docs` artifact. Types and methods marked `:nodoc:` are internal
implementation details and are left out of the generated site.

## License

MIT
