# Saci

[![CI](https://github.com/pedrohvsouza/saci/actions/workflows/ci.yml/badge.svg)](https://github.com/pedrohvsouza/saci/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Saci is a full-stack web framework for [Crystal](https://crystal-lang.org).
It follows the conventions and vocabulary of Ruby on Rails (MVC,
`resources` routing, Active Record-style models, migrations, jobs,
mailers and channels) and builds them on Crystal's standard library, with
compile-time code generation in place of runtime metaprogramming.

Your app compiles into a single binary. SQLite works out of the box,
PostgreSQL and MySQL are supported, and Redis is optional. Beyond the
standard library, Saci depends only on `crystal-db` and the SQLite
driver: the Redis client, SMTP, JWT, XLSX and PDF support are small
pure-Crystal implementations, not extra C libraries.

```crystal
require "saci"

class Post < Record::Base
  column id : Int64, primary: true
  column title : String
  column published : Bool
  timestamps

  validates :title, presence: true
end

class PostsController < Controller
  def index
    render json: Post.where(published: true).order(created_at: :desc).limit(20).to_a
  end
end

router = Router.new.draw do |r|
  r.resources "posts", PostsController, only: [:index]
end

Record.connect("sqlite3://./blog.db")
Application.new(router).listen(3000)
```

## Features

| Area | What you get |
|---|---|
| HTTP | Router with resources, namespaces, constraints and named route helpers; controllers with filters, `rescue_from`, `respond_to` and strong parameters; a configurable middleware stack (CORS, host authorization, trusted proxies, static files with byte ranges, compression, health check, body limits). |
| Data | `Saci::Record` for SQLite, PostgreSQL and MySQL: associations, validations, callbacks, dirty tracking, exact decimals, enums, encrypted attributes, locking, bulk writes and `COPY`, migrations, schema snapshots, full-text search, pgvector, partitions and materialized views. Optional PostGIS module. |
| Views | Compiled ECR templates, layouts, partials, form builders, an asset pipeline with fingerprinting, fragment caching, Turbo Drive, Frames and Streams, Stimulus, import maps, Vite islands and PWA assets. |
| Background work | Jobs with in-process, inline, test, database and Redis adapters, retries, priorities, uniqueness, batches and continuations; recurring jobs; a dashboard. |
| Messaging | Mailers (SMTP, sendmail, SendGrid, Mailgun, Postmark, SES, DKIM, previews) and inbound email. WebSocket channels compatible with ActionCable clients, with in-process, Redis or database fan-out. |
| Security | CSRF protection, content security policy with nonces, secure headers, signed and encrypted cookies, session stores, `has_secure_password`, signed IDs, JWT, one-time passwords and TOTP, rate limiting, encrypted credentials. |
| Extras | File storage with S3 and image variants, rich text, GraphQL, XLSX, PDF and CSV, serializers, policies, search, audit trails, I18n and time zones, an HTTP client with caching and retries, metrics and structured logging. |
| Tooling | The `saci` CLI: app generator, code generators, database tasks, a development server that rebuilds on save, console and runner, credentials, diagnostics and local CI. A testing kit with fixtures, factories, transactional tests, request specs and browser system tests. |

## Getting started

You need Crystal 1.22 and the SQLite development library. Build the CLI
from this repository:

```sh
git clone https://github.com/pedrohvsouza/saci.git
cd saci
shards install
shards build saci --release
sudo install -m 0755 bin/saci /usr/local/bin/saci
```

Then create and run an app:

```sh
saci new blog                      # --db=postgres or --db=mysql for other databases
cd blog
saci generate model Post title:string body:text published:boolean
saci generate scaffold_controller Post title:string body:text published:boolean
saci db:migrate
saci serve --watch                 # http://localhost:3000/posts
```

[Your first app](docs/getting-started/first-app.md) walks through these
steps and explains what each one generates.

To add Saci to an existing project instead:

```yaml
dependencies:
  saci:
    github: pedrohvsouza/saci
    version: ~> 0.14.0
```

## Documentation

The [documentation](docs/README.md) covers every part of the framework:

- **Getting started:** [installation](docs/getting-started/installation.md),
  [your first app](docs/getting-started/first-app.md),
  [project structure](docs/getting-started/project-structure.md) and
  [coming from Rails](docs/coming-from-rails.md).
- **Guides:** [routing](docs/guides/routing.md),
  [controllers](docs/guides/controllers.md), [views](docs/guides/views.md),
  [models](docs/guides/models.md), [queries](docs/guides/queries.md),
  [associations](docs/guides/associations.md),
  [migrations](docs/guides/migrations.md), [jobs](docs/guides/jobs.md),
  [mailers](docs/guides/mailers.md), [security](docs/guides/security.md),
  [testing](docs/guides/testing.md), [deployment](docs/guides/deployment.md)
  and [more](docs/README.md#guides).
- **Reference:** the [CLI](docs/reference/cli.md), the
  [configuration](docs/reference/configuration.md) and the
  [upgrade guide](docs/upgrading.md).

## Examples

The `examples/` directory has runnable programs:

```sh
crystal run examples/basic_app.cr          # JSON API
crystal run examples/record_example.cr     # models and queries
crystal run examples/cable_example.cr      # WebSocket chat
crystal run examples/forem_lite_app.cr     # a community app that uses most subsystems
```

## How Saci differs from Rails

Crystal is compiled and statically typed, which shapes a few things:

- **No autoloading.** Files are required explicitly (generated apps use
  globs), and `saci serve --watch` rebuilds and restarts the binary when
  you save.
- **No runtime metaprogramming.** Routes, controllers, jobs and models
  generate their dispatch code at compile time with macros. Model
  columns are declared with their types.
- **Compiled templates.** ECR templates are compiled into the binary,
  and the compiler checks every variable they use. `<%= %>` does not
  escape HTML; use `h(...)`.
- **Batteries included.** Features Rails apps usually get from gems
  (pagination, authorization, serializers, search, audit, fixtures and
  factories, JWT, two-factor authentication, rate limiting, GraphQL) ship
  with the framework.

[Coming from Rails](docs/coming-from-rails.md) maps Rails APIs and
common gems to their Saci equivalents.

## Contributing

Bug reports, documentation fixes and pull requests are welcome. Read
[CONTRIBUTING.md](CONTRIBUTING.md) for how to run the test suite and the
benchmarks, and [SECURITY.md](SECURITY.md) to report a vulnerability
privately.

## License

Saci is released under the [MIT License](LICENSE).
