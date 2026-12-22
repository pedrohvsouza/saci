# Background jobs

`Saci::Job` runs asynchronous work outside the HTTP request cycle, with support for in-process adapters, durable database and Redis queues, retries, uniqueness guards, concurrency limits, resumable multi-step jobs, batches, and a web dashboard. `Saci::Recurring` adds cron and interval scheduling backed by memory or a shared database store.

Both subsystems are opt-in and are not loaded by `require "saci"`:

```crystal
require "saci"
require "saci/job"       # background jobs, DB/Redis adapters, batches, dashboard
require "saci/recurring" # recurring cron/interval scheduler (also requires saci/job)
```

If you reference `Saci::Job` or `Saci::Recurring` without these requires, Saci raises a compile-time error pointing to the missing `require` line.

## Defining jobs

Subclass `Saci::Job::Base` (or `ApplicationJob` in a generated app) and implement `perform(payload : JSON::Any) : Nil`:

```crystal
class WelcomeJob < Saci::Job::Base
  queue_as :mailers
  queue_with_priority 10
  retry_on IO::Error, attempts: 3, wait: :exponential
  discard_on Saci::Record::RecordNotFound

  def perform(payload : JSON::Any) : Nil
    email = payload["email"].as_s
    UserMailer.welcome(email).deliver_now
  end
end
```

Every subclass registers itself by class name at definition time (`Saci::Job.register`) so durable adapters can resolve persisted job names without runtime constant lookup.

To generate a job and its spec, run `saci g job Welcome` (see [the CLI reference](../reference/cli.md)).

### Enqueueing and running jobs

```crystal
# Enqueue using the job's default queue and priority
WelcomeJob.perform_later({email: "a@b.c"})

# Override delay, run time, queue, or priority per call
WelcomeJob.set(wait: 5.minutes, queue: :low, priority: 1).perform_later({email: "a@b.c"})
WelcomeJob.set(wait_until: 1.hour.from_now).perform_later({email: "a@b.c"})
WelcomeJob.wait_until(1.hour.from_now).perform_later({email: "a@b.c"})

# Run immediately in the current fiber (bypasses queue adapter, uniqueness, and concurrency limits)
WelcomeJob.perform_now({email: "a@b.c"})

# Bulk enqueue for one job class or mixed classes
WelcomeJob.perform_all_later([{email: "a@b.c"}, {email: "d@e.f"}])
Saci::Job.enqueue_all([
  Saci::Job::EnqueueRequest.new(WelcomeJob, {email: "a@b.c"}, queue: "mailers"),
])
```

When both `wait:` and `wait_until:` are supplied, `wait_until:` takes precedence.

### Queues and prefixes

Jobs default to the `"default"` queue and priority `0`. Higher numeric priority runs first in the `:db` and `:redis` adapters.

Set a global queue prefix to isolate queues across apps sharing a database or Redis instance:

```crystal
Saci::Job.queue_name_prefix = "billing_" # queue_as :mailers => "billing_mailers"
```

### Job arguments and GlobalID

Job arguments cross a JSON boundary on every adapter, including in-process ones. `Saci::Job.encode` accepts JSON primitives (`String`, `Symbol`, `Int`, `Float64`, `Number`, `Bool`, `Nil`), `Time` (RFC 3339), `Bytes`, `Array`, `Tuple`, `Hash`, `NamedTuple`, `JSON::Any`, and saved `Saci::Record::Base` instances. Any other object raises `ArgumentError` at enqueue time.

Saved model instances serialize as GlobalID references (`{"_saci_record" => "User", "id" => 42}`). Resolve them inside `perform` with `Saci::Job::GlobalID.load` (raises `Saci::Record::RecordNotFound` if the row was deleted), `load?` (returns `nil` when missing or not a record reference), or `load_all`:

```crystal
class NotifyJob < Saci::Job::Base
  discard_on Saci::Record::RecordNotFound

  def perform(payload : JSON::Any) : Nil
    user = Saci::Job::GlobalID.load(payload["user"]).as(User)
    Notifier.call(user)
  end
end

NotifyJob.perform_later({user: user})
```

Unsaved records (with a `nil` primary key) raise `ArgumentError` when enqueued.

Job execution is at-least-once on durable adapters, so write `perform` methods to be idempotent.

### Transaction-safe enqueueing

When enqueueing a durable `:db` or `:redis` job from inside a `Saci::Record.transaction`, enable deferred enqueueing so workers never claim a job before the transaction commits:

```crystal
Saci::Job.enqueue_after_transaction_commit = true
```

## Queue adapters

Select the active adapter with `Saci::Job.queue_adapter =`:

| Adapter | Persistence | Behavior |
|---|---|---|
| `:async` (default) | In-memory | Spawns a Crystal fiber per job (sleeps for `wait`/`wait_until`). Lost on process restart. |
| `:inline` (`:immediate`) | None | Executes synchronously inside `perform_later`. |
| `:test` | In-memory | Records enqueues in `Saci::Job.enqueued_jobs` without executing. Clear with `Saci::Job.clear_enqueued!`. |
| `:db` | SQL database | Persists rows in `saci_jobs` and dead letters in `saci_dead_jobs`. Claims via `FOR UPDATE SKIP LOCKED` on PostgreSQL/MySQL and conditional `UPDATE` on SQLite. |
| `:redis` | Redis | Persists jobs in Redis hashes and sorted sets using atomic Lua scripts over Saci's built-in RESP2 TCP client (no shard dependency). |

Switch adapters temporarily in specs or scripts with `Saci::Job.with_adapter(:inline) { ... }`. Register a custom adapter with `Saci::Job.register_adapter(:custom) { |job_class, payload_json, wait, queue, priority, wait_until, batch_id| ... }`.

Generated apps include `config/queue.yml` as documentation for per-environment settings; configure the adapter in an initializer (for example, by reading `Saci.config_for(:queue)`).

### Database adapter (`Saci::Job::Db`)

Configure and initialize the database adapter:

```crystal
Saci::Job.queue_adapter = :db
Saci::Job::Db.configure(
  concurrency: 5,
  lock_timeout: 10.minutes,
  queues: ["default", "mailers"],
  enqueue_after_transaction_commit: true,
)
Saci::Job::Db.ensure_schema! # idempotent; also runs on first use
```

| Option (`Saci::Job::Db.configure`) | Default | Description |
|---|---|---|
| `db` | `Saci::Record.connection` (primary DB) | Explicit `DB::Database` handle for queue tables. |
| `concurrency` | `5` | Maximum concurrent job fibers claimed by this worker process. |
| `lock_timeout` | `10.minutes` | Age after which a locked job from a crashed worker becomes claimable again. |
| `worker_id` | Random 16-char hex string | Identifier stored in `locked_by` and `saci_job_processes`. |
| `queues` | `nil` (all queues) | Restricts `work_once`, `drain`, and `start_worker` to these queue names. |
| `enqueue_after_transaction_commit` | `false` | Defers enqueues made inside `Saci::Record.transaction` until commit. |

`Saci::Job::Db` creates three tables: `saci_jobs`, `saci_dead_jobs`, and `saci_job_processes` (worker heartbeats inspected with `Saci::Job::Db.processes` and pruned with `Saci::Job::Db.prune_processes!`).

### Redis adapter (`Saci::Job::Redis`)

Configure the Redis adapter:

```crystal
Saci::Job::Redis.configure(
  url: ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379"),
  prefix: "saci:jobs",
  concurrency: 5,
  lock_timeout: 10.minutes,
  queues: ["default", "mailers"],
)
Saci::Job.queue_adapter = :redis
```

