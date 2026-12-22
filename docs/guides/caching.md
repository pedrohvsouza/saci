# Caching

Saci provides four layers of caching: a key-value store (`Saci::Cache`) for application data, fragment caching for rendered view sections, disk-backed page caching (`Saci::PageCache`), and HTTP conditional-GET helpers (`stale?`, `fresh_when`, `expires_in`). Use key-value and fragment caching to avoid repeating queries or template work, page caching to serve pre-rendered HTML files, and HTTP caching to let browsers and CDNs reuse responses with `304 Not Modified`.

All core caching APIs are included in `require "saci"`. If you reference `Saci::Cache::DbStore` or `Saci::Cache.use_database!` directly, also add `require "saci/cache_db"` so `saci check` recognizes the database cache dependency explicitly.

## Key-value caching (`Saci::Cache`)

`Saci::Cache` delegates to the active `Saci::Cache::Store` (also reachable as `Saci.cache` or `Saci::Cache.cache_store`). The default store is an in-process `MemoryStore`.

```crystal
# Read and write strings
Saci::Cache.write("greeting", "hello", expires_in: 5.minutes)
Saci::Cache.read("greeting")   # => "hello"
Saci::Cache.exist?("greeting") # => true
Saci::Cache.delete("greeting") # => true

# Compute on miss and store the result
html = Saci::Cache.fetch("stats:summary", expires_in: 10.minutes) do
  compute_stats_html
end
```

### Typed values

`read` and `fetch` are the `String` fast path: if a key holds a non-`String` value, `read` returns `nil` and `fetch` treats it as a miss.

To round-trip typed values (`Saci::Cache::Value`, which is `String | Int64 | Float64 | Bool | Time | Nil`), use `write` with `read_value` and `fetch_value`:

```crystal
Saci::Cache.write("visits", 42)               # Int normalized to Int64
Saci::Cache.write("ratio", 0.75)              # Float normalized to Float64
Saci::Cache.write("maintenance", false)
Saci::Cache.write("synced_at", Time.utc)
Saci::Cache.write("missing_user", nil)        # Cached nil (exist? is true)

Saci::Cache.read_value("visits")              # => 42_i64
Saci::Cache.exist?("missing_user")            # => true
Saci::Cache.fetch_value("missing_user") { "fallback" } # => nil (block does not run)
```

Stores encode values with an explicit type prefix (`S:`, `I:`, `F:`, `B:`, `T:`, `N:`) instead of a binary object serializer. Strings written by external clients without a recognized prefix decode as plain `String` values.

### Counters

Use `increment` and `decrement` to update integer counters:

```crystal
Saci::Cache.increment("page_views")          # => 1_i64
Saci::Cache.increment("page_views", by: 5)   # => 6_i64
Saci::Cache.decrement("page_views", by: 2)   # => 4_i64
```

- Missing or expired keys start at `0` before applying `by` (and have no expiry).
- Numeric `String` entries (such as `"5"`) keep their `String` shape when incremented so `read` continues to return a `String`.
- Non-numeric entries (such as `"abc"` or floats) raise `ArgumentError`.

### Multi-key operations

Read, write, fetch, or delete multiple keys in one call:

```crystal
Saci::Cache.write_multi({"a" => "1", "b" => 2}, expires_in: 5.minutes)

values = Saci::Cache.read_multi(["a", "b", "missing"])
# => {"a" => "1", "b" => 2_i64}

fetched = Saci::Cache.fetch_multi(["a", "c"], expires_in: 5.minutes) do |key|
  "computed-#{key}"
end

removed = Saci::Cache.delete_multi(["a", "b", "missing"]) # => 2_i64
```

Missing keys are omitted from the returned hash, while keys with a cached `nil` value remain present with value `nil`. `MemoryStore` runs `read_multi` under a single mutex lock, `RedisStore` uses one `MGET` command, and `DbStore` uses a single `SELECT ... IN (...)` or `DELETE ... IN (...)` statement.

### Namespaces and clearing

Set `namespace` to isolate keys within a shared store (keys are stored as `"<namespace>:<key>"`):

```crystal
Saci::Cache.namespace = "myapp_production"
Saci::Cache.write("banner", "open") # stored as "myapp_production:banner"
```

