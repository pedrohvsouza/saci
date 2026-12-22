# Testing

Saci builds on Crystal's `spec` standard library with full-stack HTTP request testing, headless browser system tests, YAML fixtures, factories, transactional rollback, time travel, and assertion helpers for jobs, mailers, WebSockets, and OTP. Use this guide to configure your test suite and run it locally or in CI.

Core features (`Saci::TestSession`, `Saci::SystemTest`, `Saci::Mailer` test deliveries, and `Saci::CI`) ship with `require "saci"`. The testing DSL (`Saci::Testing`: fixtures, factories, transactional tests, time travel, `assert_select`, and block assertions) is spec-only and opt-in:

```crystal
require "saci"
require "saci/testing" # also requires "spec" and "saci/job"
```

Feature-specific test helpers are required alongside their feature: `require "saci/cable_testing"`, `require "saci/otp"`, `require "saci/job"`, and `require "saci/mailbox"`.

## Test environment setup

Generated apps configure `spec/spec_helper.cr` to set `APP_ENV=test` before `require "saci"` so `.env.test` and `config/environments/test.cr` take effect:

```crystal
require "spec"
ENV["APP_ENV"] = "test"
require "sqlite3"
require "saci"
require "saci/job"
require "saci/testing"
require "file_utils"

# Route spec logs to log/test.log (set SACI_LOG_SETUP=0 to disable)
Saci.setup_spec_logging(default_level: :warn) unless ENV["SACI_LOG_SETUP"]? == "0"

require "../config/environments/*"
require "../config/initializers/*"
require "../src/models/application_record"
require "../src/controllers/application_controller"
require "../src/channels/application_channel"
require "../src/jobs/application_job"
require "../src/mailers/application_mailer"
require "../src/models/**"
require "../src/controllers/**"
require "../src/channels/**"
require "../src/jobs/**"
require "../src/mailers/**"
require "../db/migrations"

FileUtils.mkdir_p("db")
db_url = Saci::ConfigFile.database_url("test") || ENV.fetch("DATABASE_URL", "sqlite3://./db/myapp_test.db")
Saci::Record.connect(db_url)
Saci::I18n.reload!
Saci::Record::Migrator.migrate(Saci::Record.connection.as(DB::Database), SACI_MIGRATIONS)
Saci::Job.queue_adapter = :test
Saci::Mailer.delivery_adapter = :test
```

`config/environments/test.cr` sets `Saci.log_level = :warn`, `Saci.log_requests = false`, `Saci.show_detailed_exceptions = false`, and `Saci::Record.bcrypt_min_cost = true` (faster password hashing in specs).

### Test database lifecycle

When using `require "saci/testing"`, `Saci::Testing.prepare_database!` manages opening, migrating, and resetting the test database. It resolves the URL from `SACI_TEST_DATABASE_URL`, then `DATABASE_URL`, then `SACI_TEST_DB` (default `tmp/saci_test.db`):

```crystal
Spec.before_suite do
  Saci::Testing.prepare_database!(fresh: true)
end
```

| Parameter (`prepare_database!`) | Default | Description |
| --- | --- | --- |
| `url` | `Saci::Testing.database_url` | Connection URL override. |
| `migrations` | Registered migrations | Array of `Saci::Record::Migration.class` to run. Migrations defined after `require "saci/testing"` self-register; register earlier ones with `Saci::Testing.register_migrations(CreateUsers, CreatePosts)`. |
| `schema` | `nil` | Optional path to a `.sql` schema file executed after migrations (`Saci::Testing.load_schema!` / `load_schema_sql!`). |
| `clean` | `false` | When `true`, deletes all rows from all tables (except `schema_migrations`) after setup. |
| `fresh` | `false` | When `true` on a `sqlite3://` URL, deletes the existing SQLite file (and `-wal`/`-shm`) before connecting. |

Other lifecycle helpers:

- `Saci::Testing.maintain_test_schema!` — runs pending migrations without dropping data and returns newly applied migration names.
- `Saci::Testing.restore_database!` — restores the test database as the ORM's primary connection if another spec replaced it.
- `Saci::Testing.close_opened_database!` — closes the connection opened by `prepare_database!`.

