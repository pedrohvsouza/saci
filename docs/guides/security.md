# Security

Saci includes built-in defenses for web and API applications: stateless CSRF protection, secure response headers with per-request CSP nonces, `Permissions-Policy`, CORS, host authorization, trusted-proxy IP resolution, HTTPS/HSTS enforcement, signed and encrypted cookies, pluggable session stores, fixed-window rate limiting, HMAC JWTs, and AES-256-GCM / HMAC-SHA256 primitives.

All security modules are included in `require "saci"`. When referencing `Saci::Throttle::DbStore` directly, also add `require "saci/throttle_db"` so `saci check` tracks the database throttle backend explicitly. For password hashing, user sessions, 2FA, and authorization policies, see [Authentication and authorization](authentication.md).

## CSRF protection

Saci uses a stateless double-submit-cookie pattern (`Saci::CSRF`). It is enabled in `ApplicationController` with `protect_from_forgery`, which generated apps include:

```crystal
class ApplicationController < Saci::Controller
  protect_from_forgery
end
```

How it works:

- Safe methods (`GET`, `HEAD`, `OPTIONS`, `TRACE`) pass without a token.
- State-changing requests (`POST`, `PUT`, `PATCH`, `DELETE`) must send a token matching the `saci_csrf` cookie via the `authenticity_token` form parameter or the `X-CSRF-Token` header.
- Verification failures raise `Saci::InvalidAuthenticityToken` (rendered as `422 Unprocessable Entity`).
- The `saci_csrf` cookie is issued lazily—only when a page calls `form_authenticity_token`, renders a form helper, or calls `csrf_meta_tags`. Plain `GET` pages without forms emit no `Set-Cookie` header and stay cacheable.
- The cookie is always `HttpOnly` with `SameSite=Lax`, and adds `Secure` on HTTPS requests (including `X-Forwarded-Proto: https`) or when `Saci.force_ssl` or `Saci.config.assume_ssl` is enabled.

### Token helpers and meta tags

In layouts and templates:

```erb
<head>
  <%= csrf_meta_tags %>
</head>

<form method="post" action="/posts">
  <input type="hidden" name="<%= request_forgery_protection_token %>" value="<%= masked_authenticity_token %>">
</form>
```

`csrf_meta_tags` emits `<meta name="csrf-param" content="authenticity_token">` and `<meta name="csrf-token" content="...">`.

Available controller helpers:

- `form_authenticity_token` — returns the global cookie token (creating and setting `saci_csrf` if absent; cached per fiber for the current request so multiple forms on one page share the same cookie).
- `masked_authenticity_token` — returns a one-time-pad masked token (mitigates BREACH compression leaks).
- `per_form_authenticity_token(action)` — returns a masked token bound to an action identifier such as `"posts#create"`.
- `form_authenticity_token(form_options: {"action" => "posts#create"})` (or NamedTuple `{action: "posts#create"}`) — returns a masked per-form token when `"action"` / `"action_name"` is given, or a masked global token otherwise.
- `request_forgery_protection_token` — returns `"authenticity_token"`.

`Saci::CSRF.verified?(request, params)` accepts raw global tokens, masked global tokens, and masked per-form tokens, comparing them in constant time. To enforce that a token is bound to a specific action, call `Saci::CSRF.verified_for?(request, params, "posts#create")`. Set `Saci::CSRF.per_form_csrf_tokens = true` if your form helpers check that setting to emit per-form tokens by default.

### Skipping CSRF for APIs and webhooks

Skip the verification filter in controllers authenticated by bearer tokens, HMAC signatures, or other stateless credentials:

```crystal
class Api::BaseController < ApplicationController
  skip_before_action :verify_authenticity_token
end

class WebhooksController < ApplicationController
  skip_before_action :verify_authenticity_token, only: [:stripe]
end
```

You can also scope `protect_from_forgery` directly with `only:` or `except:`.

`Saci::CSRF.allow_forgery_protection = false` turns verification off everywhere. Generated apps set it in `config/environments/test.cr` so request specs can post without a token; leave it on in every other environment.