| Option (`Saci::Job::Redis.configure`) | Default | Description |
|---|---|---|
| `url` | `ENV["REDIS_URL"]?` or `"redis://127.0.0.1:6379"` | Redis TCP URL (`redis://[:password@]host:port/db`). |
| `prefix` | `"saci:jobs"` | Key prefix (`<prefix>:seq`, `queues`, `job:<id>`, `ready:<q>`, `scheduled:<q>`, `running:<q>`, `dead`, `unique:<sha256>`). |
| `concurrency` | `5` | Maximum concurrent job fibers claimed by `work_once`. |
| `lock_timeout` | `10.minutes` | Lease duration before a running job is returned to `ready`. Also bounds `while_executing` lock TTL. |
| `worker_id` | Random 16-char hex string | Worker identifier recorded on claimed job hashes. |
| `queues` | `nil` (all queues) | Restricts `work_once`, `drain`, and `claim_one` to these queues. |

Priorities in `Job::Redis` are clamped to `-1000..1000`.

## Running workers

Saci does not ship a separate `saci worker` CLI command. Instead, you run workers either inside the web server process or from a dedicated Crystal entrypoint binary.

### In-process worker for `:db`

Start the polling worker with `Saci::Job::Db.start_worker`:

```crystal
if Saci::Job.queue_adapter == :db && ENV[Saci::Application::ROUTES_DUMP_ENV]? != "1"
  Saci::Job::Db.start_worker(poll_interval: 1.second)
end
```

Generated apps place this call in `src/<app>.cr`. `start_worker` is never started automatically by assigning `queue_adapter = :db`, so migrations, consoles, and specs do not consume jobs unexpectedly. It registers a `Saci.on_shutdown` hook so `Application#listen_gracefully` stops claiming new jobs, waits up to `shutdown_timeout` for running jobs to finish, and removes the worker's supervision row.

| Option (`Saci::Job::Db.start_worker`) | Default | Description |
|---|---|---|
| `poll_interval` | `1.second` | Delay between database polls when idle (in-process enqueues and finished jobs wake it immediately). |
| `queues` | `Saci::Job::Db.queues` (`nil`) | Queue allowlist for this worker. |
| `db` | `Saci::Job::Db.target_db` | Database handle to poll. |
| `heartbeat_interval` | `60.seconds` | Interval between `saci_job_processes` heartbeat updates. |
| `shutdown_timeout` | `30.seconds` | Maximum wait for in-flight jobs during graceful shutdown (`Saci::Job::Db.stop_worker`). |
| `prune_after` | `5.minutes` | Removes stale worker rows older than this on startup. |

### Dedicated worker loops and scripts

For a separate worker binary (for `:db` or `:redis`), or inside scripts and specs, use `work_once` (non-blocking, spawns fibers up to `concurrency`) or `drain` (runs all due jobs inline until empty):

```crystal
# Redis worker loop in a dedicated binary (e.g. src/worker.cr)
loop do
  claimed = Saci::Job::Redis.work_once
  sleep 1.second if claimed == 0
end
```

```crystal
# Drain all due jobs synchronously (useful in specs or one-off tasks)
Saci::Job::Db.drain
Saci::Job::Db.drain(queue: "mailers")
Saci::Job::Redis.drain
```

## Retries, discards, and dead letters

Configure per-exception policies on any job class:

```crystal
class SyncJob < Saci::Job::Base
  retry_on IO::Error, attempts: 4, wait: :exponential # sleeps 1s, 2s, 4s (capped at 1 hour)
  retry_on TimeoutError, attempts: 3, wait: 5.seconds
  discard_on Saci::Record::RecordNotFound
  rescue_from ApiRateLimitError, with: :handle_rate_limit

  def handle_rate_limit(ex : Exception) : Nil
    # Custom recovery; prevents failure and dead-lettering
  end

  def perform(payload : JSON::Any) : Nil
    # ...
  end
end
```