### Database isolation: transactional tests and cleanup

Wrap each example in a database transaction that rolls back automatically by calling the `transactional_tests` macro inside a `describe` block (requires `require "saci/testing"`):

```crystal
describe Post do
  transactional_tests

  it "persists inside the transaction and rolls back afterwards" do
    Post.create!(title: "Draft")
    Post.count.should eq(1)
  end
end
```

You can also wrap arbitrary blocks with `Saci::Testing.transactional { ... }`. Nested calls use `SAVEPOINT`s so inner blocks roll back independently of outer transactions. Check whether the current fiber is inside a transaction with `Saci::Testing.in_transaction?`.

Because `transactional_tests` always rolls back, deferred `after_commit` callbacks never fire unless you trigger them explicitly:

```crystal
Saci::Testing.transactional do
  User.create!(name: "Ada")
  Saci::Testing.flush_after_commit! # executes deferred after_commit hooks now
end
```

When a spec tests real commit behavior, multi-connection requests across threads/fibers, or browser tests where the server handles requests on separate fibers, truncate tables between examples instead of using `transactional_tests`:

- `Saci::Testing.clean_database!` — deletes all rows (preserving `schema_migrations`) and clears the loaded fixture registry.
- `Saci::Record.clean_database!` — deletes all rows on the primary connection.
- `Saci::Record.clean_all!` — deletes all rows across primary and all named databases in multi-DB apps (see [Databases](databases.md)).

## Fixtures and factories

Both fixtures and factories require `require "saci/testing"`.

### YAML fixtures

Store one YAML file per table under `spec/fixtures/` (override the directory with `SACI_FIXTURES_PATH` or the `path:` argument). Each top-level key is a fixture label:

```yaml
# spec/fixtures/teams.yml
alpha:
  name: Alpha

# spec/fixtures/users.yml
alice:
  name: Alice
  email: alice@example.com
  team_id: teams.alpha # explicit table.label reference

# spec/fixtures/posts.yml
hello:
  title: Hello
  user_id: alice       # infers users table from user_id
```

Register fixture loading and define typed accessors at file or module scope (Crystal does not allow `def` inside a `describe` block):

```crystal
load_fixtures :all            # or: load_fixtures :teams, :users, :posts (alias: fixtures)
fixture :users, User          # defines users(:label) -> User and users?(:label) -> User?
fixture :posts, Post

describe Post do
  transactional_tests

  it "resolves fixture associations" do
    posts(:hello).user_id.should eq(users(:alice).id)
    users?(:nobody).should be_nil
  end
end
```

Fixture loader behavior:

- **Label references:** `*_id` columns accept `table.label` or a plain `label` (which infers the pluralized table name, or falls back to a unique label match across loaded tables). Forward references across files resolve automatically; cycles or missing labels raise `Saci::Testing::Fixtures::FixtureLoadError`.
- **Timestamps and defaults:** Omitted columns use database defaults; `created_at` and `updated_at` are filled automatically from `Saci::Testing.current_time` when present on the table.
- **UUID primary keys:** Tables with UUID `id` columns automatically receive deterministic v5 UUIDs derived from the label when `id` is omitted.
- **No ERB:** Fixture files are plain YAML. Values containing `<%` raise `FixtureLoadError`; use plain values and label references instead.
- **Keys starting with `_`:** Ignored for metadata conventions.

Programmatic helpers include `Saci::Testing::Fixtures.load(path_or_dir, table: nil, delete_existing: true)`, `Fixtures.reload!`, `Fixtures.id_for(table, label)`, `Fixtures.rows(table)`, and `Fixtures.loaded_labels`.

### Factories

Define factories at file or module scope with the `factory` macro. Pass the model class explicitly, or omit it when the camelized factory name matches the model constant in scope:

```crystal
factory :team do
  name "Core"
end

factory :user, User do
  name "Alice"
  email { "user#{Saci::Testing::Factory.sequence(:email)}@example.com" }
  admin false
  belongs_to :team, :team

  trait :admin do
    admin true
  end
end

factory :author, User do
  name "Author"
  has_many :posts, :post, count: 2, foreign_key: "user_id"
end
```

