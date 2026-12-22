# Fetching remote data

`Saci::Fetch` is the built-in HTTP client for ingesting external datasets, calling remote APIs, and mirroring files. It handles retries with exponential backoff, timeouts, redirects, conditional requests, resumable file downloads, pagination, per-host pacing, and SHA-256 verification of every response body. `Saci::Fetch` is part of the core framework and is available as soon as you `require "saci"`.

## Making requests

Use the module-level helpers for one-off calls, or create a `Saci::Fetch::Client` instance to reuse configuration across multiple requests.

### GET and HEAD requests

`Saci::Fetch.get` fetches a resource into memory and returns a `Saci::Fetch::Result`. `Saci::Fetch.head` retrieves response metadata without downloading the body.

```crystal
require "saci"

result = Saci::Fetch.get("https://example.org/data.json")
result.status     # => 200
result.body       # => "{...}"
result.sha256     # => "9f86d0..."
result.bytes      # => 1834_i64
result.fetched_at # => 2026-12-09 10:00:00.0 UTC

head = Saci::Fetch.head("https://example.org/archive.zip")
head.status         # => 200
head.etag           # => "\"v1\""
head.last_modified  # => "Wed, 09 Dec 2026 10:00:00 GMT"
head.content_length # => 734003200_i64 (nil if omitted by the server)
head.url            # => final URL after redirects
```

### Other HTTP methods, bodies, and cookies

Use `Saci::Fetch.request` (or `client.request`) for `POST`, `PUT`, `PATCH`, `DELETE`, or any other HTTP method. The `method` argument accepts a `String` or `Symbol`.

- Pass `form:` with a `Hash(String, String)`, `NamedTuple`, `URI::Params`, `String`, or `IO` to send a URL-encoded body. `Saci::Fetch` automatically sets `Content-Type: application/x-www-form-urlencoded` unless you provide a `Content-Type` header.
- Pass `body:` (`HTTP::Client::BodyType`, such as `String`, `Bytes`, or `IO`) for JSON or raw payloads. You cannot pass both `form:` and `body:` in the same call (`ArgumentError` is raised).
- Pass an `HTTP::Cookies` jar as `cookies:` to store `Set-Cookie` headers from responses and send matching cookies back on subsequent same-origin requests.

```crystal
jar = HTTP::Cookies.new

Saci::Fetch.request("GET", "https://example.org/login", cookies: jar)

exported = Saci::Fetch.request(:post, "https://example.org/export",
  form: {"year" => "2026", "format" => "csv"},
  cookies: jar,
)

payload = {name: "Ada", active: true}.to_json
updated = Saci::Fetch.request("PUT", "https://api.example.org/records/42",
  body: payload,
  headers: HTTP::Headers{
    "Content-Type"  => "application/json",
    "Authorization" => "Bearer #{ENV["API_TOKEN"]}",
  },
)
```

For Basic authentication, encode the credentials in the `Authorization` header with `Base64.strict_encode("#{user}:#{password}")`.

### Query parameters and headers

Append query parameters to the URL string or build them with `URI` and `URI::Params`. Custom headers can be passed per call via the `headers` argument, or configured as defaults on a `Saci::Fetch::Client`. Per-call headers override matching default client headers.

```crystal
headers = HTTP::Headers{
  "Accept"        => "application/json",
  "Authorization" => "Bearer #{ENV["API_TOKEN"]}",
}

result = Saci::Fetch.get("https://api.example.org/items?status=open", headers)
```

Every client sets `User-Agent` to `"Saci::Fetch/#{Saci::VERSION}"` unless you supply a `user_agent:` option or a `User-Agent` header in `headers:`.

## The Result object

Every call to `get`, `head`, `download`, and `request` returns a `Saci::Fetch::Result`.