- `retry_on` retries up to `attempts` total tries (default `3`). `wait:` accepts `nil` (immediate), `:exponential` (`min(2 ** (attempt - 1), 3600).seconds`), or a `Time::Span`.
- `discard_on` drops the job without retrying and reports the error to `Saci::Job.on_error`.
- `rescue_from` runs an instance handler method if neither `retry_on` nor `discard_on` matched (checked in reverse declaration order).
- On durable adapters (`:db` and `:redis`), an unhandled exception after retries are exhausted moves the job to the dead-letter store and calls `Saci::Job.on_error`:

```crystal
Saci::Job.on_error do |job_name, ex|
  Saci::Log.error(exception: ex) { "Job #{job_name} failed" }
end
```

Inspect and manage dead jobs programmatically on `:db` or `:redis`:

```crystal
Saci::Job::Db.dead_count
Saci::Job::Db.dead_jobs(limit: 50)
Saci::Job::Db.retry_dead(dead_id)
Saci::Job::Db.drop_dead(dead_id)
Saci::Job::Db.prune_dead(older_than: 30.days)

# Equivalent methods exist on Saci::Job::Redis:
# dead_count, dead_jobs, retry_dead, drop_dead, prune_dead
```

## Uniqueness and concurrency limits

### Unique jobs (deduplication)

Prevent duplicate jobs with `unique`:

```crystal
class SyncAccountJob < Saci::Job::Base
  unique :until_executed
  # unique :until_executing, key: "account-sync"
  # unique :while_executing

  def perform(payload : JSON::Any) : Nil
    # ...
  end
end
```

| Mode | Lock lifetime |
|---|---|
| `:until_executed` (default) | Held from enqueue until execution completes (including retries). Duplicate enqueues are dropped. |
| `:until_executing` | Held from enqueue until execution begins; a new copy can be queued while the first runs. |
| `:while_executing` | Multiple copies can be enqueued, but only one copy executes at a time. On `:db` and `:redis`, waiting copies stay queued until the active copy finishes; on in-memory adapters, overlapping executions skip. |

By default the uniqueness key is `"#{ClassName}:#{payload_json}"`. Pass a static `key:` to `unique`, or override `self.__saci_unique_key(payload_json : String) : String` for dynamic keys.

### Concurrency limits

Cap concurrent executions of a job class (or across classes sharing a `key:`) with `limits_concurrency`:

```crystal
class RebuildCacheJob < Saci::Job::Base
  limits_concurrency to: 1, key: "rebuild-cache"

  def perform(payload : JSON::Any) : Nil
    # ...
  end
end
```

Executions that arrive while all `to:` slots are full are skipped (process-local guard). `perform_now` bypasses `limits_concurrency`.

## Resumable jobs (continuations)

Break long jobs into checkpointed steps with `continuable` and `step`:

```crystal
class ImportJob < Saci::Job::Base
  continuable
  step :download
  step :parse
  step :persist

  def download : Nil
    url = arguments["url"].as_s
    # ...
  end

  def parse : Nil
    # ...
  end

  def persist : Nil
    # ...
  end
end
```

Each step is a zero-argument instance method that reads the parsed payload via `arguments`. On `:db` and `:redis`, each completed step name is saved to the job's checkpoint immediately after the step returns, so retries or crash recoveries skip already-completed steps. On in-memory adapters (`:inline`, `:async`, `:test`), checkpoints are not persisted across runs.

## Batches

Group related jobs and run a callback when every member finishes (either succeeded or failed) with `Saci::Job::Batch`:

```crystal
# Fixed total: batch closes immediately and fires when 3 jobs complete
batch = Saci::Job::Batch.new("import-42", total: 3) do |b|
  ImportReportJob.perform_later({batch: b.id, completed: b.completed, failed: b.failed})
end
3.times { |i| batch.enqueue(ImportRowJob, {row: i}) }

# Dynamic total: omit total: and call close after the last enqueue
dynamic = Saci::Job::Batch.new do |b|
  puts "Finished #{b.completed}/#{b.total} (failed: #{b.failed})"
end
rows.each { |row| dynamic.enqueue(ImportRowJob, {row: row}) }
dynamic.close
```