Inside a `factory` block you can declare:

- **Static attributes:** `admin false`
- **Lazy blocks:** `email { |ctx| "u#{ctx.sequence(:email)}@example.com" }` (0 or 1 `Factory::Context` argument)
- **Sequences:** `sequence :email, "user%d@example.com"` or `sequence :slug { |n| "post-#{n}" }`
- **Traits:** `trait :admin do ... end` (plain attributes only; associations are not supported inside traits)
- **Associations:** `belongs_to :team, :team, foreign_key: "team_id"` (alias: `association`) and `has_many :posts, :post, count: 2, foreign_key: "user_id"`

The `factory` macro generates both untyped (`Saci::Record::Base`) and typed helpers on `Saci::Testing::Factory`:

```crystal
# Typed helpers generated for `factory :user, User`
unsaved = Saci::Testing::Factory.build_user(name: "Bob")
admin   = Saci::Testing::Factory.create_user(:admin, name: "Carol")
attrs   = Saci::Testing::Factory.attributes_for_user(:admin)

# Generic methods (accept up to 3 traits, or use build_with_traits / create_with_traits)
users = Saci::Testing::Factory.create_list(:user, 3, :admin)
drafts = Saci::Testing::Factory.build_list(:user, 2)

# Reset global sequence counters when needed
Saci::Testing::Factory.reset_sequences!
```

`build` builds `belongs_to` targets without saving them (so foreign keys remain unset) and skips `has_many` children. `create` saves `belongs_to` targets first, assigns their foreign keys, saves the record, and then creates `has_many` children. `attributes_for` evaluates attributes and traits without saving or evaluating associations.

## Request and integration specs

`Saci::TestSession.serve(router)` boots the full middleware stack (`Saci::Application#handler`) over real HTTP on `127.0.0.1` using an ephemeral port (`port: 0`), yields a `TestSession`, and closes both client and server on exit:

```crystal
require "./spec_helper"

describe "Posts API" do
  before_each { Saci::Record.clean_database! }

  it "creates and fetches a post" do
    router = Saci::Router.new.draw do |r|
      r.resources "/posts", PostsController
    end

    Saci::TestSession.serve(router) do |app|
      created = app.post("/posts", json: {title: "Hello"})
      created.status_code.should eq(201)

      id = JSON.parse(created.body)["id"].as_i64
      shown = app.get("/posts/#{id}")
      shown.status_code.should eq(200)
      JSON.parse(shown.body)["title"].should eq("Hello")
    end
  end
end
```

Pass a private `config : Saci::Configuration` to isolate middleware or configuration changes from other specs:

```crystal
config = Saci::Configuration.new
config.hosts = ["example.test"]

Saci::TestSession.serve(router, config: config) do |app|
  app.get("/", HTTP::Headers{"Host" => "example.test"}).status_code.should eq(200)
end
```

`TestSession` wraps a single `HTTP::Client`, which is not shareable across fibers; for concurrent load specs, create one session or `HTTP::Client` per fiber.

### HTTP verbs and headers

`TestSession` provides `get`, `head`, `options`, `post`, `put`, `patch`, `delete`, and a generic `request(method, path, headers: nil, body: nil)`. Every method returns `HTTP::Client::Response`.

`post`, `put`, `patch`, `delete` and `request` also take `form:` (a `Hash(String, String)` or NamedTuple, sent URL-encoded) or `json:` (any JSON-serializable value), which set the body and `Content-Type` for you:

```crystal
app.post("/posts", form: {"title" => "Hello"})
app.patch("/posts/1", json: {title: "Renamed"})
```

### Cookies, sessions, and authentication

- `app.cookies` (`HTTP::Cookies`) is sent as the `Cookie` header on every request unless the request passes its own `Cookie` header.
- `app.track_cookies = true` stores `Set-Cookie` headers from responses back into `app.cookies` (and deletes expired/empty cookies), matching browser behavior. It is `false` by default.
- `app.sign_in_as(user, scope: :default)` writes a real session cookie through `Saci::Session.store` (including `session_token` when `user` responds to it) and enables `track_cookies`:

```crystal
Saci::TestSession.serve(router) do |app|
  app.sign_in_as(user)
  app.get("/dashboard").status_code.should eq(200)

  # Named authentication scopes can coexist in the same session
  app.sign_in_as(staff, scope: :staff)
  app.sign_out(:staff) # signs out only :staff; default scope stays signed in
  app.sign_out         # clears the entire session cookie
end
```

After running `saci generate authentication`, generated request specs use `sign_in(app)` from `spec/support/authentication_helper.cr` (or `spec/support/<scope>_authentication_helper.cr` for named scopes), which wraps `app.sign_in_as`. See [Authentication](authentication.md).

### CSRF in request specs

Generated apps set `Saci::CSRF.allow_forgery_protection = false` in `config/environments/test.cr`, so request specs post without a token. To test the protection itself, turn it back on for the example. Controllers using `protect_from_forgery` verify a double-submit token in the `saci_csrf` cookie against either the `X-CSRF-Token` request header or the `authenticity_token` parameter (see [Security](security.md)). Either fetch a form page with `track_cookies = true` or set a generated token directly:

```crystal
Saci::TestSession.serve(router) do |app|
  token = Saci::CSRF.generate_token
  app.cookies << HTTP::Cookie.new(Saci::CSRF::COOKIE_NAME, token)

  headers = HTTP::Headers{
    "Content-Type" => "application/x-www-form-urlencoded",
    Saci::CSRF::HEADER_NAME => Saci::CSRF.mask(token),
  }
  resp = app.post("/posts", headers, "title=Verified")
  resp.status_code.should eq(302)
end
```

### File uploads

Send `multipart/form-data` bodies using `post` with a boundary header so `params.file(...)` parses the upload:

```crystal
boundary = "SACIBOUND"
body = String.build do |io|
  io << "--" << boundary << "\r\n"
  io << %(Content-Disposition: form-data; name="avatar"; filename="photo.png") << "\r\n"
  io << "Content-Type: image/png\r\n\r\n"
  io << png_bytes << "\r\n"
  io << "--" << boundary << "--\r\n"
end
headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{boundary}"}
resp = app.post("/uploads", headers, body)
```

### HTML, change, difference, and query assertions

With `require "saci/testing"`, these assertion helpers are available directly inside `it` blocks:

- **`assert_select(html_or_response, selector, text: nil, count: nil, message: nil)`:** Parses HTML and matches tag names, `#id`, `.class` (multiple), `[attr=value]`, and descendant combinators (`div#main p.lead`). `text:` matches collapsed whitespace exactly (`String`) or by `Regex`. When `count:` is omitted, asserts at least one matching element.
- **`assert_changes(proc, from: ..., to: ...) { ... }` / `assert_no_changes(proc) { ... }`:** Asserts whether a value returned by `-> { ... }` changed (optionally checking `from:` and/or `to:`).
- **`assert_difference(proc, delta = 1) { ... }` / `assert_no_difference(proc) { ... }`:** Asserts a numeric delta.
- **`assert_queries(count) { ... }` / `assert_no_queries { ... }`:** Counts ORM SQL statements executed in the current fiber inside the block.

```crystal
Saci::TestSession.serve(router) do |app|
  assert_queries(1) do
    resp = app.get("/posts")
    assert_select resp, "h1", text: "Posts"
    assert_select resp, "ul li.post", count: 2
  end
end

assert_difference(-> { Post.count }, 1) do
  Post.create!(title: "New")
end

assert_changes(-> { post.reload.title }, from: "New", to: "Updated") do
  post.update!(title: "Updated")
end
```

## System and browser tests

`Saci::SystemTest` (included in core `require "saci"`) boots the real router via `TestSession` and drives headless Chrome or Chromium over the DevTools Protocol.

Generate a browser spec skeleton with:

```sh
saci generate system_test Checkout
```

This writes `spec/system/checkout_test.cr` (run explicitly with `saci test spec/system/checkout_test.cr`; rename to `*_spec.cr` if you want bare `saci test` to include it).

### Browser discovery and skipping when unavailable

`Saci::SystemTest.browser` checks `CHROME_BIN`, then `google-chrome`, `google-chrome-stable`, `chromium`, `chromium-browser`, `chrome`, and `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`. Guard specs with `Saci::SystemTest.available?` so machines without a browser mark them pending rather than failing:

```crystal
describe "Checkout" do
  it "submits the form" do
    pending! "Chrome/Chromium not found (set CHROME_BIN)" unless Saci::SystemTest.available?

    Saci::SystemTest.serve(router, timeout: 10.seconds) do |page|
      page.visit "/posts/new"
      page.fill_in "Title", with: "Hello"
      page.attach_file "Cover", "spec/fixtures/cover.png"
      page.click_on "Create"
      page.assert_text "Post created"
      page.assert_selector "h1", text: "Hello"
      page.screenshot "tmp/posts.png"
    end
  end
end
```

`Saci::SystemTest.serve(router, host: "127.0.0.1", port: 0, config: Saci.config, timeout: 5.seconds)` launches a fresh isolated browser profile per call and terminates the browser and temporary profile in `ensure`. To drive an already-running server or customize viewport dimensions, use `Saci::SystemTest.new(base_url, timeout: 5.seconds, browser: nil, window_size: "1280,900")`.

### Page actions

| Method | Description |
| --- | --- |
| `visit(path)` | Navigates to a relative path or absolute URL and waits for `document.readyState == "complete"`. |
| `click_on(target)` | Clicks an element matching a CSS selector or a link/button (`a`, `button`, submit/button `input`, `[role="button"]`) whose text matches or includes `target`, then waits for load. |
| `fill_in(field, with: value)` | Finds an input, textarea, or select by `<label>` text, `name`, `id`, or `placeholder`, sets its value, and dispatches `input` and `change` events. |
| `check(field)` / `uncheck(field)` | Sets a checkbox's `checked` state and dispatches `input` and `change`. |
| `choose(field)` | Selects a radio button and dispatches `input` and `change`. |
| `select_option(field, with: value)` | Selects an `<option>` by its `value` attribute on a `<select>` element. |
| `attach_file(field, path)` | Sets a file input via DevTools `DOM.setFileInputFiles`, falling back to `DataTransfer` for sandboxed browsers (such as Snap Chromium) that cannot read host `/tmp` paths. |
| `within(selector) { ... }` | Scopes subsequent actions and assertions to the element matching `selector`. |
| `dismiss_dialog` / `accept_dialog` | Native JS dialogs (`alert`, `confirm`, `prompt`) are accepted automatically so they do not block `click_on`. Call `dismiss_dialog` immediately before the action that triggers a dialog to dismiss the next one (one-shot); `accept_dialog` restores the default. |
| `execute_script(js)` | Evaluates JavaScript (awaiting Promises) and returns `JSON::Any`. |
| `screenshot(path)` | Captures a PNG screenshot to `path` and returns `path`. |

### Page assertions and inspection

| Method | Description |
| --- | --- |
| `assert_text(text, timeout: @timeout)` | Polls until `text` appears in the current scope; raises `Saci::SystemTest::Error` on timeout. |
| `assert_no_text(text, timeout: @timeout)` | Polls until `text` is absent from the current scope. |
| `assert_selector(selector, text: nil, timeout: @timeout)` | Polls until an element matches `selector` (and optionally contains `text`). |
| `assert_no_selector(selector, timeout: @timeout)` | Polls until no element matches `selector`. |
| `has_text?(text)` / `has_selector?(selector, text: nil)` | Immediate boolean checks without waiting. |
| `current_url` / `current_path` / `title` / `page_source` | Returns current window URL, pathname, `document.title`, or outer HTML. |
| `last_dialog_message` | Returns the message string of the most recent JS dialog, or `nil`. |

## Testing background jobs

Background jobs are opt-in (`require "saci/job"`, also pulled in by `require "saci/testing"`). See [Background jobs](jobs.md) for job definitions and adapters.

Two queue adapters are intended for specs:

- **`:test`** — records enqueued jobs in memory without running them. Inspect via `Saci::Job.enqueued_jobs(queue: nil)` (array of named tuples with `job`, `payload`, `queue`, `priority`, `wait_until`, `tenant`) and clear via `Saci::Job.clear_enqueued!`.
- **`:inline`** (alias `:immediate`) — executes `perform_later` synchronously in the caller's fiber. Scope temporary switches with `Saci::Job.with_adapter(:inline) { ... }`.

