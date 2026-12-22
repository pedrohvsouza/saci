# Saci documentation

Saci is a full-stack web framework for Crystal with the conventions of
Ruby on Rails. These guides explain how to build, test and deploy an app
with it. If you are new to Saci, start with the getting-started pages in
order.

## Getting started

- [Installation](getting-started/installation.md): Crystal, system
  libraries and the `saci` CLI.
- [Your first app](getting-started/first-app.md): a small blog, from
  `saci new` to passing specs.
- [Project structure](getting-started/project-structure.md): every
  generated file and how the app boots.
- [Coming from Rails](coming-from-rails.md): where each Rails concept and
  common gem lives in Saci, and what is not supported.

## Guides

### Handling requests

- [Routing](guides/routing.md): resources, namespaces, constraints and
  route helpers.
- [Controllers](guides/controllers.md): actions, parameters, rendering,
  filters, sessions, cookies and error handling.
- [Views](guides/views.md): ECR templates, layouts, partials, forms,
  helpers, SEO and rich text.
- [Frontend](guides/frontend.md): Turbo, Stimulus, import maps, Vite and
  islands.
- [WebSockets](guides/websockets.md): channels, streams and broadcasting
  across processes.

### Data

- [Models](guides/models.md): columns and types, enums, dirty tracking,
  encryption and read-only models.
- [Queries](guides/queries.md): the query interface, scopes, batches,
  locking and raw SQL.
- [Associations](guides/associations.md): `belongs_to`, `has_many`,
  `through`, polymorphic associations and eager loading.
- [Validations](guides/validations.md) and
  [Callbacks](guides/callbacks.md).
- [Migrations](guides/migrations.md): schema changes, indexes,
  PostgreSQL features and schema snapshots.
- [Databases](guides/databases.md): SQLite, PostgreSQL and MySQL,
  multiple databases, transactions and bulk loads.
- [Search](guides/search.md): full-text search and vector search.
- [Multi-tenancy](guides/multi-tenancy.md): scoping records by tenant.
- [Maps and PostGIS](guides/geo.md): spatial columns, queries, GeoJSON
  and vector tiles.

### Background work and messaging

- [Background jobs](guides/jobs.md): adapters, retries, uniqueness,
  batches and recurring jobs.
- [Mailers](guides/mailers.md): sending email, delivery services,
  previews and inbound email.
- [Storage](guides/storage.md): file uploads, attachments, variants and
  S3.
- [Fetching remote data](guides/fetching-remote-data.md): an HTTP client
  with caching, retries and resumable downloads.

### Security

- [Security](guides/security.md): CSRF, content security policy, secure
  headers, cookies, rate limiting and secrets.
- [Authentication and authorization](guides/authentication.md):
  passwords, sessions, one-time passwords, two-factor authentication,
  policies and audit trails.

### More features

- [Caching](guides/caching.md): cache stores, fragment caching, page
  caching and HTTP caching.
- [Internationalization](guides/i18n.md): translations, localized routes
  and time zones.
- [GraphQL](guides/graphql.md)
- [Spreadsheets, PDF and CSV](guides/office-and-pdf.md)

### Testing, operations and performance

- [Testing](guides/testing.md): request specs, fixtures, factories,
  system tests and test helpers.
- [Logging and metrics](guides/logging-and-metrics.md): request and SQL
  logs, instrumentation, metrics and diagnostics.
- [N+1 query detection](guides/n-plus-one.md)
- [Deployment](guides/deployment.md): environments, credentials, Docker,
  Kamal and systemd.
- [Performance](guides/performance.md): multithreading, GC tuning and
  benchmarks.
- [Compile times](guides/compile-times.md): keeping rebuilds fast.

## Reference

- [Command-line reference](reference/cli.md): every `saci` command and
  its options.
- [Configuration reference](reference/configuration.md):
  `Saci.configure`, middleware, server settings and environment
  variables.
- [Upgrading to 0.14](upgrading.md): what changed and what to edit in an
  existing app.
- [Changelog](../CHANGELOG.md) and [roadmap](roadmap.md).

## API reference

The API reference is generated from the doc comments in `src/`:

```sh
shards install
script/docs.sh
```

It writes HTML to `docs/api/` (open `docs/api/index.html`). The output
is not committed; the `docs` CI job builds it and uploads it as the
`api-docs` artifact. Types and methods marked `:nodoc:` are internal
and left out.