| Method | Return type | Description |
| --- | --- | --- |
| `url` | `String` | Final request URL after following redirects. |
| `method` | `String` | Final HTTP method used (changes to `"GET"` after a 303 redirect, or a 301/302 redirect on `POST`). |
| `status` | `Int32` | HTTP status code returned by the server (200 for resumed downloads that completed after a 206). |
| `headers` | `HTTP::Headers` | Response headers. |
| `body` | `String?` | Response body for in-memory requests; `nil` for `HEAD`, file downloads, and uncached `304` responses. |
| `path` | `String?` | Destination file path for downloads; `nil` for in-memory requests or when a `304` left a missing target untouched. |
| `sha256` | `String?` | Lowercase hex SHA-256 digest of the response body or downloaded file; `nil` on `HEAD` and error responses. |
| `bytes` | `Int64` | Number of bytes received or served from cache. |
| `fetched_at` | `Time` | UTC timestamp when the response was received (or cached). |
| `attempts` | `Int32` | Total number of attempts made (`0` when served directly from a fresh or offline cache). |
| `redirects` | `Array(String)` | Sequence of redirect target URLs followed. |
| `etag` | `String?` | `ETag` response header, or the cached/requested validator on `304`. |
| `last_modified` | `String?` | `Last-Modified` response header, or the cached/requested validator on `304`. |
| `content_length` | `Int64?` | Parsed `Content-Length` header value, or file/cached byte size when known. |
| `success?` | `Bool` | `true` for 2xx responses and `304 Not Modified`. |
| `not_modified?` | `Bool` | `true` when the server answered `304 Not Modified`. |
| `resumed?` | `Bool` | `true` when a download continued an existing `.part` file via `206 Partial Content`. |

When parsing JSON from a `Result`, call `JSON.parse(result.body.not_nil!)` or `MyStruct.from_json(result.body.not_nil!)`.

## Client configuration

`Saci::Fetch::Client.new` holds reusable settings across requests, including timeouts, retries, default headers, cookies, caching, TLS context, and per-host pacing. Module-level methods (`Saci::Fetch.get`, `head`, `download`, `request`, `get_paginated`) accept the same keyword options and construct a client for that call, or reuse a shared default client when no options are passed.

```crystal
client = Saci::Fetch::Client.new(
  retries: 4,
  connect_timeout: 5.seconds,
  read_timeout: 30.seconds,
  headers: HTTP::Headers{"Accept" => "application/json"},
  min_interval: 200.milliseconds,
)

a = client.get("https://api.example.org/dataset/a")
b = client.get("https://api.example.org/dataset/b")
```

| Option | Default | Description |
| --- | --- | --- |
| `retries` | `3` | Maximum number of retry attempts after the initial try (`0` disables retries). |
| `base_delay` | `500.milliseconds` | Initial delay for exponential backoff. |
| `max_delay` | `30.seconds` | Upper cap for computed exponential backoff delays. |
| `max_retry_after` | `5.minutes` | Upper cap for server-supplied `Retry-After` delays. |
| `connect_timeout` | `10.seconds` | TCP connection timeout per attempt. |
| `read_timeout` | `60.seconds` | Socket read timeout per attempt. |
| `max_redirects` | `5` | Maximum number of redirects to follow before raising `Saci::Fetch::TooManyRedirects`. |
| `max_bytes` | `nil` | Maximum allowed response size in bytes (`Int?`). Raises `Saci::Fetch::TooLarge` if exceeded. |
| `headers` | `nil` | Default `HTTP::Headers` sent on every request. |
| `user_agent` | `"Saci::Fetch/#{Saci::VERSION}"` | Default `User-Agent` header when not already present in `headers`. |
| `cache` | `nil` | `Saci::Fetch::Cache` implementation (`MemoryCache`, `FileCache`, or custom subclass). |
| `raise_on_error` | `true` | Raise `Saci::Fetch::HTTPError` on non-2xx/304 responses; set `false` to return the `Result` instead. |
| `allow_file_urls` | `false` | Allow `file://` URLs in `get`, `head`, and `download`. |
| `tls` | `nil` | Custom `HTTP::Client::TLSContext` (such as `OpenSSL::SSL::Context::Client`) for HTTPS requests. |
| `ca_file` | `nil` | Path to a PEM file with trusted CA or intermediate certificates for HTTPS verification. |
| `cookies` | `nil` | Shared `HTTP::Cookies` jar attached to requests on the client. |
| `min_interval` | `nil` | Minimum `Time::Span` between consecutive requests to the same scheme/host/port. |
| `throttle` | `nil` | Alias for `min_interval` (used if `min_interval` is `nil`). |
| `offline` | `false` | Serve `GET` and `HEAD` exclusively from `cache`; raise `Saci::Fetch::Error` on a miss or non-GET/HEAD method. |

