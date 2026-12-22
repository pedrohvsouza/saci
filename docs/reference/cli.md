# Command-line reference

The `saci` command creates apps, generates code, runs the development
server, the test suite, migrations and tasks, and manages credentials.
Run `saci help` for the list of commands and `saci help COMMAND` for the
options of one of them.

Commands that compile the app (`serve`, `test`, `runner`, `console`,
`task`, `ci`, `routes --boot` and the `db:*` commands) show a progress
line while the compiler runs and print its warnings or errors at the
end. The animation only runs on a terminal; set `SACI_SPINNER=0` to turn
it off or `SACI_SPINNER=1` to force it. These commands write their
wrapper programs to fixed paths under `tmp/`, so each compile reuses the
compiler's cache from the previous one.

Arguments after `--` go to the Crystal compiler, for example
`saci serve -- --error-trace` or `saci test -- -Dpreview_mt`.

Inside an app, every command reads `shard.lock` and warns when the
locked Saci version differs from the CLI's own version.

## Creating apps

### `saci new`

```text
saci new APP_NAME [--db=sqlite|postgres|mysql] [--geo] [--frontend=solid]
                  [--devcontainer] [--saci-path PATH] [--skip-shards] [--skip-git]
```

Generates a runnable app in `./APP_NAME`, runs `shards install` and
initializes a Git repository.

| Option | Effect |
|---|---|
| `--db=NAME` | Database: `sqlite` (default), `postgres` or `mysql`. Adds the driver shard and its require, sets the URL defaults in `config/database.yml` and, for PostgreSQL and MySQL, writes a `docker-compose.yml` database service on a free local port that `bin/setup` starts. |
| `--geo` | Adds PostGIS support (`require "saci/geo"`, the `postgis/postgis` image). Needs `--db=postgres`. |
| `--frontend=solid` | Adds a Vite + Solid front end in `frontend/` with islands. See [Frontend](../guides/frontend.md). |
| `--devcontainer` | Adds a `.devcontainer/` configuration. |
| `--saci-path PATH` | Depends on a local Saci checkout (`path:`) instead of the GitHub release. |
| `--skip-shards` | Does not run `shards install`. |
| `--skip-git` | Does not initialize a Git repository. |

See [Project structure](../getting-started/project-structure.md) for the
generated files.

### `saci app:update`

```text
saci app:update [--pretend] [--force]
```

Copies scaffold files that are missing from an existing app
(entrypoint, base classes, views, environment files, locales, specs, the
database runners) without overwriting your files. It asks before
changing a file you edited; `--force` overwrites differing files and
`--pretend` only shows what would change.

### `saci upgrade`

```text
saci upgrade [--dry-run]
```

Upgrades an app from Saci 0.13 to 0.14. It adds the `require
"saci/<feature>"` lines for the opt-in features the app uses to its
entrypoints and runners, and reports code that needs a manual change as
`file:line` with a link to the matching section of the
[upgrade guide](../upgrading.md). `--dry-run` prints the planned edits
as a diff. `note:` lines are informational. Exits 1 while manual items
remain.

## Generators

### `saci generate` (`saci g`)

```text
saci generate KIND NAME [field:type ...] [options]
```

