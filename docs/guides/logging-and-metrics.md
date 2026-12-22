# Logging and metrics

Saci includes request logging, SQL query logging, structured JSON output, instrumentation hooks, error pages, in-process metrics, a diagnostics endpoint, and a liveness check in core (`require "saci"`). Use these facilities to inspect requests and SQL queries during development, emit structured logs in production, and expose process telemetry to monitoring systems.

For detecting N+1 queries, unused eager loading, and per-record counts, see [N+1 detection](n-plus-one.md).

## Logger setup and log levels

Saci exposes a central logger at `Saci.logger`, which wraps Crystal's `::Log` inside `Saci::BroadcastLogger` (default source `"saci"`):

```crystal
Saci.logger.info { "Server booted" }
Saci.logger.warn { "Retrying external request" }

# Replace with a single sink
Saci.logger = ::Log.for("myapp")

# Or fan out to multiple sinks
Saci.logger = [::Log.for("app"), ::Log.for("audit")]
```

Set the minimum severity with `Saci.log_level=` or through `Saci.configure`:

```crystal
Saci.configure do |config|
  config.log_level = :debug # :debug, :info, :notice, :warn, :error, or :fatal
end
```

When `require "saci"` loads, Saci automatically calls `Saci.setup_logging`, installing either the text formatter or the JSON formatter at `LOG_LEVEL` (default `:info`). Set `SACI_LOG_SETUP=0` to keep Crystal's default log backend, or call `::Log.setup` after requiring Saci to install your own backend.

Under `crystal spec` in `APP_ENV=test`, Saci configures `Saci.setup_spec_logging` before the suite runs. Logs are appended to `log/test.log` under `Saci.root` (`SACI_ROOT`, defaulting to `Dir.current`) so spec runner output stays clean, with a default level of `:none` unless `LOG_LEVEL` is set (for example `LOG_LEVEL=debug crystal spec`).

### Logging environment variables

| Variable | Default | Description |
|---|---|---|
| `LOG_LEVEL` | `info` (`none` in specs) | Minimum log severity parsed by `::Log.setup_from_env`. |
| `SACI_LOG_FORMAT` | `text` | Set to `json` for newline-delimited JSON output. |
| `SACI_LOG_COLOR` | auto (TTY) | Set to `1`/`true`/`always` to force ANSI colors, or `0`/`false`/`never` to disable. |
| `NO_COLOR` | unset | Disables ANSI colors when non-empty unless `SACI_LOG_COLOR` forces them on. |
| `SACI_LOG_SETUP` | enabled | Set to `0` to skip Saci's automatic backend setup. |
| `SACI_LOG_QUERIES` | `1` (enabled) | Set to `0`/`false`/`off`/`no` to disable per-query SQL logging. |
| `SACI_LOG_SQL_SINGLE_LINE` | `1` (enabled) | Set to `0`/`false`/`off`/`no` to preserve newlines in logged SQL statements. |
| `SACI_LOG_QUERY_BINDS` | `1` in development, `0` elsewhere | Set to `1`/`true`/`on`/`yes` or `0`/`false`/`off`/`no` to control inlining bind values in SQL logs. |

## Request logging

`Saci::Router#call` logs one `Completed` line per request with the status code, total duration, HTTP method, path, filtered parameters, and request ID. When SQL queries ran during the request, the line also includes a per-request query summary:

```text
2026/11/14 03:15:02.494236 INFO  saci: [a1b2c3d4e5f60708] Completed 200 in 4.2ms (SQL: 1.8ms, 3 queries) | GET /posts | params={"page" => "1"}
```

When no queries ran, the `(SQL: ...)` segment is omitted. To disable request logging (for example in quiet benchmarks or custom test harnesses), set `Saci.log_requests = false` (or `config.log_requests = false`).

### Text and JSON formats

Text lines use `Saci::TextLogFormatter`, starting with the local timestamp in `%Y/%m/%d %H:%M:%S.%6N` format and coloring severities and SQL verbs when writing to a terminal (`Saci.log_color?`).

Setting `SACI_LOG_FORMAT=json` switches both the backend (`Saci::JsonLogFormatter`) and `Saci.request_log_line` to structured JSON. A JSON request log entry includes `time` (UTC RFC 3339), `level`, `request_id`, `method`, `path`, `status`, `duration_ms`, `params`, `tags`, and (when SQL ran) `sql_ms` and `sql_count`. You can also build backends explicitly with `Saci.text_log_backend(io, color: ...)` and `Saci.json_log_backend(io)`.

