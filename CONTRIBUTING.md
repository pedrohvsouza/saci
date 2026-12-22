# Contributing to Saci

Thanks for helping improve Saci. This guide covers how to set up a
checkout, run the test suite and benchmarks, and get a change merged.

## Ground rules

- Open an issue before starting a large change (a new subsystem, a new
  public API or a breaking change), so the design can be agreed on
  before you write the code.
- Keep pull requests focused: one feature or fix per pull request, with
  no unrelated refactoring or reformatting.
- Every behavior change comes with specs. Bug fixes start with a spec
  that fails without the fix.
- Saci depends only on the Crystal standard library, `crystal-db` and
  `crystal-sqlite3`. A change that adds a shard or links a new C library
  needs a strong reason; discuss it in an issue first.

## Setting up

You need Crystal 1.22 (the version CI uses) and the libraries the
compiler links against: `libpcre2`, `libssl`, `libgc` and `zlib`.

```sh
git clone https://github.com/pedrohvsouza/saci.git
cd saci
shards install
shards build saci          # optional: builds bin/saci from your checkout
```

Run `bin/saci doctor` from an app to check the toolchain, including
whether a fast linker is available.

## Running the specs

The suite is large. Compiling every spec file into one binary takes a
lot of memory (several gigabytes), so during development run the files
that cover your change:

```sh
crystal spec spec/router_spec.cr spec/controller_spec.cr
```

Also run them under multithreading, which is how half of CI runs:

```sh
CRYSTAL_WORKERS=4 crystal spec -Dexecution_context spec/router_spec.cr
```

To run the whole suite, split it into a few batches as CI does
(`.github/workflows/ci.yml`), or run `crystal spec` on a machine with
enough memory. Linking is faster with `mold`
(`crystal spec --link-flags=-fuse-ld=mold ...`).

`spec/requires_spec.cr` checks that every opt-in feature compiles on its
own with `require "saci/<feature>"`. It builds many small programs and
runs separately from the rest of the suite.

### PostgreSQL, MySQL and Redis

Specs that need a server are skipped unless its URL is set. Start the
development servers with Docker:

```sh
docker compose -f docker-compose.live.yml up -d
export PG_URL=postgres://saci:saci@127.0.0.1:55432/saci_test
export MYSQL_URL=mysql://saci:saci@127.0.0.1:53306/saci_test
export REDIS_URL=redis://127.0.0.1:6379/0      # if you run Redis
```

With those variables set, the regular specs also cover the PostgreSQL
and MySQL code paths. `live/run.sh` runs the dedicated live-database
specs; see [live/README.md](live/README.md). PostGIS specs need the
`postgis/postgis` image instead of plain PostgreSQL.

## Formatting

CI rejects unformatted code:

```sh
crystal tool format src spec examples
crystal tool format --check src spec examples
```

## Benchmarks

Changes to hot paths (routing, request handling, rendering, record
loading, queries, JSON) must not allocate more than before.
`bin/bench-check` builds every `bench/*.cr` with `--release` and
compares allocated bytes per operation with `bench/baseline.json`:

```sh
bin/bench-check --quick          # what CI runs
bin/bench-check --threshold 5    # stricter threshold (default 10%)
```

Do not regenerate `bench/baseline.json` in a feature pull request unless
the change is meant to move the baseline; say so in the pull request
description. See [Performance](docs/guides/performance.md) for how the
benchmarks are written.

## Code style

- Follow the style of the surrounding code.
- Public types and methods get Crystal doc comments; they become the API
  reference (`script/docs.sh`). Mark internal helpers `:nodoc:`.
- Avoid other comments unless the code would be hard to follow without
  them. Explain why, not what.
- Prefer structs and stack allocation on hot paths, and keep allocations
  out of per-request code where possible.
- Opt-in features live behind `require "saci/<feature>"`. Do not make
  the core `require "saci"` pull in a new subsystem.

## Documentation

User-facing changes update the documentation in the same pull request:

- the matching guide under [docs/guides](docs/guides);
- [docs/upgrading.md](docs/upgrading.md) when an existing app has to
  change something;
- doc comments on new public APIs.

## Commits and pull requests

- Write commit messages as a single line in the
  [Conventional Commits](https://www.conventionalcommits.org) style:
  `feat(router): add optional format segments`,
  `fix(record): keep the scope when reloading`,
  `perf(json): reuse the output buffer`, `docs: ...`, `test: ...`.
  Mark breaking changes with `!` (`feat(cookies)!: ...`).
- Fill in the pull request template: what changed, why, how it was
  tested, and whether apps need to change anything.
- CI must be green. It checks formatting, the spec suite single-threaded
  and multithreaded, the opt-in requires, a generated app, the Docker
  image, the live databases, the API docs and the benchmarks.

Maintainers write the [changelog](CHANGELOG.md) entries when they cut a
release.

## Reporting security issues

Do not open a public issue for a vulnerability. Follow
[SECURITY.md](SECURITY.md).

## License

By contributing, you agree that your contributions are licensed under
the [MIT License](LICENSE).