`Saci::Fetch::Client` opens a fresh socket per HTTP request (with a 4 KiB socket buffer) and closes it when the response completes. Per-call `headers`, `tls:`, `ca_file:`, and `cookies:` arguments on `client.get`, `client.head`, and `client.request` override the client defaults for that call.

## Streaming and resumable downloads

Use `Saci::Fetch.download` (or `client.get(url, to: path)`) to stream a response directly to disk without holding the body in memory.

```crystal
result = Saci::Fetch.download(
  "https://example.org/dataset.zip",
  to: "data/raw/dataset.zip",
  max_bytes: 2_000_000_000,
)

result.path    # => "data/raw/dataset.zip"
result.bytes   # => 734003200_i64
result.sha256  # => "..."
result.resumed? # => false
```

Downloads work as follows:

1. Response bytes stream in 8 KiB chunks into `<to>.part`, updating the SHA-256 digest as bytes arrive. Compression is disabled on the HTTP client for file downloads so `Content-Length` and byte offsets match the file on disk.
2. When the server provides a strong `ETag` (not starting with `W/`) or a `Last-Modified` header, the validator is stored alongside the partial file in `<to>.part.validator`.
3. Once complete, `<to>.part` is atomically renamed to `<to>` and `<to>.part.validator` is removed.
4. If the connection drops mid-transfer, the next retry—or a subsequent `download` call to the same `to:` path—sends `Range: bytes=<offset>-` and `If-Range: <validator>`. If the server answers `206 Partial Content`, `Saci::Fetch` hashes the existing `<to>.part`, appends the remaining bytes, and sets `result.resumed?` to `true`. If the server answers `200 OK` (because the resource changed) or `416 Range Not Satisfiable`, the partial file is discarded and the download restarts from byte 0.

### Size limits

Setting `max_bytes:` protects both in-memory fetches and downloads from oversized responses. `Saci::Fetch` checks `Content-Length` before reading and also counts streamed bytes (catching chunked responses with no `Content-Length`). If the limit is exceeded, `Saci::Fetch::TooLarge` is raised and any `<to>.part` and `<to>.part.validator` files are deleted.

## Caching, conditional GET, and offline mode

`Saci::Fetch` supports HTTP revalidation and local response caching through `Saci::Fetch::Cache` implementations.

### Built-in caches

- `Saci::Fetch::MemoryCache.new`: thread-safe in-memory cache storing `Saci::Fetch::Entry` values per URL. Entries are always revalidated with `If-None-Match` / `If-Modified-Since`.
- `Saci::Fetch::FileCache.new(dir, ttl: nil, offline: false)`: stores one JSON file per URL (keyed by SHA-256 of the URL) under `dir`. For in-memory fetches, the response body is saved inside the JSON file; for downloads, the file path and digest are recorded.

```crystal
cache = Saci::Fetch::FileCache.new("tmp/fetch", ttl: 1.day)

# First call fetches from the network and writes the cache entry.
first = Saci::Fetch.get("https://example.org/data.json", cache: cache)

# Within the 1-day TTL, the cached copy is returned without a network request.
second = Saci::Fetch.get("https://example.org/data.json", cache: cache)
second.attempts # => 0

# After the TTL expires, If-None-Match / If-Modified-Since is sent.
# On 304 Not Modified, the cached body is returned and not_modified? is true.
```

You can also subclass `Saci::Fetch::Cache` and implement `read(url)`, `write(url, entry)`, and `delete(url)` (plus optional `fresh?(entry)` and `offline?`) to store entries in a database or Redis. See [Caching](caching.md) for application-level caching.

### Explicit validators

If you track `ETag` or `Last-Modified` values in your own database table instead of a `Fetch::Cache`, pass them directly on each call:

```crystal
result = Saci::Fetch.download(
  source.url,
  to: "data/raw/#{source.slug}.csv",
  etag: source.etag,
  last_modified: source.last_modified,
)

if result.not_modified?
  # Existing file (if present) was kept untouched; a missing target is not created.
end
```

Explicit validators are sent even when the `to:` destination file does not exist yet. If the server answers `304` and the file already exists, `result.path` points to it and `result.sha256` is computed from the file on disk. If the file does not exist, `result.path` is `nil` and no file is created.

### Offline mode