With `require "saci/testing"`, use the block assertions (which temporarily switch to `:test` for enqueue assertions and `:inline` for perform assertions, then restore the previous adapter):

```crystal
assert_enqueued_jobs(1) do
  PublishJob.perform_later({post_id: 42})
end

assert_enqueued_with(job: PublishJob, args: {post_id: 42}) do
  PublishJob.perform_later({post_id: 42})
end

assert_no_enqueued_jobs { }

assert_performed_jobs(1) do
  PublishJob.perform_later({post_id: 42})
end

assert_performed_with(job: PublishJob, args: {post_id: 42}) do
  PublishJob.perform_now({post_id: 42})
end

assert_no_performed_jobs { }
```

## Testing mailers

`Saci::Mailer` is in core (`require "saci"`). Set `Saci::Mailer.delivery_adapter = :test` in `spec/spec_helper.cr` to capture delivered `Saci::Mailer::Mail` objects in memory instead of writing files or opening SMTP connections (see [Mailers](mailers.md)):

```crystal
before_each { Saci::Mailer.clear_deliveries! }

it "sends a welcome email" do
  UserMailer.welcome("ada@example.com").deliver_now
  Saci::Mailer.deliveries.size.should eq(1)
  Saci::Mailer.deliveries.last.to.should eq(["ada@example.com"])
end
```

Two assertion modules are available depending on what you require:

1. **Via `require "saci/testing"` (included globally):**
   - `assert_emails(count) { ... }` and `assert_no_emails { ... }` (temporarily forces `:test` delivery adapter).
   - `assert_enqueued_email_with(to: nil, subject: nil, body: nil) { ... }` (temporarily forces `:test` job adapter and inspects enqueued `Saci::Mailer::DeliveryJob` payloads).
2. **Via `include Saci::Mailer::TestHelpers` (no `saci/testing` required):**
   - `assert_emails(count = 1) { ... }` and `assert_no_emails { ... }`.
   - When `require "saci/job"` is also loaded: `assert_enqueued_emails(count = 1) { ... }` and `assert_enqueued_email_with(UserMailer, :welcome, params: {"email" => "ada@example.com"}, queue: "mailers") { ... }`.

For inbound email specs using Action Mailbox (`require "saci/mailbox"`), `include Saci::Mailbox::TestHelpers` provides `create_inbound_email_from_mail`, `create_inbound_email_from_source`, `create_inbound_email_from_fixture`, `perform_processing`, `assert_emails_received`, `assert_no_emails`, and `clear_inbound_emails!`.

## Testing WebSockets

`Saci::Cable` (core) provides `Saci::Cable::TestClient`, `Saci::Cable::TestServer` (alias `Saci::Cable::TestAdapter`), and `Saci::Cable::TestHelpers`. To add `app.cable_client` and `app.cable_server` to `Saci::TestSession`, require `saci/cable_testing`:

```crystal
require "saci"
require "saci/cable_testing"
```

`Saci::Cable::TestServer` is a `Saci::Cable::Server` subclass with `record_broadcasts = true`. Pass it to `r.cable` to capture broadcasts in isolation:

```crystal
server = Saci::Cable::TestServer.new
router = Saci::Router.new.draw do |r|
  r.cable "/cable", ChatChannel, server: server
end

Saci::TestSession.serve(router) do |app|
  app.sign_in_as(user)
  client = app.cable_client # sends session cookies from app.cookies
  begin
    app.assert_no_broadcasts("chat:1", server)

    identifier = client.subscribe("ChatChannel", {"room" => "1"})
    app.assert_has_stream("chat:1", server)

    client.send_message(identifier, {text: "hello"})
    msg = client.next_message(timeout: 2.seconds)
    msg["message"]["text"].as_s.should eq("hello")

    app.assert_broadcasts("chat:1", 1, server)
    app.broadcasts("chat:1", server).first["text"].as_s.should eq("hello")

    app.assert_reject_connection do
      app.cable_client.subscribe("UnknownChannel")
    end
  ensure
    client.close
  end
end

server.clear_broadcasts # alias: server.clear!
```

