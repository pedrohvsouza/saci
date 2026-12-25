# Compile times

Crystal's semantic analysis phase is not incremental: every rebuild re-analyzes all code reachable from your application's entrypoint, and linking combines all generated object files into the final binary. Saci reduces rebuild and link times through opt-in feature requires, automatic fast-linker detection on Linux, CLI binary caching, and lazy framework initialization.

For runtime throughput, memory tuning, and allocation benchmarks, see [Performance](performance.md).

## Opt-in feature requires

`require "saci"` loads the framework core. Larger and specialized subsystems are opt-in so applications that do not use them pay no parse, macro-expansion, or codegen cost:

```crystal
require "saci"
require "saci/job"     # background jobs
require "saci/storage" # file uploads and attachments
```

| Require path | Subsystem |
|---|---|
| `saci/job` | Background jobs (`Saci::Job`), durable DB/Redis adapters, dashboard, `deliver_later`, and job metrics/instrumentation. |
| `saci/storage` | File uploads (`Saci::Storage`), signed/public URLs, and `has_one_attached` / `has_many_attached`. |
| `saci/mailbox` | Inbound email routing (`Saci::Mailbox`). |
| `saci/recurring` | Periodic and cron job scheduling (`Saci::Recurring`). |
| `saci/otp` | One-time passcodes (`Saci::OTP`), `Saci::TOTP`, and `has_two_factor`. |
| `saci/otp/providers` | Built-in HTTP SMS/WhatsApp adapters (`WebhookDelivery`, `TwilioDelivery`). |
| `saci/mailer/providers` | HTTP email providers (`SendgridDelivery`, `MailgunDelivery`, `PostmarkDelivery`, `SesDelivery`). |
| `saci/graphql` | GraphQL schema, parser, executor, and GraphiQL mount (`Saci::GraphQL`). |
| `saci/office` | CSV, XLSX, and PDF generation (`Saci::Office`). |
| `saci/fetch` | Outbound HTTP client helpers (`Saci::Fetch`). |
| `saci/openapi` | OpenAPI 3 specification generator (`Saci::OpenAPI`). |
| `saci/rich_text` | Rich-text sanitization and attachment rendering (`Saci::RichText`, also loaded by `saci/storage`). |
| `saci/audit` | Model change auditing (`Saci::Audit`). |
| `saci/search` | Query/filter/sort search DSL (`Saci::Search`). |
| `saci/sitemap` | XML sitemap generation (`Saci::Sitemap`). |
| `saci/seo` | SEO meta/OpenGraph/JSON-LD helpers (`Saci::SEO`). |
| `saci/system_test` | Headless Chrome browser testing (`Saci::SystemTest`). |
| `saci/ci` | Local CI runner DSL (`Saci::CI`). |
| `saci/geo` | Spatial column types and PostGIS query builders (`Saci::Geo`). |
| `saci/cache_db` | Database-backed cache store. |
| `saci/cache_redis` | Redis-backed cache store (`Saci::Cache::RedisStore`). |
| `saci/throttle_db` | Database-backed rate-limit store. |
| `saci/throttle_redis` | Redis-backed rate-limit store (`Saci::Throttle::RedisStore`). |
| `saci/cable_record` | Model broadcasting extensions for Cable. |
| `saci/cable_solid` | Database-backed Cable pub/sub adapter. |
| `saci/cable_wake` | Database wake-up helpers for Cable. |
| `saci/cable_testing` | Cable test helpers. |
| `saci/n_plus_one` | N+1 query detector (`saci/n_plus_one/spec` for spec integration). |

If your code references `Saci::Job`, `Saci::Storage`, `Saci::Mailbox`, `Saci::Recurring`, `Saci::OTP`, `Saci::TOTP`, `has_one_attached`, `has_many_attached`, `has_two_factor`, or `Mail#deliver_later` without requiring the corresponding feature, Saci emits a compile-time error naming the exact `require` line to add without adding runtime symbols to apps that do not call them.

If you want core plus all runtime opt-in features in one line, use:

```crystal
require "saci/all"
```

## Faster linking on Linux

Linking with GNU `ld` can account for a large share of incremental rebuild time. On Linux, Saci's CLI compiler wrapper (`Saci::CLI::Compile.default_link_flags`, used by `saci serve`, `saci test`, `saci runner`, `saci console`, and `bin/bench-check`) automatically detects fast linkers on `PATH`:

1. If `mold` is available, Saci passes `--link-flags=-fuse-ld=mold`.
2. Otherwise, if `ld.lld` is available, Saci passes `--link-flags=-fuse-ld=lld`.
3. Otherwise, Crystal uses the system default linker.

Installing `mold` (preferred) or `lld` speeds up every CLI build with no configuration changes. Any explicit `--link-flags` argument you pass to a command overrides automatic linker selection.

Control linker selection with environment variables:

| Variable | Effect |
|---|---|
| `SACI_LINKER=mold` | Selects `mold` when available on `PATH`. |
| `SACI_LINKER=lld` | Selects `ld.lld` when available on `PATH`. |
| `SACI_LINKER=default` | Disables automatic selection and uses the system linker. |
| `SACI_NO_LLD=1` | Disables automatic selection of both `mold` and `ld.lld`. |

