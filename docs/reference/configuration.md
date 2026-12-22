# Configuration reference

A Saci app is configured with Crystal code, YAML files and environment
variables. This page lists where each kind of setting lives, the
options of `Saci.configure`, the built-in middleware, the server
settings and the environment variables Saci reads. Settings that belong
to one subsystem (jobs, mailers, storage, caching and so on) are
documented in that subsystem's guide.

## Where settings live

| Place | Use it for |
|---|---|
| `config/environments/<env>.cr` | Settings for one environment. Each file wraps its code in `if Saci.env == "production"`, so every file can be required and only the current environment's block runs. |
| `config/initializers/*.cr` | Settings shared by every environment, and setup code that runs at boot. |
| `config/*.yml` | Declarative per-environment settings: `database.yml`, `server.yml`, `cache.yml`, `queue.yml`, `cable.yml`, `storage.yml`, `recurring.yml`. |
| Environment variables | Deployment values: `APP_ENV`, `DATABASE_URL`, `SECRET_KEY_BASE`, `PORT` and the variables below. They override the YAML files. |
| `config/credentials.yml.enc` | Secrets, read with `Credentials.dig("aws.access_key")`. See [Deployment](../guides/deployment.md). |

`APP_ENV` selects the environment: `development` (the default), `test`,
`staging` or `production`. Read it with `Saci.env`,
`Saci.production?` and `Saci.staging?`. Production and staging refuse
to boot without a secret key and never show detailed error pages.

In development and test, `.env` and `.env.<APP_ENV>` in the app root are
loaded before anything else, by the app and by the CLI. Real environment
variables always win, and `.env.<APP_ENV>` wins over `.env`. The files
accept `KEY=value`, `export KEY=value`, single and double quotes (double
quotes understand `\n`, `\r`, `\t`, `\"` and `\\`), comments and blank
lines. Production and staging ignore them.

## `Saci.configure`

```crystal
Saci.configure do |config|
  config.hosts = ["example.com", "www.example.com"]
  config.trusted_proxies = ["10.0.0.0/8"]
  config.force_ssl = true
  config.max_request_body = 10.megabytes

  config.cors do |cors|
    cors.allowed_origins = ["https://app.example.com"]
    cors.credentials = true
  end

  config.middleware.use RequestTimer.new
end
```

Several options also have module-level setters (`Saci.force_ssl = true`,
`Saci.log_level = :debug`). Both forms change the same value.

### Request handling

| Option | Default | Meaning |
|---|---|---|
| `hosts` | `[]` | Host names the app answers to. Requests for other hosts get `403`. Empty allows every host. Entries are host names (`example.com`), wildcards for subdomains (`*.example.com`), `*` for any host, and may carry a port (`example.com:8080`). |
| `host_authorization` | `true` | Set to `false` to turn host checking off even when `hosts` is set. |
| `trusted_proxies` | `[]` | IP addresses or CIDR blocks allowed to set `X-Forwarded-For`. The client address (`request.remote_ip`, rate limits, logs) comes from the first untrusted address. Empty ignores the header. |
| `assume_ssl` | `false` | Treat every request as HTTPS. Use it behind a TLS-terminating proxy that does not send `X-Forwarded-Proto`. |
| `force_ssl` | `false` | Redirect plain HTTP requests (except loopback hosts and the health check) to HTTPS, send HSTS and mark cookies `Secure`. Generated apps turn it on in production. |
| `max_request_body` | `nil` | Largest accepted request body in bytes; larger requests get `413`. `nil` means no limit. |
| `max_headers_size`, `max_request_line_size` | `nil` | Limits passed to the HTTP server. |
| `healthcheck_path` | `"/up"` | Path of the built-in health check, which answers `200 OK` when no app route matches it. `nil` disables it. |
| `silence_healthcheck_path` | `true` | Keep health check requests out of the request log. |
| `socket_buffer_size` | `4000` | Read and write buffer per connection, in bytes. Small buffers keep idle connections cheap. `nil` uses the standard library's 32 KiB. |
| `websocket_buffer_size` | `2000` | Read buffer of each WebSocket connection, in bytes. Larger messages are assembled across reads. |
| `request_timeout`, `keep_alive_timeout` | `nil` | Enforced by the HTTP server on request reads. `request_timeout` closes a connection whose request (line, headers or body) sends no data for that long; the timer restarts whenever data arrives, so slow uploads still finish. `keep_alive_timeout` closes an idle keep-alive connection. Responses, SSE, streaming and WebSocket connections are never timed. `nil` turns a timeout off. When unset, `listen_gracefully` uses the values from `config/server.yml`. |