| Helper on `Saci::Cable::TestHelpers` (`TestSession`) | Description |
| --- | --- |
| `cable_client(path: "/cable", headers: HTTP::Headers.new)` | Connects a synchronous `Saci::Cable::TestClient` with the session's `cookies` attached unless `headers` includes `Cookie`. Methods: `subscribe`, `send_message`, `unsubscribe`, `next_message`, `close`. |
| `broadcasts(stream, server: Saci::Cable.server)` | Returns recorded `Array(JSON::Any)` payloads for `stream`. |
| `assert_broadcasts(stream, count, server: ...)` / `assert_no_broadcasts(stream, server: ...)` | Asserts the total recorded broadcast count on `server` for `stream`. |
| `assert_has_stream(stream, server: ...)` / `assert_has_stream_for(record, prefix: nil, server: ...)` | Asserts an active subscription on the stream (or on `Saci::Cable.broadcasting_for(record, prefix)`). |
| `assert_reject_connection { ... }` / `assert_reject_connection(connection)` | Asserts a block raises `Saci::Cable::RejectedError`, returns `false`, or yields a closed/rejected `Connection`. |
| `open_connections(server: ...)` / `open_connections_count(server: ...)` / `assert_no_open_connections(server: ...)` | Inspects or asserts open WebSocket connections on `server`. |

When `require "saci/testing"` is loaded, top-level block assertions are also available against `Saci::Cable.server`: `assert_broadcasts(stream, count) { ... }`, `assert_no_broadcasts(stream = nil) { ... }`, `assert_has_stream(stream)`, and `assert_no_streams`. See [WebSockets](websockets.md) for channels and connection authentication.

## Testing OTP

OTP is opt-in (`require "saci/otp"`). Switch to the `:test` delivery method and include `Saci::OTP::TestHelpers` to capture codes in memory without calling external SMS providers (see [Authentication](authentication.md)):

```crystal
require "saci"
require "saci/otp"

include Saci::OTP::TestHelpers

describe "Phone login" do
  before_each do
    Saci::OTP.delivery_method = :test
    Saci::OTP.clear_deliveries!
  end

  it "verifies the sent code" do
    assert_otp_sent(1) do
      Saci::OTP.send_code("+15550100001", purpose: :login)
    end

    code = last_otp_code("+15550100001").not_nil!
    message = last_otp_message("+15550100001").not_nil!
    message.purpose.should eq("login")

    Saci::OTP.verify("+15550100001", code, purpose: :login).should be_true
    assert_no_otp_sent { }
  end
end
```

`Saci::OTP.deliveries`, `Saci::OTP.last_delivery(to = nil)`, `Saci::OTP.last_code(to = nil)`, and `Saci::OTP.clear_deliveries!` are also callable directly on `Saci::OTP`. Both `last_code` and `last_delivery` normalize `to` with `Saci::OTP.normalize_phone`.

## Time travel and freezing

With `require "saci/testing"`, per-fiber time travel helpers are included at the top level:

```crystal
travel_to(Time.utc(2026, 1, 1, 12, 0, 0)) do
  Time.current.year.should eq(2026)
  Time.utc.year.should eq(2026)
  Date.current.to_s.should eq("2026-01-01")

  travel(2.hours) do
    Time.current.hour.should eq(14)
  end
end

freeze_time do
  now = Time.current
  sleep 10.milliseconds
  Time.current.should eq(now)
end

# Non-block form (automatically reset after each example via Spec.after_each)
travel_to(Time.utc(2026, 6, 1))
travel_back
```

Key details:

- **What moves:** `Time.current`, `Time.now`, no-argument `Time.utc`, no-argument `Time.local`, `Date.current` / `Date.today`, and ORM `created_at`/`updated_at` timestamps. Explicit-date constructors (`Time.utc(2026, 1, 1)`) are unchanged.
- **Per-fiber stack:** Travel state is stored on `Fiber.current`, so spawned fibers keep real time unless they travel themselves, and nested `travel_to` / `travel` / `freeze_time` blocks restore one level at a time.
- **Automatic cleanup:** `require "saci/testing"` installs a `Spec.after_each` hook that calls `Saci::Testing.travel_back` (and `Saci::Testing::Queries.reset!`) so non-block calls cannot leak between examples.

