# Performance

Saci compiles to native code with Crystal and runs concurrent requests on lightweight fibers. Core (`require "saci"`) includes multithreading activation, adaptive garbage-collector pacing, tuned HTTP and WebSocket socket buffers, server configuration, and an allocation benchmark harness.

For build and link speed optimization, see [Compile times](compile-times.md). For detecting query bottlenecks, see [N+1 detection](n-plus-one.md).

## Multithreading

Crystal runs single-threaded by default. To distribute fibers across OS worker threads, compile with `-Dexecution_context` and call `Saci.enable_multithreading!` once at boot before starting the HTTP server:

```crystal
# Enable when compiled with -Dexecution_context
Saci.enable_multithreading! if ENV["SACI_MT"]? == "1"

# Or request an explicit worker count
Saci.enable_multithreading!(workers: 4)
```

Without `-Dexecution_context` (or `-Dpreview_mt`), `Saci.enable_multithreading!` is a no-op and `Saci.multithreaded?` returns `false`, so the same entrypoint runs in single-threaded builds.

In development, pass `--mt` (and optionally `--workers`) to `saci serve`:

```sh
saci serve --mt --workers 4
```

`saci serve --mt` compiles with `-Dexecution_context`, sets `SACI_MT=1`, and sets `CRYSTAL_WORKERS` when `--workers` is given. For production binaries, include `-Dexecution_context` in your build command:

```sh
crystal build src/my_app.cr --release --no-debug -Dexecution_context -o bin/my_app
CRYSTAL_WORKERS=4 SACI_MT=1 ./bin/my_app
```

When `workers` is omitted, `Saci.enable_multithreading!` defaults to `Fiber::ExecutionContext.default_workers_count`, which honors `CRYSTAL_WORKERS` and otherwise uses the host CPU count.

### Fiber-local state and thread safety

Framework request state is stored on the `Fiber` instance rather than in shared globals:

- Database transactions and `Saci::Record.connected_to` database routing are fiber-local, so concurrent requests can run isolated transactions and target different databases without cross-talk.
- `Saci::CurrentAttributes` (including `Saci::Current`), `Saci::I18n` fiber locales, `Saci::TimeZone` current zones, and `Saci.tagged` log tag stacks are fiber-local. When spawning background fibers that need the caller's request context, use `Saci.spawn` instead of bare `spawn` so `Current` attributes, locale, and time zone are copied and cleaned up automatically.
- Internal framework registries, caches, and `crystal-db` connection pools are synchronized for concurrent access.

Keep these caveats in mind when writing multithreaded application code:

- **Do not share `HTTP::Client` across fibers.** Create a client per fiber or use a pool.
- **Synchronize mutable shared state.** Any class variable (`@@...`) or global collection mutated across requests needs a `Mutex` or `Atomic`.
- **Diagnostics fiber count.** Under `-Dexecution_context` or `-Dpreview_mt`, `Saci::Metrics.diagnostics_json` reports `"fibers": null` because Crystal does not expose global fiber enumeration across execution contexts.
- **Test with threads enabled.** Run your suite with `CRYSTAL_WORKERS=4 crystal spec -Dexecution_context` (or `SACI_EXECUTION_CONTEXT=1 bin/ci`) to catch data races before deployment.

## Garbage-collector tuning

Crystal uses the Boehm garbage collector. Two mechanisms control its CPU and memory behavior in production: Boehm's `GC_MARKERS` thread count and Saci's adaptive `Saci::GCTuner`.

### Parallel GC markers (`GC_MARKERS`)

By default, Boehm spawns one parallel mark thread per CPU core. On multi-core hosts this increases boot thread count and resident memory for small apps. Generated Dockerfiles, `config/deploy.yml`, and systemd unit files set:

```sh
GC_MARKERS=2
```

Two marker threads keep RSS and thread count low without reducing throughput for typical web workloads. Raise `GC_MARKERS` for allocation-heavy services on dedicated hosts, or set `GC_MARKERS=1` to minimize thread count and RSS.

### Minimizing resident memory (`-Dwithout_openssl`, `-Dwithout_zlib`, `-Dsaci_without_bigdecimal`)