### Errors and logging

| Option | Default | Meaning |
|---|---|---|
| `show_detailed_exceptions` | development only | Render the detailed error page (backtrace, request, source) instead of the generic error page. Never enabled in production or staging. |
| `default_error_pages` | `true` | In production, render the built-in error pages, or `public/<status>.html` when it exists. |
| `exceptions_app` | `nil` | A proc that renders error responses yourself: `->(context, status, exception) { ... }` (two- and one-argument forms are accepted too). |
| `error_reporter` | `nil` | A proc called with every unhandled exception, for error tracking services. |
| `log_level` | `:info` (`:debug` in development) | Minimum log severity. `LOG_LEVEL` overrides it. |
| `log_requests` | `true` | Log one line per request. |
| `filter_parameters` | `password`, `password_confirmation`, `token`, `secret` | Parameter names replaced with `[FILTERED]` in logs. Strings match as case-insensitive substrings, strings starting with `=` match exactly, and a `Regex` matches as given. |
| `unfiltered_path_parameters` | `[]` | Route parameters to keep visible even when their name matches a filter. |

See [Logging and metrics](../guides/logging-and-metrics.md) for the log
format, query logging and diagnostics.

### Static files: `public_file_server`

```crystal
Saci.configure do |config|
  config.public_file_server do |files|
    files.headers = {"X-Content-Type-Options" => "nosniff"}
    files.digest_pattern = /-[0-9a-f]{8,}\.(pmtiles|mvt)\z/
  end
end
```

| Option | Default | Meaning |
|---|---|---|
| `enabled` | `true` | Serve files from `root`. Turned off automatically when the directory does not exist. |
| `root` | `"public"` | Directory to serve. |
| `cache_control` | per environment | `Cache-Control` for files without a digest in their name. |
| `digest_cache_control` | `"public, max-age=31536000, immutable"` | `Cache-Control` for fingerprinted files. |
| `digest_pattern` | SHA-256 digest | Which file names count as fingerprinted. |
| `headers` | `{}` | Extra headers on every file. |
| `index_files` | `["index.html"]` | Files served for a directory path. |
| `extra_roots` | `[]` | Directories outside `root` that symlinks may point into. Any other target outside `root` is refused. |
| `entry_cache_ttl` | `1.second` | How long the list of top-level entries in `root` is cached. Requests whose first path segment is not one of them skip the file system. |

Static files and `send_file` answer byte ranges (`206 Partial Content`),
conditional requests (`ETag`, `Last-Modified`, `If-Range`) and `HEAD`.
Content types come from `Saci::MimeTypes`; register more with
`Saci::MimeTypes.register(".fgb", "application/vnd.flatgeobuf")`.

### Development assets: `assets`

| Option | Default | Meaning |
|---|---|---|
| `enabled` | `nil` | `nil` serves `/assets/*` from the source directory in development and test only. |
| `source` | `"src/assets"` | Source directory. |
| `prefix` | `"/assets"` | URL prefix. |

### Compression: `compression`

| Option | Default | Meaning |
|---|---|---|
| `enabled` | `false` | Gzip responses for clients that accept it. |
| `min_size` | `1024` | Smallest body to compress, in bytes. |
| `level` | gzip default | Compression level. |
| `content_types` | text, JSON, JavaScript, SVG, GeoJSON, vector tiles | Content types to compress. |

Binary bodies and event streams are written through without buffering,
and `206` responses are never compressed. Static files with a `.gz`
sibling (written by `saci assets:precompile`) are sent as they are.

### CORS: `cors`

