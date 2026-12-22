# Deployment

Saci applications compile into standalone native binaries backed by Crystal's standard library HTTP server. This guide covers environment configuration, encrypted credentials, server settings and graceful shutdown, pre-flight diagnostics with `saci doctor`, and deploying with Docker, Kamal 2, or systemd.

## Environments

`APP_ENV` selects the active environment and defaults to `"development"`. Saci ships four standard environments: `development`, `test`, `staging`, and `production`.

Query the active environment at runtime with `Saci.env` and its predicate helpers:

```crystal
Saci.env          # => "development" (reads ENV["APP_ENV"] live)
Saci.development? # => true when APP_ENV == "development"
Saci.test?        # => true when APP_ENV == "test"
Saci.staging?     # => true when APP_ENV == "staging"
Saci.production?  # => true when APP_ENV == "production"
```

Generated apps load `config/environments/*.cr` from `src/<app>.cr`. Because Crystal compiles every file required at build time, each environment file guards its settings with an `if Saci.env == "..."` check:

```crystal
# config/environments/production.cr
if Saci.env == "production"
  Saci.log_level = :warn
  Saci.force_ssl = true
  Saci.show_detailed_exceptions = false
  Saci::Session.encrypt = true
end
```

`staging` mirrors `production` hardening (`force_ssl = true`, `show_detailed_exceptions = false`, `Saci::Session.encrypt = true`, mandatory secrets) while keeping `log_level = :info` and `log_requests = true` so pre-release traffic remains inspectable.

In both `production` and `staging`:

- Saci refuses to boot without a secret (`SECRET_KEY_BASE` or `secret_key_base` in encrypted credentials), raising `Saci::Secrets::MissingSecretInProduction`.
- Detailed exception pages default to off (`Saci.show_detailed_exceptions?` returns `false` unless explicitly overridden).
- `.env` files are ignored.

See [Configuration reference](../reference/configuration.md) for the full list of `Saci.configure` options and `config/*.yml` files read via `Saci.config_for` (`Saci::ConfigFile`).

### Loading `.env` files with `Saci::Dotenv`

When `APP_ENV` is `development` or `test`, `Saci::Dotenv.load!` runs automatically on `require "saci"` and at the start of every `saci` CLI command. It reads `.env` and then `.env.<APP_ENV>` from the app root (`ENV.fetch("SACI_ROOT", Dir.current)`).

Precedence rules:

1. Real environment variables already present in `ENV` always win and are never overwritten.
2. `.env.<APP_ENV>` overrides keys set by `.env` (for keys not already set in the real environment).
3. In `production` and `staging`, `Saci::Dotenv.load!` does nothing and returns an empty hash.

Supported `.env` syntax:

- `KEY=value` and `export KEY=value`
- `#` full-line and inline comments (when preceded by whitespace in unquoted values) and blank lines
- Single-quoted values (`'literal # text'`), including multiline values
- Double-quoted values (`"line\nnext"`), including multiline values and `\n`, `\r`, `\t`, `\"`, `\'`, `\\`, and `\$` escapes

For custom scripts or tests, use `Saci::Dotenv.parse`, `Saci::Dotenv.parse_file`, `Saci::Dotenv.load_file`, or `Saci::Dotenv.load!`:

```crystal
values = Saci::Dotenv.parse("API_URL=https://api.example.com\n")
Saci::Dotenv.load_file("config/local.env", overwrite: false)
Saci::Dotenv.load!(root: Dir.current, env: "development")
```

Malformed lines raise `Saci::Dotenv::ParseError` with the offending line number.

## Encrypted credentials and secrets

Saci stores application secrets in `config/credentials.yml.enc`, encrypted with AES-256-GCM (`Saci::MessageEncryptor`) using a 32-byte (64 hex character) master key.

`saci new` generates:

- `config/master.key` — the 64-character hex master key. Added to `.gitignore` and `.dockerignore`; never commit it.
- `config/credentials.yml.enc` — encrypted YAML seeded with a random 128-character hex `secret_key_base`. Commit this file.

