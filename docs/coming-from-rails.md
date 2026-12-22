# Coming from Rails

Saci uses Rails vocabulary on purpose, so most concepts carry over. This
guide covers what is different: how a Saci app is put together, where
each Rails component lives, which gems are already built in, and what is
not supported.

## Mental model

| Rails | Saci |
|---|---|
| Ruby, interpreted, autoloaded | Crystal, compiled into one binary; files are `require`d (generated apps use globs) |
| `rails server` (Puma, Rack) | `saci serve` runs your entrypoint; `Application#listen` on stdlib `HTTP::Server` |
| Edit, then refresh | `saci serve --watch` rebuilds and restarts in a few seconds |
| `rails console` | `saci console` compiles each line; `saci runner` runs scripts in app context |
| `config/application.rb` | `src/<app>.cr`, `config/environments/*.cr`, `config/initializers/*.cr`, `Saci.configure` |
| `config/routes.rb` | `Router.new.draw { \|r\| ... }`, optionally `Routes.define` for compile-time helpers |
| `app/models`, `app/controllers`, `app/views` | `src/models`, `src/controllers`, `src/views` (ECR) |
| `db/schema.rb` | `db/schema.cr` (`saci db:schema:dump`) |
| Gems | Shards, compiled from source; many common gems have built-in equivalents |

## Language-level differences

- **No runtime reflection.** There is no `send`, `constantize`,
  `method_missing` or `eval`. Controller dispatch, job lookup, mailbox
  routing, polymorphic associations and named routes are generated at
  compile time by macros and `inherited` hooks. As a result:
  - Any public method on a controller that takes no arguments and no
    block is an action. Make helpers private or give them parameters.
    Methods that take a block (such as a named `around_action`
    filter) are never actions.
  - Avoid public zero-argument class methods in controllers.
  - Dynamic finders are declared explicitly: `define_finders :email`.
- **Static types.** Model columns carry types
  (`column title : String`) and every attribute is nilable. Job
  payloads, mailer params and cache values cross a JSON or tagged-string
  boundary, so pass ids and scalars, not objects.
- **Symbols are compile-time.** Crystal cannot turn a string into a
  symbol at runtime. APIs that take symbols (locales, roles, params keys)
  also accept strings, and `Hash#symbolize_keys` returns an
  indifferent-access wrapper.
- **ECR, not ERB.** Templates are compiled into the binary, so you cannot
  edit them at runtime. `<%= %>` does **not** escape; use `h()`. Helpers
  that build HTML escape their own arguments.
- **Shared-heap concurrency.** Fibers, optionally across threads with
  `-Dexecution_context`. There are no worker processes, so request state
  must live in the request, a fiber-local slot, or the database. Saci's
  own state (transactions, locale, time zone, `Current`, auth context)
  is scoped per fiber.

## Instance variables and ECR

ECR is not interpreted at runtime. `render_template` expands `ECR.embed`
inside the action method, so a template can read controller instance
variables (`@post`) and the action's local variables (`post`). There is no
Rails-style `assigns` hash.

Crystal infers each instance variable's type from every assignment to it
in the controller class, not per action:

- An ivar assigned only in an action is still nilable: the compiler adds
  `Nil` because it is not initialized in every `initialize` or by a
  class-body default. `@post = Post.find(...)` in `show` therefore makes
  `@post` a `Post?`; `@post.title` in the view does not compile.
- A class-body default (`@post = Post.new`) is a catch-all initializer:
  the slot is non-nilable for every action and the view can call methods
  on it directly. `assigns` declares those defaults once:

  ```crystal
  class PostsController < ApplicationController
    assigns posts: [] of Post, post: Post.new

    def index
      @posts = Post.all.to_a
      render_template :index
    end

    def show
      @post = Post.find(params["id"])
      render_template :show
    end
  end
  ```

