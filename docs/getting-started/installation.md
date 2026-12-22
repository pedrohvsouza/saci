# Installation

This page covers what you need on your machine to build Saci apps: the
Crystal compiler, a few system libraries, and the `saci` command-line
tool. Once these are in place, continue with
[Your first app](first-app.md).

## Requirements

| Requirement | Notes |
|---|---|
| Crystal 1.22 | Saci is developed and tested with Crystal 1.22. Install it from [crystal-lang.org](https://crystal-lang.org/install/). |
| `libpcre2`, `libssl`, `libgc`, `zlib` | Linked by every Crystal program that uses regular expressions, TLS and HTTP. Usually installed with Crystal. |
| SQLite 3 | The default database. The development headers are needed at link time. |
| Git | `saci new` initializes a repository unless you pass `--skip-git`. |

Optional tools, needed only for the features that use them:

| Tool | Used by |
|---|---|
| Docker | `saci new --db=postgres` and `--db=mysql` write a `docker-compose.yml` with a database service; `bin/setup` starts it. |
| `mold` or `ld.lld` | Faster linking, which shortens every rebuild. `saci doctor` reports which linker is in use. |
| Node.js and npm | Apps with a Vite front end (`saci new --frontend=solid`, `saci serve --vite`). |
| libvips or ImageMagick | Image variants in [Storage](../guides/storage.md). |
| `poppler-utils`, `ffmpeg` | PDF and video previews in Storage. |

### Ubuntu and Debian

Install Crystal following the official instructions, then the libraries:

```sh
sudo apt-get install -y libpcre2-dev libssl-dev libgc-dev zlib1g-dev libsqlite3-dev git
sudo apt-get install -y mold          # optional, faster linking
```

### macOS

```sh
brew install crystal sqlite
```

Homebrew's Crystal formula brings the other libraries with it.

## Installing the CLI

The `saci` command creates apps, runs generators, migrations, the
development server and the test suite. Build it from a checkout of the
framework:

```sh
git clone https://github.com/pedrohvsouza/saci.git
cd saci
shards install
shards build saci --release
```

This writes `bin/saci`. Put it on your `PATH`, for example:

```sh
sudo install -m 0755 bin/saci /usr/local/bin/saci
saci --version
```

Generated apps also contain `bin/saci`, a small wrapper that runs the
`saci` found on your `PATH` (or the one named by `SACI_BIN`).

When the CLI's version differs from the Saci version locked in an app's
`shard.lock`, commands print a warning. Either install the matching
version of the CLI or run the app's own copy:

```sh
crystal run lib/saci/src/cli.cr -- db:migrate
```

## Adding Saci to an existing project

Add the shard to `shard.yml` and run `shards install`:

```yaml
dependencies:
  saci:
    github: pedrohvsouza/saci
    version: ~> 0.14.0
```

Then require it from your entrypoint:

```crystal
require "saci"
```

`require "saci"` loads the core: routing, controllers, views, records,
mailers, WebSockets, caching, security, I18n and the other subsystems
that need nothing beyond the standard library. Background jobs, recurring
jobs, storage, inbound email, one-time passwords, PostGIS and a few
database-backed adapters are opt-in and need their own require, such as
`require "saci/job"`. Each guide names the require it needs, and
`require "saci/all"` loads everything.

### Database drivers

SQLite support is built in. For PostgreSQL or MySQL, add the driver to
your app's `shard.yml` and require it before Saci:

```yaml
dependencies:
  pg:
    github: will/crystal-pg
    version: ~> 0.30.0
  # or
  mysql:
    github: crystal-lang/crystal-mysql
    version: ~> 0.17.0
```

```crystal
require "pg"
require "saci"
```

`saci new --db=postgres` and `--db=mysql` do this for you. See
[Databases](../guides/databases.md) for connection URLs and options.

## Checking your setup

Inside an app, `saci doctor` checks the environment without compiling
anything: the Crystal version and linker, the secret key and
credentials, the database URL, writable `storage/`, `log/` and `tmp/`
directories, the locked Saci version, and opt-in features used without
their require.

```sh
saci doctor           # warnings are advisory
saci doctor --strict  # exit 1 on warnings too (useful in CI)
```

## Next steps

- [Your first app](first-app.md) walks through creating and running an
  app.
- [Project structure](project-structure.md) explains each generated
  file.
- [Coming from Rails](../coming-from-rails.md) maps Rails concepts to
  Saci.