At runtime, Saci resolves the master key from `RAILS_MASTER_KEY` first, then falls back to reading `config/master.key`.

### Reading and managing credentials

Read nested keys with dot notation via `Saci::Credentials.dig` (or `Credentials.dig` at top level):

```crystal
aws_key = Saci::Credentials.dig("aws.access_key") # => String?
all_creds = Saci::Credentials.read                # => Hash(String, YAML::Any)
```

`Saci::Credentials.read` caches the decrypted hash in memory and invalidates automatically when the file path, size, modification time, or master key changes. You can override the default paths with `Saci::Credentials.file_path = ...` and `Saci::Credentials.key_path = ...`.

Manage credentials from the CLI (see [CLI reference](../reference/cli.md) for all flags):

| Command | Behavior |
| --- | --- |
| `saci credentials:keygen` | Creates `config/master.key` if it does not exist. |
| `saci credentials:show` | Prints decrypted YAML to stdout. |
| `saci credentials:edit [EDITOR]` | Opens decrypted YAML in `EDITOR` (defaults to `$EDITOR` or `vi`) and re-encrypts on exit. |
| `saci credentials:set KEY VALUE` | Sets a single dotted key without an editor; pass `--stdin` or `-` as the value to read from stdin and keep secrets out of shell history. |
| `saci credentials:unset KEY` | Deletes a dotted key and re-encrypts; exits `1` if the key does not exist. |
| `saci credentials:fetch KEY [--to PATH]` | Prints a single dotted key or writes it verbatim to `PATH` (alias: `saci credentials:get`); exits `1` if missing. |

### `SECRET_KEY_BASE` resolution

Signed cookies, encrypted sessions, CSRF tokens, and signed URLs derive their keys from `Saci::Secrets.secret_key_base`. Resolution order:

1. `ENV["SECRET_KEY_BASE"]` (when non-empty).
2. `Saci::Credentials.dig("secret_key_base")` (when `config/credentials.yml.enc` and the master key are available).
3. In `production` or `staging`, raises `Saci::Secrets::MissingSecretInProduction`.
4. In `development` or `test`, generates a 128-character hex secret once and saves it to `tmp/.dev_secret`.

To generate a standalone secret for `SECRET_KEY_BASE`, run:

```sh
saci secret
```

In production, providing `RAILS_MASTER_KEY` is sufficient when `secret_key_base` lives inside `config/credentials.yml.enc`; you do not need to set `SECRET_KEY_BASE` separately unless you want to override it.

## Server configuration and graceful shutdown

### `config/server.yml` and `Saci::Deploy::ServerConfig`

Generated apps load `config/server.yml` in `config/server.cr` via `Saci::Deploy::ServerConfig.reload!("config/server.yml")`, then apply environment variable overrides. Precedence is: class defaults < `config/server.yml` (`APP_ENV` section) < environment variables.

| Option (`config/server.yml`) | Default | Environment variable | Description |
| --- | --- | --- | --- |
| `host` | `"127.0.0.1"` | `HOST` | Bind address (`"0.0.0.0"` in generated `staging` and `production` sections). |
| `port` | `3000` | `PORT` | TCP listen port. |
| `threads` | `1` | `SACI_THREADS` | Execution context worker count (`2` in `staging`, `4` in `production`). Only active when compiled with `-Dexecution_context` (or `-Dpreview_mt`). |
| `reuse_port` | `false` | `SACI_REUSE_PORT` (`"1"` enables) | Sets `SO_REUSEPORT` on the TCP listener (`true` in generated `production`). |
| `keep_alive_timeout` | `5.seconds` | `SACI_KEEP_ALIVE_TIMEOUT` (seconds) | Closes a keep-alive connection that stays idle this long between requests. |
| `request_timeout` | `30.seconds` | `SACI_REQUEST_TIMEOUT` (seconds) | Closes a connection whose request sends no data for this long. The timer restarts on every read, so slow uploads finish. |
| `shutdown_timeout` | `10.seconds` | `SACI_SHUTDOWN_TIMEOUT` (seconds) | Maximum time `GracefulShutdown` waits for in-flight requests to drain (`15` in generated `staging` and `production`, `5` in `test`). |
| `pid_file` | `nil` | `SACI_PIDFILE` | Optional PID file path stored on `ServerConfig`. |