| Option | Default | Meaning |
|---|---|---|
| `allowed_origins` | `[]` | Origins allowed to make cross-origin requests: exact origins, `"*"`, or patterns. Empty turns CORS off. |
| `allowed_methods` | `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` | Methods answered in preflight responses. |
| `allowed_headers` | `["*"]` | Request headers allowed in preflight responses. |
| `exposed_headers` | `[]` | Response headers exposed to the browser. |
| `credentials` | `false` | Send `Access-Control-Allow-Credentials: true`. |
| `max_age` | `nil` | How long browsers may cache a preflight response, in seconds. |

### HTTPS: `ssl_options`

| Option | Default | Meaning |
|---|---|---|
| `hsts` | `true` | Send `Strict-Transport-Security` when `force_ssl` is on. |
| `hsts_max_age` | `31536000` | HSTS `max-age`, in seconds. |
| `hsts_include_subdomains` | `true` | Add `includeSubDomains`. |
| `hsts_preload` | `false` | Add `preload`. |
| `secure_cookies` | `true` | Mark cookies `Secure` when `force_ssl` is on. |
| `redirect_exclude` | `[]` | Paths that are never redirected to HTTPS, or a proc `->(request : HTTP::Request) { ... }` that returns `true` for requests to leave alone. |

## Middleware

A middleware is a plain `HTTP::Handler`. The built-in stack runs in this
order, before the router:

| Handler | Job |
|---|---|
| `Middleware::Head` | Answers `HEAD` requests with the headers `GET` would send. |
| `Middleware::RemoteIp` | Resolves the client address through `trusted_proxies`. |
| `Middleware::HostAuthorization` | Enforces `hosts`. |
| `Middleware::SSL` | `force_ssl` redirects and HSTS. |
| `Middleware::DevAssets` | `/assets/*` from `src/assets` in development. |
| `Middleware::Static` | Files from `public/`. |
| `Middleware::HealthCheck` | The health check path. |
| `Middleware::CORS` | CORS headers and preflight requests. |
| `Middleware::RequestBodyLimit` | `max_request_body`. |
| `Middleware::ShowExceptions` | Error pages. |
| `Middleware::Compression` | Gzip. |
| `Middleware::FrameworkAssets` | Saci's own JavaScript (Turbo, Stimulus, islands). |

Change the stack in `Saci.configure`:

```crystal
Saci.configure do |config|
  config.middleware.use AuthHandler.new(secret: ENV["SECRET"])   # append an instance
  config.middleware.use TimingHandler, header: "X-Timing"         # or a class and its options
  config.middleware.insert_before Middleware::Static, RequestId.new
  config.middleware.insert_after Middleware::RemoteIp, GeoIpHandler.new
  config.middleware.swap Middleware::ShowExceptions, MyErrorPages.new
  config.middleware.delete Middleware::HostAuthorization
end
```

Built-in handlers that are turned off by their settings stay in the
stack as targets for `insert_before`, `insert_after` and `swap`, and
skip themselves at runtime. `saci middleware` prints the resolved chain.

## Boot hooks

```crystal
Initializers.before_configuration { Saci.log_level = :debug }
Initializers.to_prepare { Registry.reset! }   # may run again on reload; keep it idempotent
Initializers.after_initialize { Warmup.run }  # runs once, after configuration
```

## YAML configuration files

Files in `config/` are read with `Saci.config_for(:name)`, which returns
the section for the current `APP_ENV`. Keys can be read as strings or
symbols:

```crystal
cache = Saci.config_for(:cache)
cache[:store]                                    # "memory"
Saci.config_for!(:storage)                       # raises when the file or section is missing
Saci::ConfigFile.database_url                    # URL assembled from config/database.yml
```

Only two template forms are interpolated before parsing:
`<%= ENV["NAME"] %>` and `<%= ENV.fetch("NAME", "default") %>`. YAML
anchors and merge keys (`<<: *default`) work as usual.

## Server settings

`config/server.yml` sets the HTTP server per environment.
`config/server.cr` loads it into `Saci::Deploy::ServerConfig` and applies
environment variables on top, so the order of precedence is: defaults,
then the YAML file, then the environment.