Pass `offline: true` to `Saci::Fetch::FileCache.new` or `Saci::Fetch::Client.new` to serve cached responses without opening any network connections:

```crystal
cache = Saci::Fetch::FileCache.new("tmp/fetch", ttl: 1.day, offline: true)
result = Saci::Fetch.get("https://example.org/data.json", cache: cache)
```

In offline mode, `GET` and `HEAD` return the cached entry regardless of TTL and raise `Saci::Fetch::Error` on a cache miss. Other HTTP methods raise `Saci::Fetch::Error`.

## Paginated APIs

`Saci::Fetch.get_paginated` (and `client.get_paginated`) iterates through paginated JSON endpoints and yields each response as a `Saci::Fetch::Page` (a subclass of `Saci::Fetch::Result`).

```crystal
Saci::Fetch.get_paginated(
  "https://api.example.org/records",
  {"year" => "2026"},
  limit: 1000,
  delay: 1.second,
) do |page|
  page.items.each do |row|
    import_row(row)
  end
end

# Or collect all pages into an Array(Saci::Fetch::Page):
pages = Saci::Fetch.get_paginated("https://api.example.org/records", limit: 500)
```

Pagination behavior:

- The initial request merges `params` (`Hash`, `NamedTuple`, or `URI::Params`) with `limit` (default `1000`) and `offset=0`.
- `Page` exposes `parsed` (`JSON::Any?`), `json` (`JSON::Any`), `[]` / `[]?`, `as_h` / `as_h?`, `items` (`Array(JSON::Any)` from `"items"`), `has_more?` (`"hasMore"` or `"has_more"`), and `next_link` (`"next"` as a string or object with `"url"`/`"href"`).
- Fetching stops when the response is not valid JSON, when `"items"` is an empty array, when `has_more?` is `false`, or when neither `next_link` nor `has_more? == true` is present.
- When `next_link` is present, it is resolved relative to `result.url`; otherwise, when `has_more? == true`, `offset` advances by `limit`.
- `delay:` (default `Time::Span.zero`) pauses between pages using the client's `sleeper`.
- Each page request inherits the client's retry, timeout, redirect, and throttling settings.

## Retries, timeouts, and per-host pacing

### Retries and backoff

`Saci::Fetch` automatically retries:

- Network and TLS errors (`IO::Error`, `IO::TimeoutError`, `OpenSSL::Error`)
- Truncated response bodies (when the connection closes before `Content-Length` bytes arrive on an uncompressed response)
- HTTP `429 Too Many Requests` and `5xx` server errors

Other `4xx` responses (such as `400`, `401`, `403`, `404`) are not retried.

Before retry attempt `n` (1-based), the delay is:

1. The server's `Retry-After` header (either integer seconds or an HTTP date, clamped to `0..max_retry_after`) if present.
2. Otherwise, `client.backoff(n)`: `min(base_delay * 2^(n - 1), max_delay)` multiplied by a random jitter factor in `[0.5, 1.0)`.

### Per-host pacing

To avoid overwhelming an upstream server, set `min_interval:` (or its alias `throttle:`) on `Saci::Fetch::Client`:

```crystal
client = Saci::Fetch::Client.new(min_interval: 250.milliseconds)
```

Requests to the same `scheme://host:port` are serialized through a per-host mutex so at least `min_interval` elapses between consecutive requests, including retry attempts. Requests to different hosts proceed independently.

## Redirects and security

`Saci::Fetch` follows `301`, `302`, `303`, `307`, and `308` redirects when a `Location` header is present, up to `max_redirects` (default `5`).

- On `303`, or on `301`/`302` after a `POST`, the redirected request switches to `GET` and drops the request body and `Content-Type`.
- `Authorization` and `Cookie` headers are stripped whenever a redirect crosses to a different origin (scheme, host, or port), and cookies from cross-origin responses are not written to the cookie jar.
- Redirects to non-HTTP(S) schemes (such as `file://`) are rejected with `Saci::Fetch::Error`.

## TLS configuration

By default, HTTPS requests use Crystal's system OpenSSL verification. For servers that use a private CA or omit an intermediate certificate from their TLS chain, pass `ca_file:` with a PEM certificate path:

```crystal
result = Saci::Fetch.get(
  "https://partner.example.org/feed.json",
  ca_file: "config/certs/partner-intermediate.pem",
)
```