`namespace` lives on the store instance, so set it again if you replace `Saci::Cache.store`.

`Saci::Cache.clear` removes entries from the active store (`MemoryStore` clears its map, `DbStore` deletes all rows in the cache table across all namespaces, and `RedisStore` removes all keys matching its `prefix` using `SCAN` + batched `DEL` rather than `FLUSHDB`). `Saci::Cache.reset!` restores a fresh default `MemoryStore` with an empty namespace, which is useful between specs.

### Module-level methods

| Method | Signature / Default | Description |
| --- | --- | --- |
| `read` | `read(key : String) : String?` | Returns a cached `String`, or `nil` on miss or non-`String` value. |
| `read_value` | `read_value(key : String) : Value` | Returns any cached `Saci::Cache::Value`, or `nil` on miss. |
| `write` | `write(key, value, expires_in = nil) : Bool` | Stores a value with an optional `Time::Span` TTL. |
| `fetch` | `fetch(key, expires_in = nil, &block : -> String) : String` | Returns cached `String` or computes and stores it. |
| `fetch_value` | `fetch_value(key, expires_in = nil, &block : -> Value) : Value` | Returns cached `Value` (including `nil`) or computes and stores it. |
| `exist?` | `exist?(key : String) : Bool` | Returns `true` if the key exists and is not expired. |
| `delete` | `delete(key : String) : Bool` | Deletes a key; returns `true` if it existed. |
| `increment` | `increment(key : String, by = 1) : Int64` | Increments a numeric counter and returns the new value. |
| `decrement` | `decrement(key : String, by = 1) : Int64` | Decrements a numeric counter and returns the new value. |
| `read_multi` | `read_multi(keys) : Hash(String, Value)` | Reads multiple keys in one call. |
| `write_multi` | `write_multi(values, expires_in = nil) : Bool` | Writes a hash of key-value pairs with an optional TTL. |
| `fetch_multi` | `fetch_multi(keys, expires_in = nil, &block) : Hash(String, Value)` | Reads keys and computes misses through the block. |
| `delete_multi` | `delete_multi(keys) : Int64` | Deletes multiple keys and returns the number removed. |
| `clear` | `clear : Nil` | Removes all entries managed by the current store. |
| `reset!` | `reset! : Nil` | Replaces the active store with a clean `MemoryStore`. |

## Cache stores

Saci ships with three `Saci::Cache::Store` backends: `MemoryStore`, `RedisStore`, and `DbStore`.

### MemoryStore

`Saci::Cache::MemoryStore` is the default in-process store. It is mutex-guarded, uses LRU eviction when the entry count reaches `max_entries`, expires entries lazily on read, and sweeps entries expired longer than 1 hour every 256 writes or 60 seconds.

```crystal
Saci::Cache.store = Saci::Cache::MemoryStore.new(max_entries: 5_000)
# Or restore the default size (1000):
Saci::Cache.store = :memory
```

#### Stampede protection (`race_condition_ttl`)

`MemoryStore#fetch` and `MemoryStore#fetch_value` accept `race_condition_ttl : Time::Span?`:

```crystal
store = Saci::Cache::MemoryStore.new(max_entries: 2_000)
value = store.fetch("dashboard", expires_in: 1.minute, race_condition_ttl: 10.seconds) do
  render_dashboard
end
```

When an entry expired within `race_condition_ttl`, `MemoryStore` returns the stale value immediately and spawns one background fiber to refresh it while concurrent readers continue receiving the stale value. Once the grace window has passed, the next caller recomputes synchronously.

`race_condition_ttl:` is a method option on the store instance (`MemoryStore#fetch`, `MemoryStore#fetch_value`), not on `Saci::Cache.fetch`. `DbStore#fetch` / `DbStore#fetch_value` and `RedisStore#fetch_value` accept `race_condition_ttl:` for API parity, but ignore it because expired entries are not served from those backends.

### RedisStore

`Saci::Cache::RedisStore` shares cache entries across processes over Saci's built-in pure-socket RESP2 client (no external Redis library required):

```crystal
Saci::Cache.store = Saci::Cache::RedisStore.new(
  ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379"),
  prefix: "myapp:cache:"
)
```