## Running tests locally and in CI

### `saci test`

`saci test` (alias `saci t`) compiles your spec suite once into `tmp/.saci-test/specs` and fingerprints the compiler, build flags, spec files, and watched app files. Subsequent runs reuse that binary with `APP_ENV=test` until a file changes, so filtering to one file or line needs no recompile:

```sh
saci test                                # run all spec/**/*_spec.cr
saci test spec/models                    # run a directory
saci test spec/models/post_spec.cr:42    # run a single line/group
saci test --watch                        # rerun on file changes
saci test --rebuild                      # force recompilation
saci test --fail-fast --order random     # pass Crystal spec runner flags
saci test -- -Dexecution_context         # forward compiler flags after --
```

`saci test` forwards Crystal's spec runner options (`--fail-fast`, `-v`/`--verbose`, `-p`/`--profile`, `--tap`, `--dry-run`, `--list-tags`, `--color`/`--no-color`, `-e`/`--example`, `-l`/`--line`, `--location`, `--tag`, `--order`, `--junit_output`) to the compiled binary and compiler options to `crystal build`.

### Local CI with `config/ci.cr` and `saci ci`

Generated apps include `config/ci.cr` using the `Saci::CI` DSL, runnable via `saci ci` or `bin/ci`:

```crystal
# config/ci.cr
Saci::CI.step "Format" do
  status = Process.run("crystal", args: ["tool", "format", "--check", "src", "spec", "config", "db", "script"])
  Saci::CI.fail!("crystal tool format reported changes") unless status.success?
end

Saci::CI.run "Specs", "crystal spec --no-color"
Saci::CI.run "Build", "crystal build src/myapp.cr -o tmp/ci-build"
```

- `Saci::CI.step(name) { ... }` runs compiled Crystal in-process; fail with `Saci::CI.fail!(message)` or `Saci::CI.check(condition, message)`.
- `Saci::CI.run(name, command)` (or `Saci::CI.run(command)`) executes a shell command and fails on a non-zero exit status.
- `saci ci` executes every registered step in order, prints per-step timing and a failure summary, and exits `1` if any step fails.

Generated apps also ship `.github/workflows/ci.yml` running `shards install`, `crystal tool format --check`, and `crystal spec` on pushes and pull requests.

### Multithreaded specs

Run specs with Crystal's multithreaded execution context enabled using any of:

```sh
bin/ci --execution-context
SACI_EXECUTION_CONTEXT=1 bin/ci
crystal spec -Dexecution_context
saci test -- -Dexecution_context
```

### Parallel test processes

Crystal's `crystal spec` runner runs in a single OS process. To split a large suite across multiple processes without SQLite WAL contention, `Saci::Testing.parallelize` clones the prepared SQLite test database into per-worker files (`<base>_0.db`, `<base>_1.db`, ...) keyed by `SACI_TEST_WORKER`:

```crystal
# spec/spec_helper.cr
Spec.before_suite do
  Saci::Testing.parallelize(workers: 4)
end
```

Without `SACI_TEST_WORKER`, `parallelize` prepares the base SQLite file, checkpoints its WAL, and clones it for each worker. When `SACI_TEST_WORKER=N` is set, the process opens only its own worker database.

Generate a runnable parallel CI script with `Saci::Testing::ParallelPlan`:

```crystal
plan = Saci::Testing.parallelize(workers: 4, spec_files: Dir.glob("spec/**/*_spec.cr").sort)
plan.write_ci_script("bin/ci-parallel")
```

`ParallelPlan#shards` distributes spec files round-robin across workers, `ParallelPlan#commands` returns the per-worker `SACI_TEST_WORKER=N crystal spec ...` commands, and `write_ci_script` writes an executable bash script that runs all workers concurrently and exits non-zero if any worker fails. For PostgreSQL or MySQL, configure separate database URLs per worker via `SACI_TEST_DATABASE_URL` or `DATABASE_URL` instead of SQLite file cloning.