| Kind | Writes |
|---|---|
| `model NAME [field:type ...]` | Model, migration and model spec. |
| `migration NAME [field:type ...]` | A migration. `AddXToY` names write `add_column`; `AddIndex...` names (or `--unique`) write `add_index`. |
| `controller NAME [action ...]` | Controller with the given actions and a request spec. |
| `scaffold NAME [field:type ...]` | Model and migration plus everything `scaffold_controller` writes: a full CRUD controller, ECR views, a request spec and a `resources` route. Running it again does not duplicate the route. |
| `scaffold_controller NAME [field:type ...]` | A full CRUD controller with ECR views (`index`, `show`, `new`, `edit`) for an existing model, a request spec and a `resources` route. |
| `resource NAME [field:type ...]` | Model, migration, a JSON controller and a route. |
| `admin NAME [field:type ...]` | A controller and views under the `/admin` namespace, with search on string columns, sortable headers and pagination. |
| `authentication [USER]` | Sessions, password reset, a `User` model and its migration. `--scope=NAME` generates a second, separately scoped login (for example `--scope=staff`). |
| `otp` | One-time password sign-in and two-factor authentication. |
| `channel NAME` | A WebSocket channel and its spec. |
| `job NAME` | A background job and its spec. |
| `mailer NAME` | A mailer and its spec. |
| `task NAME` | A task in `lib/tasks/` (`reports:daily` writes `lib/tasks/reports/daily.cr`). |
| `helper NAME` | A view helper module in `src/helpers/`. |
| `test NAME`, `integration_test NAME`, `system_test NAME` | Spec skeletons. |
| `benchmark NAME` | A benchmark in `benchmarks/`. |
| `application_record` | `src/models/application_record.cr`. |

Field types: `string`, `text`, `integer`, `bigint`, `float`, `boolean`
and `datetime`.

| Option | Effect |
|---|---|
| `--pretend` | Shows each file that would be written, with a preview, and writes nothing. |
| `--force` | Overwrites existing files without asking. |
| `--no-spec` (`--no-test`), `--no-migration`, `--no-model`, `--no-controller`, `--no-views`, `--no-route`, `--no-mailer` | Skip those files. |
| `--database=NAME` | Writes migrations to `db/<name>_migrate/`, the migrations of a named database. |

Generators rebuild `db/migrations.cr` and insert routes into the
router's `draw` block (in `src/routes.cr` when it exists, otherwise in
the entrypoint), reusing an existing `/admin` namespace. When there is
no `draw` block, they print the line to add instead.

When a target file exists with different content, the generator asks
`overwrite? [y/n/a/q]` on a terminal. Without a terminal it skips the
file with a warning, so scripts never hang; use `--force` in CI.

### `saci destroy`

```text
saci destroy KIND NAME [--pretend] [--force]
```

Removes the files a generator wrote, the routes it inserted and empty
directories it created, and rebuilds `db/migrations.cr`. It only removes
files the generator owns, and asks before removing one that differs from
what the generator would write now. Accepts the same kinds as
`generate`.

## Running the app

### `saci serve` (`saci s`)

```text
saci serve [--port N] [--host [HOST]] [--release] [--watch] [--watch-interval SECS]
           [--vite] [--vite-port N] [--no-vite] [--mt] [--workers N] [-- crystal flags]
```

Compiles and runs `src/<app>.cr`, passing `PORT` and `HOST` to the app.

| Option | Effect |
|---|---|
| `--port N` | Port to listen on (default 3000, from `config/server.yml`). When it is taken, the next free port is used. |
| `--host [HOST]` | Address to bind. `--host` alone binds every interface and prints the URLs other devices on the network can open. |
| `--release` | Compiles with optimizations. |
| `--watch` | Rebuilds and restarts the app when a file under `src/`, `config/` or `db/`, `shard.yml` or `shard.lock` changes, and also watches path dependencies such as a local Saci checkout. A failed build keeps the old process running until the next save. |
| `--watch-interval SECS` | How often `--watch` polls for changes. |
| `--vite` | Starts the Vite dev server from `frontend/` (installing packages when needed), passes its URL to the app and stops it when Saci exits. `--watch` does this automatically when `frontend/package.json` has a `dev` script. |
| `--vite-port N` | Vite port to use when it cannot be detected (default 5173). |
| `--no-vite` | Disables the automatic Vite dev server. |
| `--mt` | Compiles with multithreading (`-Dexecution_context`) and enables it at boot. |
| `--workers N` | Number of threads with `--mt`. |

### `saci routes`

```text
saci routes [--boot] [--expanded] [--grep PATTERN] [-- crystal flags]
```

Prints `VERB PATH -> Controller#action` for every route. By default it
reads `src/routes.cr` or the entrypoint without compiling, which misses
routes drawn in loops or helper methods. `--boot` compiles the app and
prints the routes the router actually holds, then exits before binding a
port. `--expanded` prints one block per route and `--grep` filters them.