Saci's core cryptography (signed/encrypted cookies, sessions, CSRF tokens, asset digests, record encryption, WebSocket handshakes, JWT HS256, `saci/job`, `saci/otp`, and `saci/storage` URL signing) is implemented in pure Crystal. Applications deployed behind a TLS-terminating reverse proxy (such as Kamal proxy, Thruster, Caddy, or Nginx) can trim unused native libraries and runtime code with compile-time flags:

- `-Dwithout_openssl`: omits `libssl` and `libcrypto` (~2 MB RSS) when the app makes no outbound HTTPS requests.
- `-Dwithout_zlib`: omits `libz` and in-process gzip compression when the reverse proxy handles response compression (precompressed `.gz` files on disk are still served as raw bytes).
- `-Dsaci_without_bigdecimal`: omits `BigDecimal` / `libgmp` (~200 KB RSS and smaller `Saci::Record::Value` union) when the app has no `Decimal` columns.
- `-Dsaci_without_sqlite`: omits the SQLite driver and `libsqlite3` when every database is PostgreSQL or MySQL.
- `-Dsaci_no_dev_page`: omits the local HTML exception page and backtrace/source-excerpt helpers from production binaries.

```sh
crystal build src/my_app.cr --release --no-debug \
  -Dwithout_openssl -Dwithout_zlib -Dsaci_without_bigdecimal -Dsaci_no_dev_page \
  -o bin/my_app
GC_MARKERS=1 ./bin/my_app
```

The `pg` shard requires `openssl` for its login, which would link `libssl` and `libcrypto` again. Put Saci's stand-in ahead of the standard library to leave them out:

```sh
CRYSTAL_PATH="lib/saci/compat/without_openssl:$(crystal env CRYSTAL_PATH)" \
  crystal build src/my_app.cr --release --no-debug -Dwithout_openssl -o bin/my_app
```

It authenticates with SCRAM-SHA-256 and does not support TLS to the database: connecting to a server that offers TLS raises unless the URL says `sslmode=disable`. Use it only when the database is reached over a private network.

On crystal-alpha, whose HTTP client has its own TLS, `HTTP::Client` and `Saci::Fetch` keep making HTTPS requests in a `-Dwithout_openssl` build.

Combining these flags with `GC_MARKERS=1` (and optionally `SACI_MEMORY_LIMIT` or `GC_FREE_SPACE_DIVISOR=6`) keeps typical apps around **8–9 MB RSS** even after thousands of requests.

### Adaptive GC pacing (`Saci::GCTuner`)

Boehm triggers a collection when bytes allocated since the last collection reach roughly `live_data / free_space_divisor`. A high divisor keeps memory small at the cost of frequent collections; a divisor of `1` reduces collection frequency while allowing the heap to grow to about twice the live set.

`Saci::GCTuner` samples `GC.prof_stats` periodically and adjusts Boehm's `free_space_divisor` (between `1` and `64`, with a `1.25` safety margin) to stay within a memory budget. Once the divisor reaches `1` and headroom still remains—common for HTTP servers with a small live heap and high per-request allocation—the tuner raises `GC_set_min_bytes_allocd` (up to half the budget) so collections remain infrequent without exceeding the limit.

Both `Application#listen` and `Application#listen_gracefully` call `Saci::GCTuner.start_from_env` automatically at boot. Configure one environment variable per process (divide container memory across processes if running multiple replicas in one container):

| Variable | Mode | Example | Description |
|---|---|---|---|
| `SACI_MEMORY_LIMIT` | Total RSS | `SACI_MEMORY_LIMIT=512M` | Budgets the whole process resident set. Reads `/proc/self/statm` on Linux and subtracts non-heap memory (fiber stacks, socket buffers, libraries) from the heap budget. Prefer this when non-heap memory grows (for example many WebSocket connections). |
| `SACI_GC_HEAP_LIMIT` | GC heap only | `SACI_GC_HEAP_LIMIT=384M` | Budgets the Boehm GC heap directly. |

`SACI_MEMORY_LIMIT` holds what the process takes over the limit (fragmentation, pages the collector keeps) against the heap budget, and never collects more often than Boehm's default pacing needs for the live data. A limit below what the process needs therefore settles at that floor. Set it by measuring: a limit too close to the floor costs CPU on pages that allocate a lot.

Size values accept raw bytes or `K`, `M`, `G` (and `KB`, `MB`, `GB`) suffixes, including decimals such as `1.5G`. When neither variable is set, `Saci::GCTuner` does not start and Boehm's defaults (including `GC_FREE_SPACE_DIVISOR`) remain unchanged.