- `@post : Post` alone is not a default. It must also be assigned in every
  `initialize` or by a class-body default; otherwise the compiler rejects
  it as "not initialized directly in all of the `initialize` methods".
- `assigns current_user : User?` declares an explicit nilable slot
  (`User? = nil`). The view must guard it:
  `<% if user = @current_user %>...<% end %>`.
- A base controller slot that children assign must be declared nilable or
  with a default: `@current_user = nil` infers `Nil`; use
  `assigns current_user : User?`.
- Empty collections need an element type: `@posts = [] of Post`, not
  `@posts = []`.
- Assigning from an action (`assigns post: Post.find(...)`) only sets a
  slot declared in the class body; it does not establish the type, because
  Crystal guesses types outside method bodies.

Prefer action locals when you do not need the value in other methods:

```crystal
def show
  post = Post.find(params["id"])
  render_template :show
end
```

```erb
<h1><%= h(post.title) %></h1>
```

## Component map

Rails namespaces its framework classes (`ActionController::Base`,
`ActiveRecord::Base`). Saci's live in the `Saci` module, which
`require "saci"` includes at the top level, so app code writes the short
names used below:

```crystal
class PostsController < Controller   # Saci::Controller
end

class Post < Record::Base            # Saci::Record::Base
end
```

Module methods keep the prefix, like `Rails.logger`: `Saci.config`,
`Saci.logger`, `Saci.env`. Top-level names your app defines win, so an app
`Session` model stays yours, and `Time` and `DB` are always the stdlib and
crystal-db ones. Compile with `-Dsaci_namespaced` to keep every framework
type behind `Saci::`.

| Rails component | Saci |
|---|---|
| Action Dispatch routing | `Router`: `resources`, `resource`, `namespace`, `scope`, `member`/`collection`, `shallow`, `concern`, `direct`, `resolve`, `mount`, constraints, optional segments, redirects |
| Rack middleware | `config.middleware` with plain `HTTP::Handler`s. Built in: CORS, HostAuthorization, RemoteIp, Static, gzip, SSL, request body limit, `/up`, exceptions app |
| Action Controller | `Controller`: filters (including `around_action` and `prepend_*`), `rescue_from`, `respond_to`, `render`, `redirect_back`, strong params / `params.expect`, `rate_limit`, `allow_browser`, HTTP auth, conditional GET |
| Action View | ECR templates, layouts, partials, `content_for`, form builders, tag/text/number/date helpers, fragment caching |
| Asset pipeline (Propshaft) | `Assets` manifest with fingerprinted names and tag helpers |
| importmap-rails, Turbo, Stimulus | `Importmap`, `Turbo` (frames and streams), vendored Turbo Drive and Stimulus subsets |
| Active Record | `Record::Base`: associations, validations, callbacks, dirty tracking, enums, nested attributes, locking, bulk writes, batching, `explain`, multiple databases |
| Active Record migrations | `Record::Migration` (reversible `change`, `change_table`, `reversible`, `revert`, introspection, PostgreSQL native types) plus `db/schema.cr` |
| Active Job / Solid Queue | `Job` with the `:db` adapter (`SKIP LOCKED` claims, dead letters, priorities, uniqueness, batches, continuations) and `Recurring` |
| Action Mailer | `Mailer::Base` (SMTP, sendmail, SendGrid/Mailgun/Postmark/SES, DKIM, attachments, callbacks, previews) |
| Action Mailbox | `Mailbox` |
| Active Storage | `Storage` (disk, S3, mirror services, blobs, `has_one_attached`/`has_many_attached`, direct uploads, vips/ImageMagick variants, PDF/video previews) |
| Action Text | `RichText` (sanitized storage, attachments) |
| Action Cable / Solid Cable | `Cable` (in-process, Redis or database fan-out) |
| Rails.cache / Solid Cache | `Cache` (memory, Redis, database), `PageCache` |
| Active Support | durations, time zones, `Date`, inflections, core extensions, `CurrentAttributes`, notifications, I18n |
| Credentials | `config/credentials.yml.enc`, `saci credentials:*` |
| `rails new` / generators | `saci new`, `saci generate`, `saci destroy`, `saci app:update` |
| Minitest helpers | `saci/testing`: fixtures, factories, transactional tests, assertions, time travel, `assert_select`, `TestSession` |
| Kamal / Thruster | Kamal 2 config generated by `saci new`; `bin/thrust` documents the proxy setup (no bundled proxy) |