### Request IDs and tagged logging

For every incoming request, the router reads `X-Request-Id` from the request headers or generates a 16-character hexadecimal ID with `Saci.request_id`, writes it to the response `X-Request-Id` header, and pushes automatic request tags onto the current fiber's tag stack.

Configure which request tags are pushed automatically with `Saci.log_tags`:

```crystal
# Default: [:request_id, :remote_ip, :method, :path]
Saci.log_tags = [:request_id, :remote_ip, :method, :path]
```

| Tag value | Output |
|---|---|
| `:request_id` | Request `X-Request-Id` value. |
| `:remote_ip` | Client IP address from `context.request.remote_address`. |
| `:method` | HTTP request method (`GET`, `POST`, ...). |
| `:path` or `:route` | Request path. |
| `String` | Literal static tag string. |

You can push additional fiber-local tags around any block with `Saci.tagged` or `Saci.tagged_list` and inspect active tags with `Saci.current_tags`:

```crystal
Saci.tagged("worker-1", "import") do
  Saci.logger.info { "[#{Saci.current_tags.join(" ")}] importing batch" }
end
```

### Parameter and redirect filtering

Request parameters are filtered before logging with `Saci.filter_params`. By default, `Saci.filter_parameters` filters 12 sensitive patterns: `passw`, `email`, `secret`, `token`, `_key`, `crypt`, `salt`, `certificate`, `otp`, `ssn`, `cvv`, and `cvc`.

- A plain `String` matches case-insensitively as a substring (`"passw"` matches `password` and `password_confirmation`).
- A `String` prefixed with `=` matches the full key case-insensitively (`"=code"` filters `code` without hiding `postal_code`).
- A `Regex` matches the key directly.

```crystal
Saci.filter_parameters += ["api_key", /^secret_/, "=code"]

# Keep route path param :code visible (e.g. /items/:code) while form/query "code" stays filtered
Saci.unfiltered_path_parameters = ["code"]
```

To hide sensitive query strings in `Redirected to ...` log lines emitted by `Controller#redirect_to`, configure `Saci.filter_redirect`:

```crystal
Saci.filter_redirect = ["oauth.example.com", "access_token"]
```

Any redirect URL containing a listed substring is logged as `[FILTERED]`.

## SQL query logging

Every query executed through `Saci::Record` publishes a `sql.saci` notification. Saci subscribes to `sql.saci` and logs each statement at `:info` under the `saci.sql` log source (`Saci::SQL_LOG`).

In text format, `Saci::TextLogFormatter` labels queries with the model name and operation derived from the SQL statement, plus the execution time in milliseconds:

```text
2026/11/14 03:15:02.494236 INFO  Post Load (0.8ms)  SELECT "posts".* FROM "posts" WHERE "posts"."id" = 42 LIMIT 1
2026/11/14 03:15:02.495102 INFO  Post Update (1.1ms)  UPDATE "posts" SET "title" = 'Updated' WHERE "posts"."id" = 42
2026/11/14 03:15:02.495900 INFO  TRANSACTION (0.2ms)  COMMIT
```

Labels recognize `SELECT` (`Load`), `INSERT` (`Create`), `UPDATE` (`Update`), `DELETE` (`Destroy`), CTE (`WITH`) queries, schema-qualified tables, registered model table names, and transaction statements (`BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`, `RELEASE`). Unrecognized or DDL statements fall back to `SQL`. When terminal colors are enabled, statements are colored by verb: reads in blue, inserts in green, updates in yellow, deletes and rollbacks in red, transactions in cyan, and other statements in purple.

### Single-line SQL and inline bind values

Two formatting options control how SQL text appears in logs:

- **Single-line collapsing (`Saci.log_sql_single_line`)**: Enabled by default (`true`). Multi-line SQL statements are collapsed onto a single line via `Saci.squish_sql`, preserving string literals and converting `--` line comments into `/* ... */` block comments so collapsed queries stay readable. Disable with `Saci.log_sql_single_line = false` or `SACI_LOG_SQL_SINGLE_LINE=0`.
- **Inline bind parameters (`Saci.log_query_binds?`)**: Enabled by default in `development` and disabled in `test`, `staging`, and `production`. When enabled, `?` and `$N` placeholders outside SQL literals, comments, dollar-quoted strings, and JSONB operators (`??`, `?|`, `?&`) are replaced with readable literals via `Saci::Record.interpolate_sql_binds` (truncating strings longer than 1024 bytes). This interpolation affects log output only; the database still executes the parameterized query. Override with `Saci.log_query_binds = true` / `false` / `nil` (restores default) or `SACI_LOG_QUERY_BINDS=1` / `0`.

Turn SQL logging off completely with `Saci.log_queries = false` or `SACI_LOG_QUERIES=0`.

### Slow query threshold

Any query whose duration meets or exceeds `Saci.slow_query_threshold` (default `200.milliseconds`) logs a warning (`Slow query <ms>ms: <sql>`) and invokes an optional callback registered with `Saci.on_slow_query`:

```crystal
Saci.slow_query_threshold = 100.milliseconds

Saci.on_slow_query do |sql, duration|
  Saci.logger.warn { "Investigate slow query (#{duration.total_milliseconds.round(1)}ms): #{sql}" }
end
```

Call `Saci.reset_slow_query_handler!` to clear the callback (for example in specs).

## Custom instrumentation and structured events

`Saci::Notifications` provides synchronous, in-process pub/sub instrumentation modeled after ActiveSupport::Notifications. Durations are measured in monotonic milliseconds.

```crystal
subscription = Saci::Notifications.subscribe("export.app") do |event|
  Saci.logger.info { "#{event.name} finished in #{event.duration_ms.round(2)}ms (rows=#{event["rows"]})" }
end

Saci::Notifications.instrument("export.app", {"rows" => 250}) do
  # run export
end

Saci::Notifications.unsubscribe(subscription)
```

`subscribe` accepts either an exact `String` or a `Regex` pattern (such as `/\.saci\z/`). If an instrumented block raises, `Notifications.instrument` adds `"exception"` and `"exception_message"` to the payload, notifies subscribers, and re-raises the exception.

Payload values use the union `Saci::Notifications::Value` (`String | Symbol | Int32 | Int64 | Float32 | Float64 | Bool | Time | Time::Span | Nil`). `Saci::Notifications::Event` exposes `name`, `payload`, `duration` (alias `duration_ms`), `duration_seconds`, `time`, and `event[key]` / `event[key]?`.

### Built-in instrumentation events

| Event | Payload keys | Notes |
|---|---|---|
| `process_action.saci` | `controller`, `action`, `method`, `path`, plus `exception`/`exception_message` on error | Emitted around controller dispatch when observed. |
| `sql.saci` | `sql`, `adapter`, `binds`, optional `logged_sql` | Emitted around `Record` queries, execs, scripts, and `COPY IN`. |
| `deliver.saci` | `mailer`, `to`, `from`, `subject`, plus `exception`/`exception_message` on error | Emitted around `Saci::Mailer::Mail#deliver_now`. |
| `enqueue.saci` | `job`, `queue` | Requires `require "saci/job"`. Emitted around `Saci::Job.enqueue`. |
| `perform.saci` | `job`, `queue`, `attempt` | Requires `require "saci/job"`. Emitted via the job perform observer. |

### Ad-hoc structured events (`Saci.event`)

`Saci.event` (`Saci::EventReporter`) shares the `Saci::Notifications` subscriber registry and attaches fiber-local context attributes to events emitted with `notify`:

```crystal
Saci.event.subscribe("billing.invoice_paid") do |event|
  Saci.logger.info { "Invoice #{event["invoice_id"]} paid by tenant #{event["tenant"]}" }
end

Saci.event.with_context({"tenant" => "acme"}) do
  Saci.event.notify("billing.invoice_paid", {"invoice_id" => 1042_i64})
end
```

`Saci.event` also provides `instrument`, `context` / `context=`, `tags`, and `with_tags`.

## Error pages and error reporting

Saci renders different error responses in local development versus production and provides hooks for custom error apps and external error trackers.

### Development error page

When an unhandled exception occurs on a local HTML request and `Saci.show_detailed_exceptions?` is `true` (the default everywhere except `production` and `staging`), the router renders `Saci::Exceptions.dev_page`. The page includes:

- HTTP status, exception class, escaped message, and request line.
- A source code excerpt (6 lines above and below) around the first application frame.
- Application backtrace cleaned by `Saci::BacktraceCleaner` and a collapsible full backtrace.
- Collapsible filtered request parameters, request headers (with `Authorization`, `Cookie`, `X-Api-Key`, and `Proxy-Authorization` replaced by `[FILTERED]`), and request metadata.

Override visibility explicitly with `Saci.show_detailed_exceptions = true` or `false` (`nil` restores the environment default), or via `config.show_detailed_exceptions=`.

### Production error pages

`Saci::Middleware::ShowExceptions` intercepts framework and exception error responses (`400`, `404`, `422`, `500`) in `production` when `config.default_error_pages` is `true` (the default), or in any environment when a custom `config.exceptions_app` is configured.

Controller-rendered error responses (such as rendering a form with status `422` or a custom JSON `404`) pass through untouched, and normal or streaming responses are never buffered.

The built-in `Saci::Exceptions.default_app` serves:

- `public/<status>.html` (under `config.public_file_server.root`) when the file exists and the client accepts HTML, falling back to a built-in HTML page.
- `text/plain` (`"404 Not Found\n"`) for API and non-HTML clients.

Replace the error renderer with a custom `exceptions_app` (accepting 3, 2, or 1 arguments):

```crystal
Saci.configure do |config|
  config.exceptions_app = ->(context : HTTP::Server::Context, status : Int32, ex : Exception?) {
    context.response.status_code = status
    context.response.content_type = "application/json; charset=utf-8"
    context.response.print({error: Saci::Exceptions::TITLES[status]? || "Error", status: status}.to_json)
  }
end
```

### Error reporting and backtrace cleaning

Register a global error reporter to forward unhandled server exceptions to an external tracker:

```crystal
Saci.configure do |config|
  config.error_reporter = ->(ex : Exception) {
    Saci.logger.error(exception: ex) { "Unhandled exception" }
  }
end
```

The router calls `Saci.report_error(ex)` on unhandled 500 errors and rescues any failure inside the reporter so reporting errors never mask the HTTP response.

`Saci::BacktraceCleaner.clean(backtrace, includes: ..., excludes: ...)` keeps frames under the current working directory, strips shards in `lib/` and Saci's own source, removes internal `__saci_*` frames, stops at controller dispatch frames (`__saci_dispatch_*`), and returns relative paths. Register custom filters with `Saci::BacktraceCleaner.add_silencer { |frame| ... }` and clear them with `Saci::BacktraceCleaner.remove_silencers!`. File and line information requires debug symbols (the default for `crystal build` and `crystal spec`; `--no-debug` omits them).

## Built-in metrics

`Saci::Metrics` tracks in-process operational counters, per-route request durations, and database gauges with no external dependencies. Tracking is mutex-guarded and becomes a no-op when `Saci::Metrics.enabled = false`.

| Method | Description |
|---|---|
| `Saci::Metrics.track_request(route, status, elapsed_ms)` | Increments total requests, per-status counts, per-route counts, and cumulative route duration. |
| `Saci::Metrics.time(route, status = 200) { ... }` | Measures a block's duration in milliseconds and records it via `track_request`. |
| `Saci::Metrics.job_ok!` / `Saci::Metrics.job_failed!` | Increments completed or failed job counters. |
| `Saci::Metrics.cache_hit!` / `Saci::Metrics.cache_miss!` | Increments cache hit or miss counters. |
| `Saci::Metrics.enabled=` | Enables or disables metric recording (default `true`). |
| `Saci::Metrics.reset!` | Resets all counters, sets `enabled = true`, and resets diagnostics settings. |

Metrics collection is decoupled from controllers, jobs, and caches so you control what is tracked:

```crystal
class ApplicationController < Saci::Controller
  before_action :metrics_begin
  after_action :metrics_record

  @metrics_started : Time::Instant? = nil

  private def metrics_begin
    @metrics_started = Time.instant
  end

  private def metrics_record
    if started = @metrics_started
      Saci::Metrics.track_request(
        "#{self.class}##{action_name}",
        response.status_code,
        (Time.instant - started).total_milliseconds
      )
    end
  end
end
```