When invoking `crystal build` directly (such as in a Dockerfile or CI script), pass `--link-flags=-fuse-ld=mold` or `--link-flags=-fuse-ld=lld` explicitly.

## CLI build cache and spec reuse

Because Crystal re-runs semantic analysis even when no files changed, the Saci CLI caches compiled binaries across commands.

### Command binary cache (`tmp/.saci-bin`)

`Saci::CLI::Compile` hashes the compiler environment (`crystal env`), effective build and linker flags, the entrypoint (or generated source), and the path, size, and modification time of inputs under `src/`, `config/`, `lib/`, `script/`, `app/`, `.cr`/`.ecr` files under `db/`, `shard.yml`, and `shard.lock`. Directories such as `.git`, `tmp`, `node_modules`, `log`, `bin`, `spec`, `docs`, and `examples` are skipped.

If a matching binary already exists in `tmp/.saci-bin`, the CLI runs it immediately without invoking `crystal build`. When a rebuild is required, older binaries for the same command key are pruned automatically. Generated runner programs write to a stable path (`tmp/.saci-<key>.cr` under a file lock) so Crystal's own LLVM object cache hits across edits.

Set `SACI_BUILD_CACHE=0` to disable binary caching (temporary binaries are removed after execution).

### Spec binary reuse (`saci test`)

`saci test` compiles your test suite once into `tmp/.saci-test/specs` using a fixed runner file (`tmp/.saci-test/runner.cr`). Subsequent runs targeting a directory, file, or line number reuse that binary and pass runtime `--location` filters with no recompile until a source or spec file changes:

```sh
saci test                             # builds once and runs the full suite
saci test spec/models/post_spec.cr:12 # reuses tmp/.saci-test/specs with no compile
saci test --watch                     # reruns automatically on file changes
saci test --rebuild                   # forces a fresh compile
```

See [Testing](testing.md) and the [CLI reference](../reference/cli.md) for all `saci test` options.

## Keeping unused code out of your binary

In Crystal, requiring a file parses its definitions, but methods and generic instantiations only become compiled functions when reachable from your application's entrypoint:

- **Avoid boot-time work in class bodies and `macro inherited` hooks.** Executable statements in class bodies run at startup and pull every referenced class and closure into the binary even if the feature is never called. Prefer lazy registration on first access over building per-class closures at boot.
- **Initialize registries and caches lazily.** Keep per-model SQL caches, configuration registries, and lookup tables in class variables initialized on first use rather than eagerly constructing them at boot.
- **Avoid generic instantiations over wide unions.** Generic types instantiated across large union types (such as database value unions) multiply generated functions across models. Use non-generic wrappers and converters for custom types so models that never use those types do not instantiate them.
- **Limit `macro finished` work.** A `macro finished` hook runs at compile time, but any runtime code it emits still executes at boot and makes every type it references reachable.

Saci follows these patterns internally: ECR views compile directly inside Crystal's macro interpreter (avoiding subprocess forks during semantic analysis), core cryptography (SHA-256, SHA-1, HMAC, AES-256-GCM) is pure Crystal so applications behind a TLS-terminating proxy can compile with `-Dwithout_openssl`, and per-model SQL caches, route regexes, polymorphic/STI registrations, GraphQL type registries, column-type converters (`Saci::Vector`, `Saci::Geo`), and subsystem settings initialize on first use rather than at boot.

## Measuring compile times

Use Crystal's `--stats` flag to inspect time spent in each compiler phase (parse, semantic, codegen, and link) and `nm --defined-only` to count compiled symbols in the resulting binary:

```sh
crystal build --stats src/my_app.cr -o tmp/my_app
nm --defined-only tmp/my_app | wc -l
```

To measure framework compile-time changes systematically, the Saci repository includes a measurement harness under `bench/compile/`:

```sh
bench/compile/measure.sh app before
# make changes
bench/compile/measure.sh app after

python3 bench/compile/compare.py \
  /tmp/saci-compile-measure/app.before.json \
  /tmp/saci-compile-measure/app.after.json
```

`measure.sh` generates a representative application via `bench/compile/gen_app.cr`, runs a cold build (empty `CRYSTAL_CACHE_DIR`) and a warm build (after touching one model file) with `crystal build --stats`, and runs `bench/compile/summarize.py` to record wall time, compiler phase timings, total function count, symbols grouped by `Saci::<Module>`, and `Record::Value` union symbol counts. `compare.py` prints before/after deltas between two summary JSON files.

| Variable | Default | Description |
|---|---|---|
| `APP_DIR` | `/tmp/saci_compile_app` | Directory for the generated benchmark app. |
| `APP_NAME` | `saci_compile_app` | Shard and entrypoint name of the generated app. |
| `OUT_DIR` | `/tmp/saci-compile-measure` | Output directory for `.stats`, `.nm`, `.json`, and cache files. |
| `REGEN` | `0` | Set to `1` to regenerate the benchmark app from scratch. |
| `CRYSTAL` | `crystal` | Crystal compiler binary to invoke. |
| `BUILD_ARGS` | empty | Extra flags passed to `crystal build` (for example `"--release"`). |