You can also start, inspect, or stop the tuner programmatically:

```crystal
Saci::GCTuner.start(512_u64 * 1024 * 1024, interval: 200.milliseconds, rss: true)

Saci::GCTuner.limit            # configured budget in bytes
Saci::GCTuner.divisor          # current Boehm free_space_divisor
Saci::GCTuner.min_bytes_allocd # current Boehm minimum bytes between collections
Saci::GCTuner.rss              # current process RSS in bytes (nil if /proc is unavailable)

Saci::GCTuner.stop             # stops the sampling fiber (last applied GC settings stay active)
```

To observe live RSS, GC heap sizes, and cache footprints in production, enable the opt-in diagnostics endpoint described in [Logging and metrics](logging-and-metrics.md#production-diagnostics).

## HTTP server and socket tuning

Saci runs on `Saci::HTTPServer`, a subclass of Crystal's `HTTP::Server` tuned for low latency and low per-connection memory.

### Server configuration (`config/server.yml`)

Generated applications load `config/server.yml` per environment through `Saci::Deploy::ServerConfig` in `config/server.cr`, with environment variable overrides:

```yaml
production:
  host: 0.0.0.0
  port: 3000
  threads: 4
  reuse_port: true
  keep_alive_timeout: 5
  request_timeout: 30
  shutdown_timeout: 15
```

| YAML key | Environment override | Default | Description |
|---|---|---|---|
| `host` | `HOST` | `"127.0.0.1"` | Bind address. |
| `port` | `PORT` | `3000` | TCP listen port. |
| `threads` | `SACI_THREADS` | `1` | Target execution-context worker count (takes effect only when compiled with `-Dexecution_context`). |
| `reuse_port` | `SACI_REUSE_PORT=1` | `false` | Passes `reuse_port: true` to `bind_tcp` in `listen_gracefully`, allowing multiple processes to share one port. |
| `keep_alive_timeout` | `SACI_KEEP_ALIVE_TIMEOUT` | `5s` | Recorded timeout metadata for reverse proxies and process managers. |
| `request_timeout` | `SACI_REQUEST_TIMEOUT` | `30s` | Recorded timeout metadata for reverse proxies and process managers. |
| `shutdown_timeout` | `SACI_SHUTDOWN_TIMEOUT` | `10s` | Drain window passed to `Saci::Deploy::GracefulShutdown` on `SIGTERM`/`SIGINT`. |
| `pid_file` | `SACI_PIDFILE` | `nil` | Optional PID file path. |

Crystal's stdlib `HTTP::Server` has no built-in worker cluster mode (one OS process owns one server) and does not expose idle or read timeout setters. Enforce client keep-alive and request timeouts at your reverse proxy (see [Deployment](deployment.md)), and scale horizontally by running multiple processes with `reuse_port: true` or behind a load balancer.

### Per-socket buffers and `TCP_NODELAY`

`Saci::HTTPServer` applies two optimizations to every accepted connection:

- **`TCP_NODELAY`**: Enabled automatically on every accepted `TCPSocket`. Because responses are already buffered in user space, disabling Nagle's algorithm avoids ~40ms delayed-ACK stalls on keep-alive responses that span multiple writes.
- **Right-sized I/O buffers**: Crystal's stdlib allocates two 32 KiB buffers per socket and a 4096-byte read buffer per `HTTP::WebSocket`. Saci shrinks these defaults to keep memory usage low under high concurrency:

```crystal
Saci.configure do |config|
  # Default: 4000 bytes (fits with its GC header inside a single 4 KiB page; nil restores stdlib 32 KiB)
  config.socket_buffer_size = 4000

  # Default: 2000 bytes (stdlib default is 4096; larger frames are still assembled across reads)
  config.websocket_buffer_size = 2000

  # Optional stdlib HTTP::Server request limits (nil uses Crystal's defaults)
  config.max_headers_size = 16_384
  config.max_request_line_size = 4_096
end
```

### WebSocket socket compaction

For upgraded WebSocket connections, `Saci::WebSocketHandler` writes the `101 Switching Protocols` response unbuffered (`sync = true`) so the HTTP response's output buffer is never allocated.

When using Cable channels, `Saci::Cable.compact_socket` goes further: once the connection upgrades, it releases the larger HTTP read/write buffers and shrinks the socket read buffer and WebSocket frame buffer to `Saci::Cable.socket_buffer_size` (default `512` bytes), switching socket writes to unbuffered mode because the Cable writer already sends complete frames. Configure the compacted size if your messages are consistently larger:

```crystal
Saci::Cable.socket_buffer_size = 1024
```

See [WebSockets](websockets.md) for Cable pool and connection tuning.

## Database pooling, caching, and queries

Most web application latency comes from database round trips and repeated rendering:

- **Connection pooling**: Tune `max_pool_size`, `initial_pool_size`, and `checkout_timeout` in `config/database.yml` to match your worker concurrency and database connection limits. Monitor open, idle, and in-flight connections through `db.pools` in diagnostics. See [Databases](databases.md).
- **Caching and compression**: Use `Saci::Cache` for data and fragment caching, `Saci::PageCache` for full-page caching, conditional GET (`fresh_when` / `stale?`) for ETag validation, and `config.compression` for response compression. See [Caching](caching.md).
- **Eliminating N+1 queries**: Enable `saci/n_plus_one` in development and test or enforce `strict_loading` on hot paths. See [N+1 detection](n-plus-one.md) and [Queries](queries.md).

## Allocation benchmarking

The repository includes an in-process allocation and throughput benchmark suite under `bench/*.cr` and a regression checker at `bin/bench-check` (`bench/check.cr`) backed by `bench/baseline.json`.

### Running benchmarks

Run an individual benchmark binary with `--release`:

```sh
crystal build --release bench/http.cr -o /tmp/http-bench
/tmp/http-bench
/tmp/http-bench --quick # fewer iterations (same as SACI_BENCH_QUICK=1)
```

Each benchmark prints one tab-separated line per scenario:

```text
GET static	bytes/op=2031.8	ops/s=142500.0
```

Run every `bench/*.cr` file (excluding `bench/check.cr`) and compare `bytes/op` against `bench/baseline.json`:

```sh
bin/bench-check                 # fail if any scenario grows more than 10%
bin/bench-check --quick         # fewer iterations (used in CI)
bin/bench-check --threshold 5   # allow at most 5% allocation growth
bin/bench-check --update        # rewrite bench/baseline.json from this run
```

| Option / Variable | Default | Description |
|---|---|---|
| `--quick` | off | Passes `--quick` to each benchmark binary for fewer iterations. |
| `--threshold PCT` | `10` | Maximum allowed `bytes/op` growth percentage (a scenario must also grow by at least `1.0` byte/op to fail). |
| `--update` | off | Rewrites `bench/baseline.json` with measured `bytes/op` values while preserving per-scenario `tolerance` entries. |
| `BENCH_THRESHOLD` | `10` | Environment default for `--threshold`. |
| `SACI_BENCH_WORK` | temp directory | Working directory for compiled benchmark binaries. |

`ops/s` is printed for reference and never fails the check. Scenarios present in output but missing from `bench/baseline.json` (status `new`) or missing from output (status `stale`) emit warnings without failing.

Because exact allocation counts depend on the Crystal version and target architecture, regenerate `bench/baseline.json` with `bin/bench-check --update` after compiler upgrades. If a scenario has noisy allocations, specify a per-scenario tolerance in `bench/baseline.json`:

```json
{
  "bench/example.cr": {
    "noisy scenario": { "bytes_per_op": 1200.0, "tolerance": 25.0 }
  }
}
```

### Writing a benchmark

Add a file at `bench/<name>.cr` that warms up the code path, runs `GC.collect`, measures `GC.stats.total_bytes` over `n` iterations, times throughput, and prints `<scenario>\tbytes/op=<float>\tops/s=<float>`:

```crystal
ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

def measure(name : String, &block : ->)
  warmup = 100
  n = QUICK ? 500 : 2000
  warmup.times { block.call }

  GC.collect
  before = GC.stats.total_bytes
  n.times { block.call }
  bytes_per_op = (GC.stats.total_bytes - before).to_f / n

  best_ops = 0.0
  3.times do
    started = Time.instant
    n.times { block.call }
    ops = n / (Time.instant - started).total_seconds
    best_ops = ops if ops > best_ops
  end

  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [name, bytes_per_op, best_ops]
end

measure("etag digest") do
  Saci.etag_digest("sample-response-body")
end
```

Run `bin/bench-check --update` to add the new scenarios to `bench/baseline.json`.