Duration keys in `config/server.yml` accept numeric seconds (`15`, `2.5`) or strings with `ms`, `s`, or `m` suffixes (`"250ms"`, `"15s"`, `"1m"`).

Crystal's `HTTP::Server` runs in a single OS process with no cluster/fork mode:

- **Multiple threads inside one process:** Compile with `-Dexecution_context` (the generated `Dockerfile` does this automatically; locally use `saci serve --mt`) and set `threads` / `SACI_THREADS` > 1 (or `SACI_MT=1`), which calls `Saci.enable_multithreading!`. Without `-Dexecution_context`, `Saci.enable_multithreading!` is a no-op.
- **Multiple processes:** Run multiple containers or systemd units behind a reverse proxy.
- **HTTP server timeouts:** `Saci::HTTPServer` enforces `keep_alive_timeout` and `request_timeout` on request reads. `Saci.config.request_timeout` / `keep_alive_timeout` take precedence over `ServerConfig` when set. Response writes, SSE, streaming, `send_file` and upgraded WebSocket connections are never timed.

`Saci::HTTPServer` sets `TCP_NODELAY` on accepted sockets and sizes per-socket I/O buffers from `Saci.config.socket_buffer_size` (default `4000` bytes; `nil` restores the stdlib 32 KiB buffer) and WebSocket read buffers from `Saci.config.websocket_buffer_size` (default `2000` bytes). Optional stdlib header limits are configurable via `Saci.config.max_headers_size`, `Saci.config.max_request_line_size`, and `Saci.config.max_request_body`.

### Graceful shutdown (`SIGTERM` / `SIGINT`)

`Application#listen_gracefully` wraps the handler chain in `Saci::Deploy::GracefulShutdown`, traps `SIGTERM` and `SIGINT`, stops accepting new connections on signal, waits up to `timeout` for in-flight requests to finish, and then runs shutdown hooks:

```crystal
shutdown = Saci::Deploy::GracefulShutdown.new(timeout: 15.seconds)
shutdown.on_shutdown { Saci::Recurring.stop }

app = Saci::Application.new(router)
app.listen_gracefully(server_config.port, server_config.host, shutdown: shutdown)
```

When `shutdown:` is omitted, `listen_gracefully` creates a `GracefulShutdown` with `Saci::Deploy::ServerConfig.current.shutdown_timeout`.

Components that start at boot without a reference to the `GracefulShutdown` instance can register process-wide cleanup hooks with `Saci.on_shutdown` (which delegates to `Saci::Deploy::GracefulShutdown.on_shutdown`):

```crystal
Saci.on_shutdown do
  # Runs after in-flight HTTP requests drain (or the timeout expires)
  MyClient.close
end
```

Instance hooks registered on `GracefulShutdown#on_shutdown` run first, followed by global `Saci.on_shutdown` hooks. Each hook is isolated: an exception is logged to `STDERR` and remaining hooks still execute. For example, when `Saci::Job.queue_adapter == :db`, `Saci::Job::Db.start_worker` registers a global shutdown hook so in-flight background jobs finish before exit (see [Background jobs](jobs.md)).

At startup, generated apps also call `Saci::Deploy.boot_summary`, which prints a single structured summary block with app name, environment, Crystal version, root path, `ServerConfig#summary`, redacted database URL (passwords replaced with `***` via `Saci::Deploy.redact_url`), and shutdown deadline.

### Health check (`/up`)

Saci provides a dependency-free liveness endpoint at `GET /up` (and `HEAD /up`) that returns `200 OK` (`text/plain; charset=utf-8`, `Cache-Control: no-store`) without querying the database:

- **Built-in middleware:** `Saci::Middleware::HealthCheck` handles `GET`/`HEAD` on `Saci.config.healthcheck_path` (default `"/up"`; set to `nil` to disable). By default `Saci.config.silence_healthcheck_path` is `true` so container probes do not flood logs.
- **App route override:** When your router defines a route for the same path, `Middleware::HealthCheck` yields to it. `saci new` generates `src/controllers/health_controller.cr` mapped to `r.get "/up", HealthController, :show` so you can customize readiness checks if needed.

Keep `/up` fast and avoid database queries during container startup so orchestrators do not kill containers while migrations run.

### Reverse proxies and Thruster

Saci speaks HTTP/1.1 directly and does **not** bundle Thruster or any TLS/HTTP/2 reverse proxy. The generated `bin/thrust` script and `docs/thruster.md` are documentation placeholders explaining the supported proxy topologies:

- **Kamal 2:** `kamal-proxy` terminates TLS, handles HTTP/2, and probes `GET /up` against container port `3000`.
- **systemd + Caddy or nginx:** Bind Saci to `127.0.0.1:3000` and terminate TLS at Caddy (`reverse_proxy 127.0.0.1:3000`) or nginx (`proxy_pass http://127.0.0.1:3000;`).
- **External Thruster binary:** Install Thruster separately and point it at your compiled Saci binary on `127.0.0.1:3000`.

When running behind a TLS-terminating proxy or CDN (such as Cloudflare), configure `config/initializers/trusted_proxies.cr` (`config.trusted_proxies`) so `Middleware::RemoteIp` resolves client IPs safely, and set `config.assume_ssl = true` if the proxy does not send `X-Forwarded-Proto`. See [Security](security.md) for host authorization, SSL/HSTS, and trusted proxy details.

## Pre-flight diagnostics with `saci doctor`

`saci doctor` validates deployment configuration, runtime directories, shards, toolchain, and opt-in feature requires without compiling the app or opening network/database connections:

```sh
saci doctor           # human-readable report
saci doctor --strict  # treat WARN results as failures (exit 1)
saci doctor --json    # machine-readable JSON output
```

Exit codes: `0` when all required checks pass (and no warnings exist under `--strict`), `1` otherwise.

### `saci doctor` vs `bin/doctor`

Generated apps also include `script/doctor.cr` and `bin/doctor` (precompiled in the Docker image as `bin/saci-doctor`). By default, `Saci::Deploy.doctor` runs the core deployment checks (`environment_checks`: `SECRET_KEY_BASE`, `database`, `storage`, `log`, `tmp`), which require no Crystal toolchain in a slim runtime container. Passing `extended: true`, `strict: true`, or `json: true` runs the full `doctor_checks` suite used by `saci doctor`:

```crystal
# Core deployment checks only (raises Saci::Deploy::EnvironmentError on failure)
Saci::Deploy.check_environment!(db_url: ENV["DATABASE_URL"]?)

# Full diagnostics programmatically
exit_code = Saci::Deploy.doctor(STDOUT, extended: true, strict: true)
```

### Checks performed by `saci doctor`

| Check name | Required (`FAIL`) vs advisory (`WARN`) | What it verifies |
| --- | --- | --- |
| `SECRET_KEY_BASE` | `FAIL` in `production`/`staging` (or if `SECRET_KEY_BASE`/`RAILS_MASTER_KEY` is empty, `config/master.key` is invalid hex, or `config/credentials.yml.enc` is missing next to `master.key`); `WARN` in `development`/`test` when falling back to `tmp/.dev_secret` | Presence and validity of `SECRET_KEY_BASE`, `RAILS_MASTER_KEY`, or `config/master.key` + `config/credentials.yml.enc`. |
| `database` | `FAIL` | `DATABASE_URL` or `config/database.yml` resolves to a valid URL; for SQLite, checks that the database file or its parent directory is writable (passwords are redacted in output). |
| `config/database.yml` | `FAIL` on invalid YAML/interpolation | Parses `config/database.yml` when present; passes when absent. |
| `storage`, `log`, `tmp` | `FAIL` | Each runtime directory exists and is writable. |
| `shard.yml` | `FAIL` | File exists, parses as YAML, and defines `name`. |
| `shard.lock` | `WARN` if missing; `FAIL` if invalid YAML | Ensures dependency versions are locked for reproducible builds. |
| `saci version` | `FAIL` if `shard.yml` lacks `dependencies.saci`; `WARN` on version mismatch or unpinned version | Compares the `saci` version pinned in `shard.lock` (or `shard.yml`) against the CLI's `Saci::VERSION`. |
| `crystal` | `WARN` | `crystal` executable is in `PATH` and `crystal --version` succeeds. |
| `linker` | `WARN` | Prefers `mold`, then `ld.lld`; warns when falling back to GNU `ld` (see [Compile times](compile-times.md)) or when no linker is found. |
| `optional features` / `feature <name>` | `WARN` | Scans `src/**/*.cr` for references to opt-in features (`job`, `storage`, `geo`, `graphql`, `otp`, `rich_text`, `office`, `webauthn`, `n_plus_one`, `mailbox`, `recurring`, `cache_db`, `throttle_db`, `cable_record`, `cable_solid`, `cable_wake`, `cable_testing`) used without a matching `require "saci/<feature>"` or `require "saci/all"`. |

