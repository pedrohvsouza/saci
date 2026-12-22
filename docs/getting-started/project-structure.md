# Project structure

`saci new` generates a regular Crystal project. This page explains what
each file and directory is for, and how the entrypoint boots the app.

## Overview

```text
blog/
├── src/
│   ├── blog.cr                 entrypoint
│   ├── controllers/            ApplicationController, HomeController, HealthController
│   ├── models/                 ApplicationRecord
│   ├── views/                  layouts/application.ecr, home/index.ecr
│   ├── jobs/                   ApplicationJob
│   ├── mailers/                ApplicationMailer
│   ├── channels/               ApplicationChannel
│   └── assets/                 application.css
├── config/
│   ├── environments/           development.cr, test.cr, staging.cr, production.cr
│   ├── initializers/           assets, content security policy, CORS, parameter filtering, trusted proxies
│   ├── locales/                en.yml, es.yml
│   ├── server.yml, server.cr   HTTP server settings
│   ├── database.yml            database settings per environment
│   ├── cache.yml, queue.yml, cable.yml, storage.yml, recurring.yml
│   ├── credentials.yml.enc     encrypted credentials
│   ├── master.key              key for the credentials (not committed)
│   ├── ci.cr                   local CI steps
│   └── deploy.yml              Kamal 2 deploy configuration
├── db/
│   ├── migrate/                migrations
│   ├── migrations.cr           generated list of migrations
│   ├── migrate.cr              standalone migration runner
│   └── seed.cr                 seed data
├── spec/
│   ├── spec_helper.cr
│   ├── models/ controllers/ integration/ mailers/ system/ fixtures/
│   └── app_spec.cr
├── bin/                        saci, setup, dev, ci, doctor, docker-entrypoint, kamal, systemd, thrust
├── public/                     error pages, robots.txt, precompiled assets
├── lib/tasks/                  your tasks (created when you generate one)
├── script/doctor.cr            pre-flight deployment checks
├── deploy/blog.service         systemd unit
├── Dockerfile, .dockerignore
├── .kamal/secrets
├── .github/workflows/ci.yml
├── storage/ log/ tmp/ vendor/
├── shard.yml, shard.lock
└── .tool-versions              pins Crystal for asdf/mise
```

## The entrypoint

`src/blog.cr` is the program the compiler builds. There is no hidden
boot process: everything the app does at startup is in this file, in
order.

1. **Requires.** `require "saci"`, the opt-in features the app uses
   (`require "saci/job"` is included by default), then
   `config/environments/*`, `config/initializers/*` and
   `config/server.cr`.
2. **App code.** The base classes first, then every file under
   `src/models`, `src/controllers`, `src/channels`, `src/jobs` and
   `src/mailers`, including subdirectories. Crystal has no autoloading:
   a file is part of the app because it is required, and the globs
   (`require "./models/**"`) pick up new files without editing the
   entrypoint. Base classes are required explicitly first because globs
   load files in alphabetical order.
3. **Database.** The URL comes from `config/database.yml` for the
   current `APP_ENV`, then `DATABASE_URL`, then a SQLite file under
   `db/`. `Record.connect(url)` opens the pool.
4. **Multithreading.** When `config/server.yml` asks for more than one
   thread, or `SACI_MT=1` is set, `Saci.enable_multithreading!` runs.
   It only takes effect in a binary built with `-Dexecution_context`
   (`saci serve --mt`).
5. **Routes.** `Router.new.draw do |r| ... end`. Generators insert new
   routes into this block.
6. **Workers.** With the durable `:db` job adapter, the job worker
   starts in the same process.
7. **Server.** `Application.new(router).listen_gracefully(port, host)`
   starts the HTTP server and drains in-flight requests on `SIGTERM`
   or `SIGINT`.

You can move the routes into `src/routes.cr` and require it from the
entrypoint; the CLI and the generators look for that file first.

## `src/`

| Path | Contents |
|---|---|
| `controllers/application_controller.cr` | Base class of your controllers (`< Saci::Controller`). Put filters and helpers shared by every controller here. |
| `controllers/health_controller.cr` | Answers `GET /up` for load balancers and container health checks. |
| `models/application_record.cr` | Base class of your models (`< Saci::Record::Base`). |
| `views/layouts/application.ecr` | The default layout. Templates render inside its `yield`. |
| `jobs/`, `mailers/`, `channels/` | Base classes for background jobs, mailers and WebSocket channels. |
| `assets/` | CSS, JavaScript and images, served from here in development and fingerprinted into `public/assets` for production by `saci assets:precompile`. |