## Common gems and their Saci equivalents

| Gem | Saci |
|---|---|
| Devise, Sorcery, `has_secure_password` | Auth helpers (`login`, `current_user`, `require_login`), Devise-style scopes (`Saci::Auth.scope(:staff)`, `require_login :staff`, `current_user(:staff)`), `has_secure_password`, `authenticate_by`, `generates_token_for`, `saci g authentication [--scope=staff]` |
| Pundit, CanCanCan, ActionPolicy | `Policy` (roles, `can`, scopes), `authorize!`, `policy_scope` |
| ActiveModel::Serializers, Jbuilder | `Serializer(T)` |
| Ransack | `Search` with `searchable_attributes` |
| PaperTrail, Audited | `Auditable` |
| Kaminari, Pagy | `Pagination` |
| Sidekiq, GoodJob | `:db` or `:redis` job adapter |
| sidekiq-cron, whenever | `Recurring` |
| Rack::Attack | `Throttle` |
| rack-cors | `Middleware::CORS` |
| graphql-ruby | `GraphQL` |
| caxlsx, Prawn, csv | `Office` (XLSX, PDF, CSV) |
| jwt, rotp | `JWT`, `TOTP`, `has_two_factor` |
| FactoryBot, fixtures | `Testing::Factory`, `Testing::Fixtures` |
| Capybara, Selenium | `Saci::SystemTest` (headless Chrome via the DevTools protocol) |
| pg_search, Searchkick (basic search) | `search_scope` + `add_search_index` (PostgreSQL `tsvector`, SQLite FTS5) |
| neighbor (pgvector) | `t.vector`, `Saci::Vector`, `nearest_neighbors` |
| acts_as_tenant | `acts_as_tenant :column`, `Saci::Tenant.with_tenant` / `without_tenant`, `set_current_tenant_by` (raw SQL is not scoped) |
| Faraday + faraday-retry, Down | `Saci::Fetch` (retries, conditional GET, resumable downloads, SHA-256) |
| ActiveAdmin, Administrate | `saci g admin` scaffold |
| Sentry hooks | `Saci.error_reporter = ->(ex : Exception) { ... }` |

## API differences worth knowing

- **Models**
  - Declare columns in the model: `column name : Type`, and `timestamps`.
  - Callbacks: `before_validation`, `before_/after_save`,
    `before_/after_create`, `before_/after_update`,
    `before_/after_destroy`, `around_save/create/update/destroy` and
    `after_commit` (`on: :create | :update | :destroy`). Halt a save or
    destroy with `throw_abort` instead of `throw :abort`. There is no
    `after_validation`, `after_initialize`, `after_find`, `prepend:` or
    `if:`/`unless:` on callbacks.
  - `scope :published, -> { where(published: true) }` works and chains
    (`Post.published.recent`, `author.posts.published`). Lambda arguments
    need types: `scope :by, ->(id : Int64) { where(author_id: id) }`.
  - `default_scope { where(deleted_at: nil) }` and `unscoped` (also the
    block form) work. `new` does not copy the default scope's `where`
    values into the record.
  - `encrypts :ssn` and `encrypts :email, deterministic: true,
    downcase: true` work on `String` columns. Keys come from
    `Saci::Record::Encryption.primary_key=`/`deterministic_key=`, the
    credentials `record_encryption.primary_key`/`deterministic_key`, or
    `secret_key_base`; `previous_keys` handles rotation. There is no
    `ignore_case:`, compression or `encrypted_attribute?`, and
    `update_all`/`insert_all` write values unencrypted.
  - `blind_index :national_id, key: :national_id_index, normalize: ...`
    (in the spirit of the `blind_index` gem) keeps only a versioned HMAC
    in `national_id_bidx` and lets `where`/`find_by` look the value up
    through it. Keys live under `hmac_keys` in the credentials.
  - Single-table inheritance works as in Rails: subclass a model whose
    table has a `type` column (`class Car < Vehicle`). Subclasses share
    the table, store their full class name in `type`, only see their own
    rows and their subclasses' rows, and the base class loads each row as
    the class it names. `inheritance_column :kind` picks another column,
    `inheritance_column nil` turns it off. A subclass is only known once
    it is compiled in, so `require` every subclass (there is no
    autoloading). Uniqueness validations check the whole table. There is
    no `becomes` or `sti_class_for`.
  - Use `model_enum` instead of `enum` (`enum` is a reserved word in
    Crystal).
  - `t.references` does not add a foreign key unless you pass
    `foreign_key: true`.
  - SQLite cannot add a foreign key or check constraint to an existing
    table. Declare them inside `create_table`.