### `saci runner`

```text
saci runner [--env=ENV] -e CODE [args]
saci runner [--env=ENV] FILE [args]
saci runner [--env=ENV] - [args]
```

Runs code with the models loaded and the database connected, without
starting the server. `-` reads the program from standard input. Arguments
after the file become `ARGV`. `--env=ENV` sets `APP_ENV`.

### `saci console`

```text
saci console [--env=ENV] [-e CODE | FILE]
```

An interactive prompt in the app's context. Crystal has no interpreter,
so each entry is compiled and run; put longer code in a file and use
`saci runner`. Inside the console, `:help` lists its commands
(`:models`, `:routes`, `:sql on|off`, `:env`, `:clear`, `:history`).
Multi-line blocks continue on a `*` prompt, and history is kept in
`tmp/.saci_console_history`.

### `saci task`

```text
saci task:list [PATTERN]
saci task NAME [args] [-- crystal flags]
```

Lists or runs tasks defined in `lib/tasks/**/*.cr` with the
`task "reports:daily" do ... end` DSL. Tasks run in the app's context
without starting the server; arguments before `--` become `ARGV`.

## Testing

### `saci test` (`saci t`)

```text
saci test [FILES | DIRS | FILE:LINE] [options] [-- crystal flags]
```

Runs the spec suite with `APP_ENV=test`. The whole suite is compiled once
into `tmp/.saci-test/specs` and reused until a file under `src/`,
`spec/`, `config/` or `db/`, `shard.yml` or `shard.lock` changes, so
running another file or line needs no new compile.

| Option | Effect |
|---|---|
| `--watch` | Runs the same specs again after every change. |
| `--rebuild` | Compiles even when nothing changed. |
| `--fail-fast`, `-e NAME`, `--order random`, `--tag TAG`, `-v`, `-p`, `--junit_output DIR` | Passed to the spec runner. |

Any other option, such as `--error-trace` or `-Dflag`, goes to the
compiler.

### `saci ci`

```text
saci ci [-- crystal flags]
```

Runs the steps in `config/ci.cr`, declared with `Saci::CI.step` (Crystal
code) and `Saci::CI.run` (a shell command), prints their timings and a
summary of failures, and exits 1 when a step fails.

### `saci views:check`

```text
saci views:check [PATH]
```

Checks ECR templates (default `src/views`) without compiling: block
helpers written as `<%= helper do %>`, ECR tags inside Crystal string
literals, `render_partial` and `render partial:` targets that do not
exist, and `layout: "name"` options in controllers with no
`layouts/name.ecr`. It reads templates with Crystal's own ECR lexer.
Prints each issue as `file:line` and exits 1 when it finds any, so it
can run in CI.

## Databases

All database commands work on the primary database by default. `--all`
also covers every named database registered through
`DATABASE_URL_<NAME>`, and `--database=NAME` targets one of them; named
databases keep their migrations in `db/<name>_migrate/`. See
[Migrations](../guides/migrations.md) and
[Databases](../guides/databases.md).

| Command | Effect |
|---|---|
| `db:migrate [--all \| --database=NAME]` | Runs pending migrations, then prints schema drift warnings. |
| `db:rollback [STEPS] [--all \| --database=NAME]` | Rolls back the last migration, or the last `STEPS`. |
| `db:migrate:status` | Lists migrations as up or down. |
| `db:version` | Prints the current schema version. |
| `db:create`, `db:drop` | Create or drop the database. `db:drop` refuses in production unless `--force` is given. |
| `db:prepare` | Creates the database if it is missing, then migrates (or loads the schema) and seeds a newly created database. |
| `db:setup` | Creates the database, loads the schema or migrates, and seeds. |
| `db:reset` | Drops the database and runs `db:setup`. |
| `db:seed` | Runs `db/seed.cr` (or `db/seeds.cr`) in the app's context. |
| `db:seed:replant` | Empties every table, then runs the seeds. |
| `db:fixtures:load` | Loads the YAML fixtures from `spec/fixtures` or `test/fixtures`. |
| `db:test:prepare` | Creates and prepares the test database, without seeding. |
| `db:schema:dump [--all \| --database=NAME]` | Writes the schema to `db/schema.cr`, a standalone program that recreates it on any supported database. |
| `db:schema:load [--database=NAME]` | Runs `db/schema.cr` against the database. |
| `db:schema:check [--all] [--ignore=NAME]` | Compares the database with the models and exits 1 when tables or columns are missing on either side. `--ignore` skips schemas or tables that have no models. |
| `db:schema:cache:dump` | Writes `db/schema_cache.yml`. |
| `dbconsole [--open]` | Prints the connection URL; `--open` starts `sqlite3` on a SQLite database. |