With `--json`, `saci doctor` outputs an object containing `ok`, `strict`, `env`, `root`, `saci_version`, `crystal_version`, `checks` (each with `name`, `ok`, `label`, `required`, `detail`), and `summary` (`total`, `failures`, `warnings`).

## Docker

`saci new` generates a multi-stage `Dockerfile`, `.dockerignore`, and `bin/docker-entrypoint`.

### Multi-stage `Dockerfile`

1. **Optional `frontend` stage (`node:24-slim`):** Included when created with `--frontend=solid`. Installs npm dependencies and builds Vite islands into `public/islands`.
2. **`build` stage (`crystallang/crystal:1.22.0`):** Installs `libsqlite3-dev`, runs `shards install --production` (using the committed `shard.lock`), builds three release binaries with `--release --no-debug`:
   - `bin/<app>` (compiled with `-Dexecution_context` so `SACI_THREADS` and `config/server.yml` `threads` work)
   - `bin/saci-migrate` (from `db/migrate.cr`)
   - `bin/saci-doctor` (from `script/doctor.cr`)
   Then fingerprints `src/assets` into `public/assets` via `Saci::Assets.precompile`.
3. **`runtime` stage (`ubuntu:26.04`):** Uses the same Ubuntu release as the Crystal build image so the binaries match the linked `glibc` version. Installs only shared runtime libraries (`ca-certificates`, `curl`, `libgcc-s1`, `libgmp10`, `libpcre2-8-0`, `libsqlite3-0`, `libssl3t64`, `libstdc++6`, `libxml2-16`, `libyaml-0-2`, `libzstd1`, `tzdata`, `zlib1g`). `crystal-pg` and `crystal-mysql` speak the wire protocol in pure Crystal and do not need `libpq` or `libmysqlclient`.

The runtime stage creates a non-root `saci` user (uid `1000`), sets `ENV APP_ENV=production HOST=0.0.0.0 PORT=3000 GC_MARKERS=2`, copies the compiled binaries, `bin/docker-entrypoint`, `config/*.yml`, `config/locales`, `config/credentials.yml.enc`, and `public/`, and configures:

- `USER saci`
- `EXPOSE 3000`
- `STOPSIGNAL SIGTERM`
- `HEALTHCHECK --interval=30s --timeout=3s --start-period=10s CMD curl -fsS http://127.0.0.1:3000/up || exit 1`
- `ENTRYPOINT ["/app/bin/docker-entrypoint"]`
- `CMD ["/app/bin/<app>"]`

### `bin/docker-entrypoint`

Before executing `CMD`, `bin/docker-entrypoint` runs database migrations via `./bin/saci-migrate up` (falling back to `saci db:migrate`). Set `SKIP_DB_PREPARE=1` to skip migrations—for example, when running a separate worker container or one-off command.

### Memory tuning (`GC_MARKERS` and `Saci::GCTuner`)