`Saci::Job::Batch` tracks completion in memory within the process that created the batch. It works with `:inline`, `:async`, and same-process `:db`/`:redis` workers; if the process restarts before completion, the callback is not replayed.

## Callbacks, middleware, and instrumentation

### Job callbacks

`Saci::Job::Base` supports `before_enqueue`, `after_enqueue`, `around_enqueue`, `before_perform`, `after_perform`, and `around_perform`. `before_*` callbacks run in declaration order, `after_*` callbacks run in reverse declaration order, and `around_*` callbacks nest outermost-first. Raising `Saci::Job::Abort` in `before_enqueue` cancels the enqueue silently.

```crystal
class AuditedJob < Saci::Job::Base
  before_enqueue :validate_payload
  around_perform :measure

  def validate_payload : Nil
    raise Saci::Job::Abort.new("missing id") unless arguments["id"]?
  end

  def measure(&block : -> Nil) : Nil
    started = Time.instant
    block.call
    puts "#{self.class.name} took #{Time.instant - started}"
  end

  def perform(payload : JSON::Any) : Nil
    # ...
  end
end
```

### Middleware

Register global middleware wrapping both enqueue and perform (outermost around job callbacks) on `Saci::Job.middleware`:

```crystal
class TimingMiddleware < Saci::Job::Middleware
  def call(job : Saci::Job::Base, &block : -> Nil) : Nil
    started = Time.instant
    yield
  ensure
    puts "#{job.class.name}: #{Time.instant - started}"
  end
end

Saci::Job.middleware.use(TimingMiddleware.new)

# Or register a named proc/block:
Saci::Job.middleware.add("request_context") do |job, nxt|
  nxt.call
end
```

A middleware that omits `yield` / `nxt.call` suppresses the enqueue or perform. Remove entries with `Saci::Job.middleware.remove(name)` or `clear!`.

### Instrumentation and metrics

`require "saci/job"` automatically loads `job_instrumentation.cr` and `job_metrics.cr`:

- Publishes `enqueue.saci` (`job`, `queue`) and `perform.saci` (`job`, `queue`, `attempt`) events via `Saci::Notifications` (see [Logging and metrics](logging-and-metrics.md)).
- Adds `pending` and `dead` `:db` queue counts to `Saci::Metrics.db_info`.

## Recurring scheduled tasks

`require "saci/recurring"` adds `Saci::Recurring` for interval and cron schedules. Keep recurring blocks fast by enqueueing a background job inside the block so slow work does not delay the scheduler loop:

```crystal
require "saci"
require "saci/recurring"

Saci::Recurring.every(5.minutes, "expire-tokens") do
  ExpireTokensJob.perform_later({})
end

Saci::Recurring.cron("*/5 * * * *", "refresh-stats") do
  RefreshStatsJob.perform_later({})
end

Saci::Recurring.daily("03:00 America/Sao_Paulo", "etl:census") do
  CensusImportJob.perform_later({})
end

Saci::Recurring.monthly("02:00", "billing:close", day: :last, time_zone: "America/Sao_Paulo") do
  BillingCloseJob.perform_later({})
end

Saci::Recurring.start(tick: 30.seconds)
```

### Schedule helpers and time zones

- `every(span, name) { ... }`: fixed cadence; first run is one interval after registration.
- `cron(expr, name, time_zone: nil) { ... }`: standard 5-field cron (`minute hour dom month dow`) with `*`, `*/n`, ranges, lists, and 3-letter month/weekday names (`JAN`–`DEC`, `SUN`–`SAT`, Sunday `0` or `7`). `L`, `W`, `#`, `?`, seconds, and year fields raise `ArgumentError`.
- `daily(at, name, time_zone: nil) { ... }`: shorthand for daily cron (`"03:00"` or `"03:00 America/Sao_Paulo"`).
- `monthly(at, name, day: 1, time_zone: nil) { ... }`: runs on day `1..28` or `:last` (the last day of each month).
- `maintain_partitions(table, every: :month, ahead: 3, cron: "0 0 * * *", time_zone: nil, name: nil, db: nil)`: schedules `Saci::Record.create_time_partitions` for range-partitioned tables.