`db:migrate` and `db:rollback` run `db/migrate.cr`, a program that loads
the models but never starts the server.

Database tasks print a summary instead of every SQL statement. Pass
`--verbose` to any `db:` command, or set `SACI_LOG_QUERIES=1`, to see the
queries.

## Credentials

Credentials are stored encrypted in `config/credentials.yml.enc` with
the key in `config/master.key` or the `RAILS_MASTER_KEY` environment
variable. See [Deployment](../guides/deployment.md).

| Command | Effect |
|---|---|
| `credentials:edit [EDITOR]` | Decrypts the file into `$EDITOR` and encrypts it again on save. |
| `credentials:show` | Prints the decrypted file. |
| `credentials:keygen` | Generates a new key. |
| `credentials:get KEY` (`credentials:fetch`) | Prints one dotted key (`aws.access_key`), or writes it to a file with `--to PATH`. Exits 1 when the key is missing. |
| `credentials:set KEY VALUE`, `credentials:set KEY --stdin` | Writes one dotted key without an editor. `--stdin` keeps the value out of the shell history. |
| `credentials:unset KEY` | Removes a key. |
| `secret` | Prints a random value for `SECRET_KEY_BASE`. |

## Assets and front end

| Command | Effect |
|---|---|
| `assets:precompile [--source DIR] [--output DIR] [--skip-frontend]` | Copies `src/assets` into `public/assets`, once under a fingerprinted name (`application-<sha256>.css`) and once under the plain name, writes a manifest, and adds `.gz` copies of compressible files of 1 KB or more. When the app has `frontend/package.json`, runs `npm run build` first. |
| `assets:clobber` | Removes the files `assets:precompile` wrote. |
| `importmap:install [--path=PATH] [--no-application]` | Writes `config/importmap.json`. |
| `importmap:pin NAME [--to=PATH] [--preload]` | Adds a pin. |
| `importmap:pin_all_from DIR [--under=NAME]` | Pins every file in a directory. |
| `importmap:json` | Prints the import map. |

In development nothing needs compiling: `/assets/*` is served from
`src/assets`. See [Frontend](../guides/frontend.md).

## Diagnostics and maintenance

| Command | Effect |
|---|---|
| `doctor [--strict] [--json]` | Checks the toolchain and linker, the secret and credentials, the database URL, writable directories, the locked Saci version and opt-in features used without their require. `--strict` exits 1 on warnings; `--json` prints a machine-readable report. |
| `about` | Saci and Crystal versions, app name, environment and database URL. |
| `stats` | Files and lines per source directory. |
| `notes` | `TODO`, `FIXME` and `OPTIMIZE` comments in `src/`, `spec/`, `config/`, `db/` and `lib/`. |
| `middleware` | The HTTP handler chain as the app builds it. |
| `initializers`, `initializers:run NAME\|all` | Lists the initializers, or runs them in the app's context. |
| `dev:cache [--on \| --off]` | Turns caching on or off in development (`tmp/caching-dev.txt`). |
| `time:zones [--local]` | Lists time zone names. |
| `log:clear`, `tmp:clear` | Empty `log/` and the caches in `tmp/`. |
| `restart` | Touches `tmp/restart.txt`. |
| `version` | Prints the CLI version. |