- **`GC_MARKERS=2`:** Set in the generated `Dockerfile`, `config/deploy.yml`, and systemd unit. Boehm GC otherwise spawns one parallel marker thread per CPU core at boot. Two marker threads reduce thread count and RSS with no throughput loss for typical web workloads; adjust upward for allocation-heavy workloads or set `GC_MARKERS=1` for minimal memory footprint.
- **`SACI_MEMORY_LIMIT` / `SACI_GC_HEAP_LIMIT`:** `Application#listen` and `Application#listen_gracefully` call `Saci::GCTuner.start_from_env`. Set `SACI_MEMORY_LIMIT` (for total process RSS, accounting for fiber stacks and non-GC buffers via `/proc/self/statm`) or `SACI_GC_HEAP_LIMIT` (for the GC heap alone) in bytes or with `K`, `M`, or `G` suffixes (for example `SACI_MEMORY_LIMIT=512M`). The tuner periodically adjusts Boehm's free-space divisor and minimum allocation floor to stay within budget. See [Performance](performance.md) and [Logging and metrics](logging-and-metrics.md) for memory diagnostics.

### Building and running locally

Commit `shard.lock` before building (`.dockerignore` excludes `config/master.key`, `tmp/`, `log/`, `storage/`, `db/*.db`, `spec/`, and local binaries). If the app was generated with `--saci-path`, switch `shard.yml` to the GitHub dependency before running `docker build`.

```sh
docker build -t myapp .

docker run -d --name myapp \
  --restart unless-stopped \
  -p 3000:3000 \
  -e RAILS_MASTER_KEY="$(cat config/master.key)" \
  -v myapp_db:/app/db \
  -v myapp_storage:/app/storage \
  myapp
```

For PostgreSQL or MySQL, also pass `-e DATABASE_URL=...` and omit the SQLite `myapp_db` volume.

Run the precompiled pre-flight check inside the container:

```sh
docker exec myapp /app/bin/saci-doctor
```

Apps generated with `saci new --db=postgres` (or `--db=postgres --geo`, which uses `postgis/postgis:16-3.4`) also include a local `docker-compose.yml` binding PostgreSQL to a free non-default `127.0.0.1` port for local development and tests; `bin/setup` starts it with `docker compose up -d --wait db`.

## Kamal 2

`saci new` generates `config/deploy.yml`, `.kamal/secrets`, and the `bin/kamal` wrapper (install Kamal separately with `gem install kamal` or run it via container).

### `config/deploy.yml`

The generated configuration connects Kamal 2 to the multi-stage `Dockerfile` and `/up` health check:

- **`servers.web`:** Target host IPs.
- **`volumes` (top-level):** Declares named Docker volumes (`<app>_storage:/app/storage`, plus `<app>_db:/app/db` on SQLite). Docker seeds named volumes from the image with `saci:saci` (uid `1000`) ownership, whereas host bind mounts default to `root` and fail writes from the non-root container user.
- **`proxy`:** Runs `kamal-proxy` with `ssl: true`, `app_port: 3000`, and `healthcheck` probing `/up` every `10` seconds (`timeout: 5`). If you place another proxy or CDN (such as Cloudflare) in front of `kamal-proxy`, uncomment `forward_headers: true` and list the upstream proxy CIDR ranges in `config/initializers/trusted_proxies.cr`.
- **`env.clear`:** Sets `APP_ENV: production`, `HOST: 0.0.0.0`, `PORT: "3000"`, `GC_MARKERS: "2"`, `SACI_THREADS: "4"`, `SACI_KEEP_ALIVE_TIMEOUT: "5"`, and `SACI_SHUTDOWN_TIMEOUT: "15"`.
- **`env.secret`:** Injects `RAILS_MASTER_KEY` (plus `DATABASE_URL` when `--db=postgres` or `--db=mysql`).
- **`drain_timeout: 30` and `deploy_timeout: 30`:** Keep `drain_timeout` strictly greater than `SACI_SHUTDOWN_TIMEOUT` so `SIGTERM` finishes draining in-flight requests and shutdown hooks before Docker sends `SIGKILL`.
- **`accessories`:** For `--db=postgres` (or `--geo` with `postgis/postgis:16-3.4`) and `--db=mysql` (`mysql:8.4`), defines a `db` accessory bound to `127.0.0.1` with persistent data directories and a commented `redis:7` example for multi-replica Cable and throttling. For SQLite, `accessories` is `{}` because the database lives in the `<app>_db` volume.