- **Controllers**
  - `params["id"]?` returns a nilable `String`. Nested data comes from
    `params.require(...).permit(...)`, `params.expect(...)` and
    `params.dig(...)`.
  - The empty-array form of `permit` needs a type annotation:
    `tags: [] of String`.
- **Rendering**
  - `render_template :show` replaces implicit rendering. An action that
    never renders returns a 500 that tells you so.
  - Templates see controller ivars (`@post`) and action locals. Prefer
    locals; `assigns` declares typed view slots once. See
    [Instance variables and ECR](#instance-variables-and-ecr).
  - `render_partial("comments/comment", collection: list)` renders a
    collection.
  - Partial files have no leading underscore: `render_partial("shared/header")`
    reads `src/views/shared/header.ecr`, not `_header.ecr`.
  - `<% content_for(:head) do %>...<% end %>` and `capture` work with ECR
    blocks as in ERB. Print the slot with `<%= content_for(:head) %>`.
  - Assets live in `src/assets` (served directly in development).
    `saci assets:precompile` replaces `rails assets:precompile`.
- **Routes**
  - Routes are values, not a global file. Draw them on a router and pass
    the router to `Application`.
  - Compile-time helpers need `Routes.define`. Otherwise use
    `path_for(:post, id)`.
- **Mailers**
  - Actions are class methods (`def self.welcome`). Use `with(...)` for
    parameterized mailers.
- **Jobs**
  - `perform(payload : JSON::Any)` takes a single JSON payload.
    `perform_later` accepts named tuples and hashes, and records are
    encoded as GlobalID references.
- **Testing**
  - `Saci::SystemTest.serve(router) { |page| ... }` is the browser-driven
    equivalent of a Capybara system test. `visit`, `fill_in`, `check`,
    `select_option`, `click_on`, `within`, `assert_text` and
    `assert_selector` cover the common DSL; `screenshot` saves a PNG.
    Chrome/Chromium is needed only when a system test runs, and
    `SystemTest.available?` lets a spec `pending!` otherwise.
- **Drivers**
  - Saci never requires a database driver. Add `pg` or `mysql` to your
    app's `shard.yml` and require it yourself (`saci new --db=...` does
    this).

## Not supported

- Autoloading, in-process code reloading, a real REPL, and breakpoints or
  step debugging. These depend on runtime evaluation, which Crystal does
  not have.
- Engines and Rack middleware gems.
- `delegated_type`, composite primary keys,
  async queries, `strict_loading`,
  `store_accessor` and `normalizes`.
- GIS types in core. PostGIS columns, spatial queries and vector tiles
  are the optional `saci/geo` module (see the [PostGIS guide](guides/geo.md)).
- A bundled HTTP/2 proxy in place of Thruster.