| Option | Default | Description |
| --- | --- | --- |
| `url` | `ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379")` | Redis connection URL (`redis://` or `rediss://`). |
| `prefix` | `"saci:cache:"` | Key prefix prepended before `namespace` and key; `clear` scans and deletes only keys under this prefix. |

Operational behavior:

- **TTLs**: `expires_in` maps to Redis `SET ... EX <seconds>` (rounded down to integer seconds, minimum 1 second).
- **Connection errors**: `RedisStore` connects lazily and retries once immediately after a connection drop. If Redis remains unreachable, operations raise `Saci::Cache::RedisDown`.
- **Counters**: `RedisStore#increment` performs a read-modify-write guarded by an in-process mutex (not atomic across multiple processes). For cross-process atomic rate counters, use [Rate limiting](security.md#rate-limiting).

### DbStore

`Saci::Cache::DbStore` stores cache entries in a single database table (`saci_cache_entries` by default) on SQLite, PostgreSQL, or MySQL, so multi-process deployments can share a cache without running Redis.

```crystal
require "saci"
require "saci/cache_db"

# Option 1: use the primary Saci::Record connection
Saci::Cache.store = :db

# Option 2: configure the primary connection with limits
Saci::Cache.use_database!(Saci::Record.connection, max_entries: 100_000)

# Option 3: use a dedicated SQLite/PostgreSQL/MySQL cache database
Saci::Cache.use_database!(
  url: ENV.fetch("CACHE_DATABASE_URL", "sqlite3://./db/cache.db"),
  namespace: "myapp_production",
  max_entries: 100_000,
  max_bytes: 256_i64 * 1024 * 1024
)

# Option 4: use a named connection from Saci::Record.establish_connection
Saci::Cache.use_database!(database: "cache", namespace: "myapp_production")
```

You can also instantiate `Saci::Cache::DbStore.new` directly with a `DB::Database | DB::Connection`, `url:`, or `database:` and assign it to `Saci::Cache.store`.

#### DbStore options

| Option | Default | Description |
| --- | --- | --- |
| `table` | `"saci_cache_entries"` | Table name (must match `/\A[A-Za-z_][A-Za-z0-9_]*\z/`). |
| `namespace` | `""` | Prefix applied to all keys (`"namespace:key"`). |
| `adapter` | `nil` | Database adapter (`:sqlite`, `:postgres`, `:mysql`). Auto-detected from `url` or `Saci::Record`; set explicitly only for raw `DB.open` handles not registered with `Saci::Record`. |
| `max_entries` | `nil` | Maximum row count enforced by `trim` (`nil` = unlimited). |
| `max_bytes` | `nil` | Maximum total encoded value bytes enforced by `trim` (`nil` = unlimited). |
| `auto_schema` | `true` | Runs `ensure_schema!` during initialization to create the table and indexes if absent. |

#### Schema and migrations

`ensure_schema!` creates the table with `key VARCHAR(512) PRIMARY KEY`, `value TEXT NOT NULL`, `expires_at BIGINT`, `created_at BIGINT NOT NULL`, `updated_at BIGINT NOT NULL`, plus indexes on `expires_at` and `(updated_at, key)`. You can also call it explicitly in a migration or boot script:

```crystal
Saci::Cache::DbStore.ensure_schema!(Saci::Record.connection)
```

Keys (including `namespace:`) must not exceed `Saci::Cache::DbStore::MAX_KEY_BYTES` (512 bytes) on PostgreSQL and MySQL; hash long keys before caching.

#### DbStore-specific features

- **Atomic SQL counters**: `increment` and `decrement` run a single SQL `UPDATE` (with `RETURNING` on SQLite and PostgreSQL), so concurrent increments across processes do not lose updates.
- **Binary and JSON helpers**: `write_bytes` / `read_bytes` (or `write(key, bytes)`) base64-encode `Bytes` in the `value` column; `write_json` / `read_json` (or `write(key, json_any)`) serialize and parse `JSON::Any`.
- **Pattern deletion**: `delete_matched(pattern)` deletes keys matching `*` and `?` wildcards in one SQL statement (`GLOB` on SQLite, `LIKE ... ESCAPE` on PostgreSQL and MySQL) and returns the number of rows deleted.
- **Pruning and trimming**: Expired rows are ignored on reads and stay in the table until you call `store.prune_expired` (or its alias `store.prune`). Run it periodically from a [recurring job](jobs.md). When `max_entries` or `max_bytes` is set, writes trigger amortized `trim` calls that delete the oldest rows (`updated_at ASC`). You can also call `store.trim`, `store.count` (`store.size`), and `store.total_bytes` directly.
- **Closing dedicated connections**: A store opened with `url:` owns its `DB::Database` (and configures SQLite `WAL` mode and `busy_timeout=5000`); call `store.close` when discarding it. Stores backed by `Saci::Record` handles do not close the shared pool.

### Configuring with `config/cache.yml`

`saci new` generates a `config/cache.yml` file with per-environment sections and optional `<%= ENV["NAME"] %>` / `<%= ENV.fetch("NAME", "default") %>` placeholders:

```yaml
development:
  store: memory
  namespace: myapp_development

production:
  store: redis
  url: <%= ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379") %>
  namespace: myapp_production
```

Read it with `Saci.config_for(:cache)` in an initializer to configure `Saci::Cache`:

```crystal
cfg = Saci.config_for(:cache)

case cfg["store"]?.try(&.as_s?)
when "redis"
  url = cfg["url"]?.try(&.as_s?) || ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379")
  Saci::Cache.store = Saci::Cache::RedisStore.new(url)
when "db"
  if url = cfg["url"]?.try(&.as_s?)
    Saci::Cache.use_database!(url: url)
  else
    Saci::Cache.store = :db
  end
else
  Saci::Cache.store = :memory
end

if ns = cfg["namespace"]?.try(&.as_s?)
  Saci::Cache.namespace = ns
end
```

## Fragment caching in views

Controllers and ECR templates expose `cache`, `cache_if`, `cache_unless`, `cache?`, and `cache_key` (backed by `Saci::Views`).

```erb
<%= cache(cache_key(@post), expires_in: 10.minutes) do %>
  <%= render_partial("posts/post", post: @post) %>
<% end %>

<%= cache_if(current_user.nil?, "public/sidebar", expires_in: 5.minutes) do %>
  <%= render_partial("shared/sidebar") %>
<% end %>

<%= cache_unless(@post.draft?, [@post, :body], version: 2) do %>
  <%= render_partial("posts/body", post: @post) %>
<% end %>
```

Fragment caching is fail-open on Redis outages: if `Saci::Cache::RedisDown` is raised while reading or writing, `cache` renders the block and serves the HTML without storing it, and `cache?(key)` returns `false`.

### Cache keys and versioning

`cache` expands keys through `Saci::Views.expand_fragment_key` (and you can build them directly with `cache_key`):

| Input | Resulting key |
| --- | --- |
| `"sidebar"` or `:sidebar` | `"sidebar"` |
| `record` with `updated_at` | `"<table>/<id>-<updated_at.to_unix>"` |
| `record` without `updated_at` | `"<table>/<id>"` |
| `Array` of records | `"<table>/collection-<count>-<max_updated_at.to_unix>"` (or `"<table>/collection-<count>"` without `updated_at`) |
| Empty `Array` | `"collection/empty"` |
| Mixed `Array`, e.g. `["v1", post]` | `"v1/posts/5-1700000000"` |
| Any key with `version: 2` | `"<key>:v2"` |

Bumping `version:` invalidates cached fragments across a deploy without issuing manual deletes.

### Russian-doll (nested) fragments

You can nest `cache` calls inside one another:

```erb
<%= cache("page/#{cache_key(@post)}") do %>
  <article>
    <h1><%= h(@post.title) %></h1>
    <%= cache(cache_key(@comments)) do %>
      <%= render_partial("comments/comment", collection: @comments) %>
    <% end %>
  </article>
<% end %>
```

When the outer key misses, an inner cache hit is still reused. Deleting an inner key alone does not expire an already-cached outer fragment; include the inner key (or a parent record touched via `touch: true`) in the outer key, bump `version:`, or delete the outer key explicitly.

## Page caching (`Saci::PageCache`)

`Saci::PageCache` writes rendered response bodies to disk under `Saci::PageCache.root` (default `"tmp/page_cache"`). It is suited for public pages rendered on demand or pre-warmed by a background job.

```crystal
# Write, read, and check existence
Saci::PageCache.write("/stories", rendered_html)
Saci::PageCache.read("/stories")   # => String?
Saci::PageCache.exists?("/stories") # => true

# Write-through helper
body = Saci::PageCache.fetch("/stories/top") do
  render_top_stories
end

# Expire a single page or an entire URL prefix
Saci::PageCache.expire("/stories")      # => true (prunes empty parent directories)
Saci::PageCache.expire_dir("/stories")  # => Int32 count removed (/stories and /stories/*)
Saci::PageCache.clear!                  # empties root while keeping the directory
```

Path mapping rules:

- Extensionless paths gain `.html` (`/stories/top` -> `tmp/page_cache/stories/top.html`).
- Root and trailing-slash paths map to `index.html` (`/` -> `tmp/page_cache/index.html`, `/stories/` -> `tmp/page_cache/stories/index.html`).
- Paths with extensions keep them (`/feed.xml` -> `tmp/page_cache/feed.xml`).
- Query strings and fragments are stripped before mapping.
- Any path segment equal to `..` raises `ArgumentError`.

Configure the storage directory with `Saci::PageCache.root = "public/cache"` and restore the default with `Saci::PageCache.reset!`. Inspect the resolved path with `Saci::PageCache.file_for(path)`.

## HTTP caching

Controllers provide conditional-GET and `Cache-Control` helpers so browsers and shared caches can skip re-downloading unchanged responses.

### Conditional GET (`stale?` and `fresh_when`)

`stale?` sets `ETag` and/or `Last-Modified` on the response. If the request's `If-None-Match` or `If-Modified-Since` header matches, `stale?` replies with `304 Not Modified` and returns `false`; otherwise it returns `true` so your action renders normally:

```crystal
class PostsController < ApplicationController
  def show
    @post = Post.find(params["id"])
    return unless stale?(@post)

    expires_in 60.seconds, public: true
    render_template :show
  end

  def feed
    latest = Post.maximum(:updated_at)
    return unless stale?(etag: "feed:#{latest}", last_modified: latest)

    render xml: build_feed
  end
end
```

`fresh_when` performs the same check without returning a boolean. Guard subsequent rendering with `performed?`:

```crystal
def show
  @post = Post.find(params["id"])
  fresh_when(@post)
  render json: @post unless performed?
end
```

When passed a `Saci::Record::Base`, `stale?` and `fresh_when` derive the ETag input from `"<table>/<id>-<updated_at.to_unix>"` (or `"<table>/<id>"` when `updated_at` is absent) and set `Last-Modified` from `updated_at`.

### Weak and strong ETags

By default, `stale?` and `fresh_when` emit weak ETags (`W/"<16-char FNV-1a hex>"`). Pass `strong: true` to emit a SHA-256 strong ETag (`"<64-char SHA-256 hex>"`), which CDNs and byte-range requests expect:

```crystal
return unless stale?(@post, strong: true)
return unless stale?(etag: "report:#{id}:#{version}", strong: true)
```

For `GET` and `HEAD` conditional checks, `If-None-Match` is compared weakly (both `W/"..."` and `"..."` match, as does `*`).

Format ETag header values directly in a controller with `weak_etag(fragment)` and `strong_etag(fragment)`, or compute the raw hex digests with `Saci.etag_digest(fragment, strong: false)` and `Saci.strong_etag_digest(fragment)`.

### `Cache-Control` (`expires_in`)

Set `Cache-Control: max-age=<seconds>, private|public` with `expires_in`:

```crystal
expires_in 5.minutes               # Cache-Control: max-age=300, private
expires_in 1.hour, public: true    # Cache-Control: max-age=3600, public
```

Use `public: true` only for responses that contain no user-specific data or CSRF tokens.

### Interaction with CSP nonces

Per-request Content Security Policy nonces change on every response. When a cached page receives a `304 Not Modified`, the browser applies the new `Content-Security-Policy` header (with a new nonce) to the previously cached HTML body (which still contains the old nonce), blocking inline scripts and styles. On routes that use `stale?` or `fresh_when`, serve scripts and stylesheets from external `'self'` files instead of nonced inline tags. See [Security](security.md#content-security-policy-and-nonces).