### `.kamal/secrets`

`.kamal/secrets` uses shell syntax and holds only references, never literal secrets:

```sh
KAMAL_REGISTRY_PASSWORD=$KAMAL_REGISTRY_PASSWORD
RAILS_MASTER_KEY=$(cat config/master.key)
# Included for postgres/mysql apps:
# DATABASE_URL=$DATABASE_URL
# POSTGRES_PASSWORD=$POSTGRES_PASSWORD
```

Export the required environment variables (or replace them with calls to your secret manager CLI) before running:

```sh
bin/kamal setup    # initial server bootstrap and deploy
bin/kamal deploy   # subsequent deploys
```

## systemd

For single-host Linux deployments without containers, `saci new` generates `deploy/<app>.service` and `bin/systemd`.

Inspect or install the unit file:

```sh
bin/systemd            # prints deploy/<app>.service
bin/systemd --install  # copies to /etc/systemd/system/, reloads, and enables
```

The generated unit runs the compiled binary as a dedicated `saci` user on `127.0.0.1:3000` behind Caddy or nginx:

```ini
[Unit]
Description=myapp (Saci)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=saci
Group=saci
WorkingDirectory=/srv/myapp
Environment=APP_ENV=production
Environment=HOST=127.0.0.1
Environment=PORT=3000
Environment=GC_MARKERS=2
EnvironmentFile=-/etc/saci/myapp.env
ExecStart=/srv/myapp/bin/myapp
KillSignal=SIGTERM
TimeoutStopSec=30
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=/srv/myapp/storage /srv/myapp/log /srv/myapp/tmp

[Install]
WantedBy=multi-user.target
```

Key settings to keep aligned:

- Place `RAILS_MASTER_KEY` (or `SECRET_KEY_BASE`) and `DATABASE_URL` in `/etc/saci/<app>.env` with mode `0600`, owned by `root:saci` or `saci:saci`.
- Build the release binary with `crystal build src/<app>.cr --release --no-debug -Dexecution_context -o bin/<app>` and precompile assets with `saci assets:precompile` before restarting.
- Keep `TimeoutStopSec` higher than `SACI_SHUTDOWN_TIMEOUT` (`shutdown_timeout` in `config/server.yml`).
- If using SQLite, add `/srv/<app>/db` to `ReadWritePaths`.

## Pre-deploy checklist

1. **Verify dependencies and lockfile:** Commit `shard.lock`, confirm `shard.yml` does not point to a local `--saci-path`, and run `saci doctor --strict`.
2. **Check secrets and credentials:** Confirm `config/master.key` is not committed, `config/credentials.yml.enc` contains `secret_key_base` (or `SECRET_KEY_BASE` is configured), and `RAILS_MASTER_KEY` is provided in the production runtime environment.
3. **Confirm production settings:** Review `config/environments/production.cr` (`force_ssl = true`, `show_detailed_exceptions = false`, `Saci::Session.encrypt = true`), `config/initializers/content_security_policy.cr`, `config/initializers/trusted_proxies.cr`, and `Saci.config.hosts`.
4. **Verify database and storage persistence:** Confirm `DATABASE_URL` (or SQLite named volume) is configured, migrations run cleanly (`saci db:migrate` or `bin/saci-migrate up`), and `storage/`, `log/`, and `tmp/` are writable.
5. **Align timeouts and shutdown:** Ensure the proxy or orchestrator (`drain_timeout` in Kamal, `TimeoutStopSec` in systemd) waits longer than `SACI_SHUTDOWN_TIMEOUT`, and verify `GET /up` returns `200 OK` through the reverse proxy.
6. **Run the CI suite:** Run `bin/ci` or `saci ci` (see [Testing](testing.md)) and verify the release build (`crystal build src/<app>.cr --release --no-debug -Dexecution_context`).