`ca_file:` builds an `OpenSSL::SSL::Context::Client`, sets `ca_certificates = ca_file`, and enables `OpenSSL::SSL::X509VerifyFlags::PARTIAL_CHAIN` so a trusted intermediate certificate validates without requiring the root certificate in the same bundle.

For full control—such as mutual TLS with client certificates or custom verification flags—pass an `OpenSSL::SSL::Context::Client` via `tls:`:

```crystal
context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = "config/certs/ca.pem"
context.certificate_chain = "config/certs/client.pem"
context.private_key = "config/certs/client.key"

client = Saci::Fetch::Client.new(tls: context)
result = client.get("https://mtls.example.org/export")
```

## Reading local `file://` URLs

`Saci::Fetch.get`, `Saci::Fetch.head`, and `Saci::Fetch.download` can read local files through `file://` URLs (with an empty host or `localhost`) when you explicitly opt in with `allow_file_urls: true`:

```crystal
local = Saci::Fetch.get("file:///srv/mirror/data.json", allow_file_urls: true)
copy = Saci::Fetch.download("file:///srv/mirror/census.csv",
  to: "data/raw/census.csv",
  allow_file_urls: true,
)
```

`file://` downloads copy through `<to>.part`, compute `sha256`, enforce `max_bytes:`, and atomically rename into place. Because `allow_file_urls` defaults to `false`, user-supplied URLs cannot read local files unless you enable it explicitly.

## Error handling

All exceptions inherit from `Saci::Fetch::Error`:

| Exception | When raised | Useful attributes |
| --- | --- | --- |
| `Saci::Fetch::Error` | Base class; also raised for unsupported URL schemes, disallowed `file://` URLs, missing local files, invalid URIs, offline cache misses, and non-JSON `Page#json`. | `message`, `cause` |
| `Saci::Fetch::HTTPError` | Non-2xx/304 HTTP status after retries (when `raise_on_error: true`). | `status`, `result` |
| `Saci::Fetch::NetworkError` | Network, timeout, TLS, or truncated-body error persisted across all attempts. | `cause` (last `IO::Error` or `OpenSSL::Error`) |
| `Saci::Fetch::TooLarge` | Response `Content-Length` or streamed byte count exceeded `max_bytes`. | `message` |
| `Saci::Fetch::TooManyRedirects` | Redirect count exceeded `max_redirects`. | `message` |

For error responses, `Saci::Fetch` reads up to 64 KiB of the error body into `result.body`. To inspect non-2xx responses without raising, set `raise_on_error: false`:

```crystal
result = Saci::Fetch.get("https://api.example.org/items/999", raise_on_error: false)
unless result.success?
  Log.warn { "Upstream returned #{result.status}: #{result.body}" }
end
```

## Testing remote requests

To keep specs fast and deterministic without real sleeps or external network calls:

1. **Replace `client.sleeper`**: `Saci::Fetch::Client#sleeper` is a `Proc(Time::Span, Nil)` invoked for retry backoff, `Retry-After`, `min_interval`, and `get_paginated` delays. Record spans instead of sleeping:

```crystal
sleeps = [] of Time::Span
client = Saci::Fetch::Client.new(retries: 2, base_delay: 100.milliseconds)
client.sleeper = ->(span : Time::Span) { sleeps << span; nil }
```

2. **Bind a local `HTTP::Server` on port `0`**: point your client at `http://127.0.0.1:<port>` to exercise retries, redirects, cookies, headers, and streaming end to end.

```crystal
server = HTTP::Server.new do |ctx|
  ctx.response.content_type = "application/json"
  ctx.response.print %({"ok":true})
end
address = server.bind_tcp("127.0.0.1", 0)
spawn { server.listen }

begin
  result = client.get("http://127.0.0.1:#{address.port}/status")
  result.status.should eq(200)
ensure
  server.close rescue nil
end
```

3. **Use offline caches or `file://` fixtures**: seed a `Saci::Fetch::FileCache` directory and pass `offline: true` to replay recorded responses with zero sockets, or point ingestion code at `file://` fixture paths with `allow_file_urls: true`.

See [Testing](testing.md) for general spec patterns and [Background jobs](jobs.md) for running scheduled or long-running downloads outside web requests.