| Key | Default | Environment variable | Meaning |
|---|---|---|---|
| `host` | `127.0.0.1` | `HOST` | Address to bind. Use `0.0.0.0` in containers. |
| `port` | `3000` | `PORT` | Port to listen on. |
| `threads` | `1` | `SACI_THREADS` | Worker threads. Only takes effect in a binary built with `-Dexecution_context`. |
| `reuse_port` | `false` | `SACI_REUSE_PORT=1` | Set `SO_REUSEPORT`, so several processes can share the port. |
| `shutdown_timeout` | `10` | `SACI_SHUTDOWN_TIMEOUT` | Seconds to wait for in-flight requests after `SIGTERM`. |
| `keep_alive_timeout`, `request_timeout` | `5`, `30` | `SACI_KEEP_ALIVE_TIMEOUT`, `SACI_REQUEST_TIMEOUT` | Idle keep-alive limit, and the longest a request may go without sending data. Enforced by the server; `off` disables one. |
| `pid_file` | none | `SACI_PIDFILE` | Write the process id to this file. |

Durations are seconds, or strings such as `"250ms"`, `"5s"` and `"2m"`.

## Environment variables

### Application

| Variable | Meaning |
|---|---|
| `APP_ENV` | Environment name. |
| `DATABASE_URL` | Primary database URL. Overrides `config/database.yml`. |
| `DATABASE_URL_<NAME>` | URL of a named database, used by the `--all` and `--database=NAME` CLI options. |
| `SECRET_KEY_BASE` | Secret for signed and encrypted cookies, sessions and tokens. Required in production and staging. |
| `RAILS_MASTER_KEY` | Key for `config/credentials.yml.enc` when `config/master.key` is absent. |
| `SACI_ROOT` | App root used to find `.env` files and `log/`. Defaults to the current directory. |
| `SACI_TIME_ZONE` | Default time zone (default `UTC`). |
| `SACI_MT` | `1` enables multithreading at boot (set by `saci serve --mt`). |
| `REDIS_URL` | Used by the Redis adapters when no URL is passed explicitly. |

### Logging

| Variable | Meaning |
|---|---|
| `LOG_LEVEL` | Minimum severity (`debug`, `info`, `warn`, `error`). |
| `SACI_LOG_FORMAT` | `json` writes JSON log lines; anything else writes text. |
| `SACI_LOG_COLOR` | `1` or `0` forces colored output on or off. `NO_COLOR` turns it off. |
| `SACI_LOG_QUERIES` | `0` stops logging SQL queries. `saci db:*` commands default it to `0`; `1` (or `--verbose`) shows them. |
| `SACI_LOG_QUERY_BINDS` | `1` or `0` shows or hides bound values in query logs (shown in development by default). |
| `SACI_LOG_SQL_SINGLE_LINE` | `0` keeps line breaks in logged SQL. |
| `SACI_DIAGNOSTICS`, `SACI_DIAGNOSTICS_TOKEN` | Enable the diagnostics endpoint and protect it with a token. See [Logging and metrics](../guides/logging-and-metrics.md). |

### CLI

| Variable | Meaning |
|---|---|
| `SACI_BIN` | The `saci` binary that `bin/saci`, `bin/setup` and `bin/dev` run. |
| `SACI_SPINNER` | `0` turns off the compile progress animation, `1` forces it. |
| `SACI_LINKER` | `mold` or `lld` picks the linker for CLI builds, `default` keeps the system linker. Without it, the CLI uses `mold` or `ld.lld` when installed. |
| `SACI_ALLOW_PRODUCTION_DB` | `1` lets destructive `db:*` commands run against a production database. |
| `EDITOR` | Editor for `saci credentials:edit`. |

### Testing

| Variable | Meaning |
|---|---|
| `SACI_TEST_DATABASE_URL` | Test database URL for the testing kit (falls back to `DATABASE_URL`, then a SQLite file). |
| `SACI_FIXTURES_PATH` | Fixture directory (default `spec/fixtures`). |