Generators add `src/helpers/` (view helpers) and other directories as
needed. The CLI's `runner`, `console` and `task` commands load every
directory under `src/`, unless `config/application.yml` lists
`load_paths`.

Framework types are available without the `Saci::` prefix in app code
(`class PostsController < Controller`), because `require "saci"`
includes the `Saci` module at the top level. The generated base classes
and config files use the full name, so they keep compiling if you add a
model named like a framework type, such as `Session` or `Job`. Compile
with `-Dsaci_namespaced` to turn the include off.

## `config/`

| Path | Contents |
|---|---|
| `environments/<env>.cr` | Settings for one environment. Every file is required, and each one guards on `Saci.env`, so only the current environment's block runs. `APP_ENV` selects the environment (`development` by default). |
| `initializers/*.cr` | Code that runs at boot, after the environment files. |
| `server.yml` | Host, port, threads, `reuse_port` and timeouts per environment. `server.cr` loads it and applies the `HOST`, `PORT` and `SACI_*` environment variables on top. |
| `database.yml` | Database settings per environment. `DATABASE_URL` overrides them. |
| `cache.yml`, `queue.yml`, `cable.yml`, `storage.yml`, `recurring.yml` | Declarative settings for those subsystems, read with `Saci.config_for(:name)`. |
| `credentials.yml.enc`, `master.key` | Encrypted secrets and their key. Edit them with `saci credentials:edit`. Never commit `master.key`; in production, pass it as `RAILS_MASTER_KEY`. |
| `locales/*.yml` | Translations for [I18n](../guides/i18n.md). |
| `ci.cr` | Steps run by `saci ci` (format check, specs, build). |
| `deploy.yml` | [Kamal](../guides/deployment.md) deploy configuration. |

YAML files under `config/` may contain `<%= ENV["NAME"] %>` and
`<%= ENV.fetch("NAME", "default") %>` tags, which are replaced before
parsing. See [Configuration](../reference/configuration.md) for the
settings each file accepts.

## `db/`

| Path | Contents |
|---|---|
| `migrate/` | One file per migration, named `<timestamp>_<name>.cr`. |
| `migrations.cr` | Requires every migration. The CLI rebuilds it before migrating and whenever a generator adds a migration; do not edit it. |
| `migrate.cr` | The standalone program behind `saci db:migrate` and `db:rollback`. It loads the models but never starts the server. |
| `seed.cr` | Data for `saci db:seed`. |
| `schema.cr` | Snapshot of the database schema, written by `saci db:schema:dump`. |

Named databases keep their migrations in `db/<name>_migrate/`. See
[Migrations](../guides/migrations.md).

## `spec/`

`spec_helper.cr` sets `APP_ENV=test`, requires the app the same way the
entrypoint does, connects to the test database and runs pending
migrations. Specs are plain Crystal `spec` files; `saci test` runs them.
See [Testing](../guides/testing.md).

## `bin/`

| Script | What it does |
|---|---|
| `bin/saci` | Runs the `saci` CLI on your `PATH`, or the one in `SACI_BIN`. |
| `bin/setup` | `shards install`, `saci db:migrate` and `saci db:seed` (skip seeding with `SKIP_SEED=1`). With PostgreSQL or MySQL, it also starts the database container. |
| `bin/dev` | `saci serve --watch`. Extra arguments go to `saci serve`. |
| `bin/ci` | Runs `config/ci.cr` through `saci ci`. |
| `bin/doctor` | Pre-flight checks before deploying: secret, database URL, writable directories. |
| `bin/docker-entrypoint` | The container entrypoint: migrates the database, then runs the server. |
| `bin/kamal` | Runs Kamal 2. |
| `bin/systemd` | Prints the systemd unit, or installs it with `--install`. |

## Deployment files

`Dockerfile` builds a multi-stage image that compiles the app in release
mode, precompiles assets and runs as a non-root user. `config/deploy.yml`
and `.kamal/secrets` configure Kamal 2, and `deploy/<app>.service` is a
systemd unit for running the binary directly. `.github/workflows/ci.yml`
runs the specs on GitHub Actions. See [Deployment](../guides/deployment.md).

## Runtime directories

| Path | Contents |
|---|---|
| `storage/` | Uploaded files with the disk storage service. |
| `log/` | Log files. |
| `tmp/` | Build outputs of the CLI (`tmp/.saci-bin`, `tmp/.saci-test`), pid files and caches. `saci tmp:clear` removes the caches, pid files, sockets and screenshots and keeps the build outputs. |
| `public/` | Files served as they are: error pages, `robots.txt` and, in production, `public/assets`. |