## Secure headers

`Saci::SecureHeaders.apply!` attaches default security headers to every controller response before action filters run. Headers already set on `response.headers` are not overwritten.

| Header | Default | Description |
| --- | --- | --- |
| `X-Frame-Options` | `"SAMEORIGIN"` | Blocks cross-origin framing. |
| `X-Content-Type-Options` | `"nosniff"` | Prevents MIME-type sniffing. |
| `X-Download-Options` | `"noopen"` | Prevents direct opening of downloads in legacy IE. |
| `X-Permitted-Cross-Domain-Policies` | `"none"` | Blocks cross-domain policy files. |
| `Referrer-Policy` | `"strict-origin-when-cross-origin"` | Strips path and query on cross-origin referrers. |
| `Cross-Origin-Opener-Policy` | `"same-origin"` | Isolates the browsing context group. |
| `Cross-Origin-Resource-Policy` | `"same-site"` | Restricts cross-site resource loading. |
| `Content-Security-Policy` | `"default-src 'self'"` | Restricts scripts, styles, images, and connections to `'self'`. |

Customize headers globally in an initializer:

```crystal
Saci::SecureHeaders.configure do |headers|
  headers["Content-Security-Policy"] = "default-src 'self'; script-src 'self' 'nonce'; img-src 'self' data:"
  headers.delete("X-Frame-Options")
end

# Or replace the full map:
Saci::SecureHeaders.default_headers = {
  "X-Content-Type-Options"  => "nosniff",
  "Content-Security-Policy" => "default-src 'self'",
}
```

Call `Saci::SecureHeaders.reset!` in specs to restore all defaults (headers, HSTS, and Permissions-Policy).

### HSTS

`Strict-Transport-Security` is emitted when `Saci.force_ssl` is `true`, or when explicitly forced with `Saci::SecureHeaders.hsts = true`.

| Setting | Default | Description |
| --- | --- | --- |
| `SecureHeaders.hsts` | `nil` | `nil` follows `Saci.force_ssl`; `true` or `false` overrides it. |
| `SecureHeaders.hsts_max_age` | `31_536_000` (1 year) | Max-age in seconds (must be positive). |
| `SecureHeaders.hsts_include_subdomains=` | `true` | Appends `; includeSubDomains`. |
| `SecureHeaders.hsts_preload=` | `false` | Appends `; preload`. |

`Saci::SecureHeaders.regexp_timeout=` is accepted for configuration parity, but Crystal's stdlib `Regexp` does not support execution timeouts (`SecureHeaders.regexp_timeout_enforced?` is always `false`). Avoid passing untrusted regex patterns to `Regex.new` and bound input lengths instead.

## Content Security Policy and nonces

### Per-request nonces

Include the `'nonce'` placeholder (or `{{nonce}}`) in any CSP directive to have Saci generate a fresh 16-byte URL-safe base64 nonce per response:

```crystal
# config/initializers/content_security_policy.cr
Saci::SecureHeaders.configure do |headers|
  headers["Content-Security-Policy"] =
    "default-src 'self'; script-src 'self' 'nonce'; style-src 'self' 'nonce'; object-src 'none'"
end
```

`'nonce'` is replaced with `'nonce-<value>'`, and `{{nonce}}` is replaced with `<value>`. Policies without either placeholder generate no nonce.

In layouts and views, use `csp_meta_tag` and `csp_nonce` (alias for `content_security_policy_nonce`):

```erb
<head>
  <%= csp_meta_tag %>
</head>
<script nonce="<%= csp_nonce %>">
  window.appReady = true;
</script>
```

Saci's own script tag helpers (such as `importmap_tags`) automatically read the active policy nonce via `SecureHeaders.policy_nonce(response)` when the response CSP references it. In development, when the Vite dev server is active and `Saci::Vite.csp_auto` is enabled, Saci automatically adds the Vite HTTP and WebSocket origins to `script-src`, `style-src`, and `connect-src`.

### Controller and action overrides

Override or remove CSP per controller or per action:

```crystal
class EmbedsController < ApplicationController
  skip_csp only: [:widget]
end

class LegacyController < ApplicationController
  csp false
end

class StrictController < ApplicationController
  csp "default-src 'none'; script-src 'self' 'nonce'"
end
```

For dynamic per-request policies inside a `before_action` or action:

```crystal
content_security_policy("default-src 'self'; script-src 'self' 'nonce'")

# Or using a directive hash:
content_security_policy({
  "default-src" => "'self'",
  "script-src"  => "'self' 'nonce'",
  "img-src"     => "'self' https://cdn.example.com",
})
```

### Development CSP warnings

In development (`Saci.development?`), Saci scans HTML responses against their `Content-Security-Policy` header and logs each violation once per `METHOD /path`—covering unnonced inline `<style>` / `<script>`, `style="..."` attributes, inline `on*` event handlers, and cross-origin stylesheets, scripts, images, and Google Fonts.

Toggle warnings explicitly with `Saci::SecureHeaders.csp_warnings = true` or `false` (`nil` restores the development-only default). You can also run the checker directly in tests with `Saci::SecureHeaders.csp_violations(policy, html, host)`.

### CSP nonces and HTTP caching

A nonce changes on every response. When a page uses `stale?` or `fresh_when` and returns `304 Not Modified`, the browser applies the new `Content-Security-Policy` header (with the new nonce) to the cached HTML body (with the old nonce), causing inline nonced scripts and styles to fail. On endpoints cached with ETags, serve scripts and stylesheets from `'self'` files instead of nonced inline tags. See [Caching](caching.md#interaction-with-csp-nonces).

## Permissions-Policy

Configure a global `Permissions-Policy` header via `Saci::SecureHeaders.permissions_policy`. An empty policy (the default) emits no header:

```crystal
Saci::SecureHeaders.permissions_policy(
  camera: [] of String,
  microphone: [] of String,
  geolocation: ["self"],
  payment: ["self", "https://checkout.example.com"]
)
# Emits: camera=(), microphone=(), geolocation=(self), payment=(self "https://checkout.example.com")
```

Override specific features for a single response in a controller (other features retain the global allowlist):

```crystal
def map
  permissions_policy({"geolocation" => ["self"]})
  render_template :map
end
```

`Saci::PermissionsPolicy.serialize(hash)` and `Saci::PermissionsPolicy.merge(base, override)` are also available directly.

## CORS

Configure `Middleware::CORS` through `Saci.configure`. CORS is disabled while `allowed_origins` is empty.

```crystal
Saci.configure do |config|
  config.cors do |cors|
    cors.allowed_origins = ["https://app.example.com", "https://*.example.org"]
    cors.allowed_methods = ["GET", "POST", "PATCH", "DELETE"]
    cors.allowed_headers = ["Content-Type", "Authorization"]
    cors.exposed_headers = ["X-Request-Id"]
    cors.credentials = true
    cors.max_age = 600
  end
end
```

| Option | Default | Description |
| --- | --- | --- |
| `allowed_origins` | `[] of String` | Case-insensitive origin list. `"*"` matches all origins; `"https://*.example.com"` matches subdomains (wildcard matches anything except `/`). Include ports when non-default. |
| `allowed_methods` | `["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]` | Allowed HTTP methods (or `["*"]`). |
| `allowed_headers` | `["*"]` | Allowed request headers. |
| `exposed_headers` | `[] of String` | Response headers exposed to browser JavaScript via `Access-Control-Expose-Headers`. |
| `credentials` | `false` | Emits `Access-Control-Allow-Credentials: true` and echoes the exact request `Origin` rather than `"*"`. |
| `max_age` | `nil` | Optional `Access-Control-Max-Age` preflight cache duration in seconds. |

Behavior:

- Allowed preflight requests (`OPTIONS` with `Access-Control-Request-Method`) return `204 No Content`.
- Disallowed preflight origins, methods, or headers return `403`.
- Non-preflight requests from disallowed origins continue without CORS headers and include `Vary: Origin`.

## Trusted proxies, host authorization, SSL, and body limits

Configure these built-in middleware components in `Saci.configure` (see [Configuration](../reference/configuration.md) for the full list):

```crystal
Saci.configure do |config|
  config.trusted_proxies = Saci::Middleware::RemoteIp::PRIVATE_NETWORKS + ["173.245.48.0/20"]
  config.hosts = ["example.com", "*.example.com"]
  config.force_ssl = true
  config.max_request_body = 10_i64 * 1024 * 1024 # 10 MiB
end
```

### Trusted proxies (`Middleware::RemoteIp`)

`config.trusted_proxies` defaults to `[] of String` (generated apps opt into `Saci::Middleware::RemoteIp::PRIVATE_NETWORKS` in `config/initializers/trusted_proxies.cr`).

`RemoteIp` consults `X-Forwarded-For` only when the direct socket peer matches `config.trusted_proxies`. It walks the header right-to-left, skips trusted hops, and assigns the first untrusted address to `context.remote_address`. If any hop is malformed or the peer is not trusted, `context.remote_address` remains the socket peer address, preventing `X-Forwarded-For` spoofing.

### Host authorization (`Middleware::HostAuthorization`)

When `config.hosts` is non-empty and `config.host_authorization` is `true` (default), requests whose `Host` header does not match an allowlist entry receive `403`.

- Entries support exact hosts, optional ports, `"*"` (any host), `"*.example.com"` (subdomains), IP/CIDR blocks (such as `"10.0.0.0/8"`), and `"localhost"` (which also allows loopback IPv4/IPv6 and `*.localhost`).
- Requests without a `Host` header (HTTP/1.0) are allowed.

### SSL and HTTPS enforcement (`Middleware::SSL` and `Router`)

- `config.force_ssl = true` (same as `Saci.force_ssl = true`) redirects non-HTTPS, non-local requests to `https://` with `301` unless excluded by `config.ssl_options.redirect_exclude` or `config.healthcheck_path`.
- `config.assume_ssl = true` treats incoming requests as HTTPS behind a TLS-terminating proxy that does not forward `X-Forwarded-Proto`.

`config.ssl_options` settings:

| Option | Default | Description |
| --- | --- | --- |
| `hsts` | `true` | Emit `Strict-Transport-Security` on HTTPS responses when `force_ssl` or `assume_ssl` is enabled. |
| `hsts_max_age` | `31_536_000` | HSTS max-age in seconds. |
| `hsts_include_subdomains` | `true` | Include `includeSubDomains`. |
| `hsts_preload` | `false` | Include `preload`. |
| `secure_cookies` | `true` | Hint for app code constructing cookie options. |
| `redirect_exclude` | `[] of String` | Paths (or a `Proc(HTTP::Request, Bool)`) excluded from `force_ssl` redirects. |

### Request body limits (`Middleware::RequestBodyLimit`)

Setting `config.max_request_body` (bytes; `nil` by default) rejects requests whose `Content-Length` or streamed body exceeds the cap with `413 Request Entity Too Large` and `Connection: close`.

## Cookies and sessions

### Cookie jars

Controllers expose `cookies` (`Saci::CookieJar`):

```crystal
# Plain cookie
cookies[:theme] = "dark"
cookies.write(:theme, "dark", expires: Time.utc + 30.days, secure: true, httponly: true, samesite: :strict)

# HMAC-signed cookie (readable by client, tamper-evident)
cookies.signed[:user_id] = user.id.to_s
cookies.signed(purpose: "remember")[:token] = token

# AES-256-GCM encrypted cookie (opaque to client, tamper-evident)
cookies.encrypted[:api_key] = secret_value
cookies.encrypted(purpose: "onboarding")[:step] = "2"

# 20-year plain cookie
cookies.permanent[:ref] = "partner"

cookies.delete(:theme)
```

`cookies.write` options:

| Option | Default | Description |
| --- | --- | --- |
| `expires` | `nil` | `Time?` expiration (`nil` = session cookie). |
| `path` | `"/"` | Cookie path. |
| `domain` | `nil` | Cookie domain. |
| `secure` | `false` | Emit `Secure` flag. |
| `httponly` | `true` | Emit `HttpOnly` flag. |
| `samesite` | `nil` | `:lax`, `:strict`, or `:none`; `nil` falls back to `Saci::Cookies.same_site_protection` (default `:lax`). |

Passing `purpose:` to `cookies.signed` or `cookies.encrypted` binds the signature or derived 32-byte encryption key to that purpose, so a cookie written for one purpose cannot be read under another. Tampered, expired, or undecryptable cookies read as `nil`.

Values exceeding `Saci::Cookies.max_value_bytes` (default `4096`) raise `Saci::CookieOverflow`.

### JSON-only serialization and key rotation

Since Saci 0.14, `:json` is the only cookie serializer (`Saci::Cookies.serializer` defaults to `:json`). The legacy `:hybrid` serializer was removed and `:marshal` is unsupported; assigning either raises `ArgumentError`. Legacy raw (non-JSON) signed or encrypted cookies read as `nil`.

To rotate `SECRET_KEY_BASE` without immediately logging out users or invalidating signed/encrypted cookies, register previous secrets in `Saci::Cookies.rotations`:

```crystal
Saci::Cookies.rotations = [ENV["PREVIOUS_SECRET_KEY_BASE"]]
```

Signed and encrypted jars verify against the current `SECRET_KEY_BASE` first, then each secret in `rotations`. When an older secret succeeds, the jar transparently rewrites the cookie with the current secret on read.

Global cookie settings on `Saci::Cookies` (also mirrored on `Saci::SecureHeaders`):

| Setting | Default | Description |
| --- | --- | --- |
| `Cookies.serializer` | `:json` | Cookie serializer (`:json` only). |
| `Cookies.same_site_protection` | `:lax` | Default `SameSite` attribute (`:lax`, `:strict`, `:none`, or `nil`). |
| `Cookies.rotations` | `[] of String` | Previous `SECRET_KEY_BASE` values accepted during rotation. |
| `Cookies.max_value_bytes` | `4096` | Maximum cookie value size in bytes before raising `CookieOverflow`. |

### Session security and stores

Sessions are stored under `_saci_session` and persisted lazily only when mutated.

- **Encrypted cookie sessions**: `Saci::Session.encrypt = true` switches the default `CookieStore` from HMAC-signed JSON to AES-256-GCM encrypted JSON (keyed under purpose `"session"`). Enabling it invalidates previously signed sessions without downgrade fallback, so enable it before production launch.
- **Session fixation defense**: `session.clear`, `reset_session`, and `Saci::Auth#login` all rotate the session ID and delete the previous server-side record. In custom login flows, call `session.rotate_id` (alias `session.regenerate_id`).

Four `Saci::SessionStore` backends are built in:

| Store | Constructor highlights | Behavior |
| --- | --- | --- |
| `SessionStore::CookieStore` | Default | Stores signed (or encrypted) JSON directly in `_saci_session` (4096-byte limit). |
| `SessionStore::MemoryStore` | `max_entries: 100_000` | Stores only a signed session ID in the cookie; keeps data in process memory with lazy expiry and `Session.gc`. |
| `SessionStore::CacheStore` | `cache: nil, namespace: "session"` | Stores data in `Saci::Cache` (or a given store); expiry is handled by cache TTL. |
| `SessionStore::DatabaseStore` | `connection: nil, table: "saci_sessions", adapter: nil, url: nil` | Stores data in `saci_sessions` on SQLite, PostgreSQL, or MySQL; call `Session.gc` periodically to prune expired rows. |

All stores share these cookie/expiry options (also configurable via `Saci::Session.expire_after=`, `.secure=`, `.httponly=`, `.same_site=`, `.path=`, `.domain=`):

| Option | Default | Description |
| --- | --- | --- |
| `expire_after` | `nil` | Optional `Time::Span` TTL for both server-side expiration and browser cookie `Expires`. |
| `secure` | `false` | Sets `Secure` on `_saci_session`. |
| `httponly` | `true` | Sets `HttpOnly` on `_saci_session`. |
| `same_site` | `:lax` | `:lax`, `:strict`, `:none`, or `nil`. |
| `path` | `"/"` | Cookie path. |
| `domain` | `nil` | Cookie domain. |

```crystal
# Example: Redis-backed cache sessions with 2-hour idle expiry
Saci::Session.store = Saci::SessionStore::CacheStore.new(
  expire_after: 2.hours,
  secure: Saci.production?,
  same_site: :lax
)
```

## Rate limiting

`Saci::Throttle` provides fixed-window request throttling, safelists, blocklists, controller-level rate limits, and standalone counters for non-HTTP work.

### Global rules, safelists, and blocklists

Register rules in an initializer. The router evaluates `blocklist` (returns `403` JSON `{"error":"Forbidden"}`), then `safelist`, then `throttle` rules (returns `429` JSON `{"error":"Too many requests"}` with `Retry-After`):

```crystal
# Throttle login attempts per IP
Saci::Throttle.throttle("logins/ip", limit: 5, period: 1.minute) do |ctx|
  if ctx.request.method == "POST" && ctx.request.path == "/login"
    Saci::Throttle.client_ip(ctx)
  end
end

# Or use the built-in login helper (POST /login* per IP, default 4/minute):
Saci::Throttle.throttle_login(limit: 5, period: 1.minute)

# Stacked multi-window limit (registers "api/0" and "api/1"):
Saci::Throttle.multi("api", windows: [
  {limit: 10, period: 1.second},
  {limit: 300, period: 1.minute},
], headers: true) do |ctx|
  ctx.request.path.starts_with?("/api/") ? Saci::Throttle.client_ip(ctx) : nil
end

# Always allow loopback; block known bad IPs
Saci::Throttle.safelist { |ctx| Saci::Throttle.client_ip(ctx) == "127.0.0.1" }
Saci::Throttle.blocklist { |ctx| banned_ip?(Saci::Throttle.client_ip(ctx)) }
```

- Return `nil` from a throttle block to skip that rule for the request.
- `Saci::Throttle.client_ip(ctx)` returns the address resolved by `Middleware::RemoteIp` and never parses `X-Forwarded-For` directly. Configure `config.trusted_proxies` behind a proxy or CDN so clients are not all grouped under the proxy IP.
- Pass `headers: true` on `throttle`, `multi`, or controller `rate_limit` to emit IETF `RateLimit-Policy` (e.g. `"api/0";q=10;w=1`) and `RateLimit` (e.g. `"api/0";r=7;t=1`) headers on every counted response.
- **Fail-open degradation**: if the throttle store is unreachable, requests are allowed and a warning is written to `STDERR` so a store outage does not lock out users.

### Controller `rate_limit`

Declare action-scoped limits inside any controller (backed by the same `Saci::Throttle.store`):

```crystal
class SessionsController < ApplicationController
  rate_limit to: 5, within: 1.minute, only: [:create], headers: true,
    by: ->(req : HTTP::Request) { req.headers["X-Api-Key"]? || "anon" },
    with: -> { render json: {error: "Slow down"}, status: 429 }
end
```

| Option | Default | Description |
| --- | --- | --- |
| `to` | required | Maximum requests allowed per window. |
| `within` | `1.minute` | Window duration (`Time::Span`). |
| `by` | `Saci::Throttle.client_ip(context)` | `HTTP::Request -> String?` discriminator; `nil` or empty skips the limit. |
| `with` | `head :too_many_requests` | Custom handler (`Symbol` method name or proc) run after setting `Retry-After`. |
| `name` | `"default"` | Distinguishes multiple `rate_limit` declarations in one controller. |
| `headers` | `false` | Emits `RateLimit-Policy` and `RateLimit` headers when `true`. |
| `only` / `except` | `nil` | Standard `before_action` scoping. |

Use `skip_rate_limit` (or `skip_rate_limit :name`) in a subclass to disable an inherited limit.

### Standalone counters (`Throttle.hit`)

Rate-limit operations outside HTTP routing (such as per-phone OTP requests or background jobs):

```crystal
if retry_after = Saci::Throttle.hit("otp/phone", phone, limit: 3, period: 10.minutes)
  # Over limit; retry_after is seconds until the window resets
end
```

### Throttle stores

| Store | Setup | Notes |
| --- | --- | --- |
| `Throttle::MemoryStore` | Default (`Saci::Throttle.store = :memory`) | Single-process in-memory counters, capped at `max_entries: 100_000`. |
| `Throttle::RedisStore` | `Saci::Throttle.store = Saci::Throttle::RedisStore.new(ENV["REDIS_URL"], prefix: "saci:throttle:")` | Shared across processes via an atomic `INCR` + `EXPIRE` Lua script. |
| `Throttle::DbStore` | `require "saci/throttle_db"` then `Saci::Throttle.store = :db` | Shared across processes via `saci_throttle_counters` on SQLite, PostgreSQL, or MySQL. |

`Saci::Throttle::DbStore` constructors mirror `Cache::DbStore`:

```crystal
require "saci"
require "saci/throttle_db"

# Primary Saci::Record database (resolved per hit, outside open transactions)
Saci::Throttle.store = :db

# Dedicated database URL or named Saci::Record connection
Saci::Throttle.store = Saci::Throttle::DbStore.new(url: ENV["THROTTLE_DATABASE_URL"])
Saci::Throttle.store = Saci::Throttle::DbStore.new(database: "cache", prune_interval: 1.minute)
```

`DbStore` creates `saci_throttle_counters` lazily on first use, or you can create it in a migration with `Saci::Throttle::DbStore.create_table(self)` (or `Saci::Throttle::DbStore.ensure_schema!`). Ended windows are pruned automatically at most once per `prune_interval` (default `1.minute`), or explicitly with `store.prune`. Long bucket keys over 255 bytes are SHA-256 hashed automatically.

## JSON Web Tokens (`Saci::JWT`)

`Saci::JWT` signs and verifies compact JWS tokens using HMAC algorithms only (`:hs256`, `:hs384`, `:hs512`). The `"none"` algorithm is always rejected, and decoding requires an explicit algorithm allowlist.

```crystal
secret = ENV["JWT_SECRET"]

token = Saci::JWT.encode(
  {"sub" => "42", "iss" => "myapp", "exp" => (Time.utc + 1.hour).to_unix},
  secret,
  algorithm: :hs256,
  headers: {"kid" => "2026-01"}
)

# Returns Hash(String, JSON::Any)? (nil on any error)
payload = Saci::JWT.decode(token, secret, issuer: "myapp")

# Raises a Saci::JWT::Error subclass on failure
payload = Saci::JWT.decode!(token, secret, algorithms: [:hs256, :hs384], leeway: 10.seconds)

# Returns Saci::JWT::Decoded (header + payload)
decoded = Saci::JWT.decode_with_header(token, secret)
decoded.header["kid"]? # => "2026-01"
decoded["sub"].as_s    # => "42"
```

`decode`, `decode!`, and `decode_with_header` options:

| Option | Default | Description |
| --- | --- | --- |
| `algorithms` | `[:hs256]` | Allowed algorithm `Array(Symbol)` or single `Symbol` (`:hs256`, `:hs384`, `:hs512`). |
| `verify_exp` | `true` | Validates `exp` (expiration) when present. |
| `verify_nbf` | `true` | Validates `nbf` (not-before) when present. |
| `verify_iat` | `true` | Rejects `iat` (issued-at) timestamps in the future when present. |
| `issuer` | `nil` | Expected `iss` claim (compared in constant time). |
| `audience` | `nil` | Expected `aud` claim (matches string or element in string array). |
| `subject` | `nil` | Expected `sub` claim (compared in constant time). |
| `leeway` | `Time::Span.zero` | Clock-skew tolerance for `exp`, `nbf`, and `iat`. |

Error classes (all subclasses of `Saci::JWT::Error`): `MalformedToken`, `InvalidSignature`, `InvalidAlgorithm`, `ExpiredSignature`, `NotYetValid`, and `InvalidClaim`.

## Secrets, credentials, and cryptography

### Application secret (`Saci::Secrets`)

`Saci::Secrets.secret_key_base` resolves in order:

1. `ENV["SECRET_KEY_BASE"]`
2. `secret_key_base` inside encrypted credentials (`config/credentials.yml.enc`)
3. In `development` and `test` only: a generated 128-hex-char secret persisted to `tmp/.dev_secret` (keep `tmp/` gitignored).

In `production` and `staging`, booting without a secret raises `Saci::Secrets::MissingSecretInProduction`. Generate a secret with `saci secret` (which calls `Saci::Secrets.generate_secret`).

Helper methods on `Saci::Secrets`:

- `Secrets.sign(payload : String) : String` — signs a payload as `base64url(payload)--hmac_sha256_hex`.
- `Secrets.verify_signed(signed : String) : String?` — verifies in constant time and returns the payload or `nil`.
- `Secrets.encrypted_key(purpose : String) : Bytes` — derives a purpose-separated 32-byte AES key via HMAC-SHA256.

### Encrypted credentials (`Saci::Credentials`)

Saci stores application secrets in `config/credentials.yml.enc`, encrypted with AES-256-GCM using a 32-byte (64 hex char) master key from `ENV["RAILS_MASTER_KEY"]` or `config/master.key` (never commit `config/master.key`).

Manage credentials from the CLI with `saci credentials:keygen`, `saci credentials:show`, and `saci credentials:edit` (see [CLI reference](../reference/cli.md)). Read or update them in code:

```crystal
Saci::Credentials.dig("stripe.secret_key") # => String?
Saci::Credentials.read                     # => Hash(String, YAML::Any)
Saci::Credentials.set("smtp.password", "s3cr3t")
Saci::Credentials.unset("smtp.password")   # => Bool
```

### Authenticated encryption (`Saci::MessageEncryptor`)

`Saci::MessageEncryptor` provides AES-256-GCM encryption (96-bit IV, 128-bit authentication tag) formatted as `base64(iv)--base64(ciphertext)--base64(tag)`:

```crystal
key = Saci::Secrets.encrypted_key("exports")
envelope = Saci::MessageEncryptor.encrypt_and_sign(key, "sensitive payload".to_slice)
plaintext = String.new(Saci::MessageEncryptor.decrypt_and_verify(key, envelope))
```

Invalid keys, tampered envelopes, or authentication failures raise `Saci::MessageEncryptor::Error`.

For encrypting database columns on models (`encrypts`), see [Models](models.md).

### Keyed hashing and blind indexes (`Saci::Crypto`)

`Saci::Crypto` computes versioned HMAC-SHA256 digests for values you need to look up without storing plaintext (used by the model `blind_index` macro; see [Models](models.md)).

Configure keys under `hmac_keys` in `config/credentials.yml.enc` (either a single string for version 1, or versioned `v1:` / `v2:` keys where the highest version is current):

```yaml
hmac_keys:
  national_id_index: "<64-hex-secret>"
  phone_index:
    v1: "<old-secret>"
    v2: "<new-secret>"
```

Or register keys from code (which takes precedence over credentials):

```crystal
Saci::Crypto.register_hmac_key(:phone_index, ENV["PHONE_HMAC_V1"], version: 1)
Saci::Crypto.register_hmac_key(:phone_index, ENV["PHONE_HMAC_V2"], version: 2)

Saci::Crypto.hmac_hex(:phone_index, "+5511999990000")              # => 64-char hex (v2)
Saci::Crypto.blind_index(:phone_index, "+5511999990000")           # => "v2:<64-char hex>"
Saci::Crypto.blind_index_candidates(:phone_index, "+5511999990000") # => ["v2:...", "v1:..."]
Saci::Crypto.secure_compare(a, b)                                  # constant-time String compare
```

`Saci::Crypto` never falls back to `SECRET_KEY_BASE`; requesting an unconfigured key raises `Saci::Crypto::MissingKey`.