Time zones can be set per entry via `time_zone:`, as a sixth field in the cron expression (`"0 3 * * * America/Sao_Paulo"`), or globally via `Saci::Recurring.time_zone = "America/Sao_Paulo"` (defaults to UTC). Across DST transitions, a skipped wall-clock time shifts forward by the DST offset, and a repeated time runs once (unless the hour field is `*`).

Missed ticks collapse into a single catch-up run, and each task is single-flight (a new tick skips if the task is already running).

### Database store and multi-replica locking

By default `Saci::Recurring` uses the `:memory` store (single process, keeping the last `200` runs in memory). For multi-replica deployments and restart durability, switch to `:db`:

```crystal
Saci::Recurring.configure(
  store: :db,
  lock_timeout: 1.hour,
  run_retention: 30.days,
  time_zone: "UTC",
)
Saci::Recurring.start
```

| Option (`Saci::Recurring.configure`) | Default | Description |
|---|---|---|
| `store` | `:memory` | `:memory` (single process) or `:db` (SQLite, PostgreSQL, MySQL). |
| `db` | Primary `Saci::Record` DB | Database handle for `saci_recurring_tasks` and `saci_recurring_runs`. |
| `lock_timeout` | `1.hour` | Age after which a running lock from a crashed replica is reclaimed (marking its prior run `"abandoned"`). |
| `run_retention` | `30.days` | Prunes finished runs older than this once per hour (`nil` disables pruning). |
| `time_zone` | `UTC` | Default IANA time zone or `Time::Location` for cron entries. |

With `store: :db`, every replica can call `Saci::Recurring.start`. Each due slot is claimed with a single conditional `UPDATE`, so only one replica fires it, and restarts neither repeat finished slots nor skip slots that came due during downtime.

Inspect execution history from code:

```crystal
Saci::Recurring.runs("etl:census", limit: 20)
Saci::Recurring.last_run("etl:census").try(&.status) # "succeeded", "failed", "running", or "abandoned"
Saci::Recurring.tasks
Saci::Recurring.prune_runs(older_than: 90.days)
```

For manual/spec driving without the background loop, call `Saci::Recurring.run_due(now)`.

## Built-in Jobs and Recurring dashboard

`Saci::Job::DashboardController` displays pending counts (overall, by queue, and by class), oldest pending age, dead-letter jobs with retry and drop actions, and—when `require "saci/recurring"` is loaded—all recurring tasks and their run log.

Mount the routes on your router:

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/saci/jobs", Saci::Job::DashboardController, :index
  r.get "/saci/jobs/dead", Saci::Job::DashboardController, :dead
  r.post "/saci/jobs/dead/:id/retry", Saci::Job::DashboardController, :retry_dead
  r.post "/saci/jobs/dead/:id/drop", Saci::Job::DashboardController, :drop_dead
  r.get "/saci/jobs/recurring", Saci::Job::DashboardController, :recurring
end
```

The dashboard works with `:db` and `:redis` adapters (other adapters show an empty state rather than failing; the recurring section works with any adapter).

### Enabling and protecting in production

By default, `Saci::Job::Dashboard.enabled` is `Saci.env != "production"`—every dashboard route returns `404` in production.

`DashboardController` has no built-in authentication. Before enabling it outside development, subclass it and enforce authentication with a `before_action` (see [Authentication](authentication.md)):

```crystal
Saci::Job::Dashboard.enabled = true

class Admin::JobsDashboardController < Saci::Job::DashboardController
  before_action :require_admin!

  private def require_admin! : Nil
    unless current_user.try(&.admin?)
      render text: "Forbidden", status: :forbidden
    end
  end
end
```

Then mount `Admin::JobsDashboardController` on the same five routes above.