When using background jobs (`require "saci/job"`), you can wire error tracking via `Saci::Job.on_error { |_, _| Saci::Metrics.job_failed! }`. Loading `saci/job` also extends `Saci::Metrics.db_info` so `pending` and `dead` durable queue counts are populated alongside `size_bytes` (SQLite file size, PostgreSQL `pg_database_size`, or MySQL table/index bytes).

### Mounting the metrics endpoint

`Saci::Metrics::Controller` has no built-in authentication. Mount it behind an admin check, internal listener, or reverse-proxy rule:

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/metrics", Saci::Metrics::Controller, :index
end
```

By default `GET /metrics` returns `application/json` (`Saci::Metrics.snapshot_json`) with `enabled`, `requests` (`total`, `by_status`, `routes` with `count` and `avg_ms`), `jobs` (`ok`, `failed`, `pending`, `dead`), `cache` (`hits`, `misses`), and `db` (`size_bytes`).

Sending `?format=prom` (or `prometheus`, `txt`, `text`) or `Accept: text/plain` returns Prometheus text exposition (`Saci::Metrics.to_prometheus`) exporting `saci_requests_total`, `saci_requests_by_status_total`, `saci_route_requests_total`, `saci_request_duration_ms_sum`, `saci_jobs_ok_total`, `saci_jobs_failed_total`, `saci_cache_hits_total`, `saci_cache_misses_total`, `saci_db_pending_jobs`, `saci_db_dead_jobs`, and `saci_db_size_bytes`.

## Production diagnostics

`Saci::Metrics::DiagnosticsController` exposes an opt-in JSON snapshot of runtime memory, GC heap statistics, fiber counts, database connection pools, and in-process caches. It is disabled by default and answers `404` until explicitly enabled:

```crystal
# config/initializers/diagnostics.cr
Saci::Metrics.diagnostics_enabled = true
Saci::Metrics.diagnostics_token = ENV["SACI_DIAGNOSTICS_TOKEN"]?

# routes
r.get "/diagnostics", Saci::Metrics::DiagnosticsController, :index
```

| Setting | Environment variable | Default | Description |
|---|---|---|---|
| `Saci::Metrics.diagnostics_enabled=` | `SACI_DIAGNOSTICS=1` | `false` | Enables the endpoint (`404` while disabled). |
| `Saci::Metrics.diagnostics_token=` | `SACI_DIAGNOSTICS_TOKEN` | `nil` | Requires matching token via `X-Saci-Diagnostics-Token` header or `?token=` query param (constant-time comparison). |
| `Saci::Metrics.diagnostics_local_only=` | — | `true` | When no token is configured, restricts access to loopback (`127.0.0.0/8`, `::1`). Setting this to `false` without a token denies every request (`403`). |

The JSON response from `Saci::Metrics.diagnostics_json` contains:

- `process`: `pid`, `rss_kb`, `rss_bytes`, `vm_hwm_kb`, `vm_hwm_bytes`, and `threads` (read from `/proc/self/status` on Linux; `null` where unavailable).
- `gc`: `heap_size`, `free_bytes`, `unmapped_bytes`, `bytes_since_gc`, and `total_bytes` from `GC.stats`.
- `fibers`: active fiber count in single-threaded builds (`null` when compiled with `-Dexecution_context` or `-Dpreview_mt`).
- `db.pools`: per-database `open_connections`, `idle_connections`, `in_flight_connections`, and `max_connections`.
- `caches`: `sql` (`models`, `entries`, `by_model`), `manifests` (`assets`, `vite`, `importmap_pins`, `stimulus_controllers`), and `i18n` (`locales`, `translations`).

## Health check endpoint

`Saci::Middleware::HealthCheck` is part of the default middleware stack and answers `GET` and `HEAD` requests on `/up` with status `200`, `Content-Type: text/plain; charset=utf-8`, `Cache-Control: no-store`, and body `OK` (empty for `HEAD`).

```crystal
Saci.configure do |config|
  config.healthcheck_path = "/up"          # set to nil to disable
  config.silence_healthcheck_path = true   # false logs "Health check: GET /up"
end
```

The middleware runs before the router and never emits the router's `Completed` request log line. If your router defines an explicit route for the same path, your application route takes precedence so you can add custom readiness checks (such as pinging the database). See [Deployment](deployment.md) for configuring container and reverse-proxy health checks.
