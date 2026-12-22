# Controllers

Controllers receive routed HTTP requests, read parameters, interact with models, and build HTTP responses. You define a controller by subclassing `Saci::Controller` (or a shared `ApplicationController < Saci::Controller`) and adding public zero-argument methods as actions. Controllers, parameters, cookies, sessions, flash, and pagination are part of core `require "saci"`.

## Subclassing `Saci::Controller`

Every public instance method with no parameters and no block is dispatchable as an action. Keep helper methods `private` or give them arguments so the compile-time action dispatcher excludes them. Methods that accept a block (such as `around_action` filters like `def with_locale(&)`) are also excluded from action dispatch automatically.

```crystal
class ApplicationController < Saci::Controller
  protect_from_forgery
end

class PostsController < ApplicationController
  assigns posts: [] of Post, post: Post.new

  before_action :load_post, only: [:show, :edit, :update, :destroy]

  def index
    @posts = Post.order(created_at: :desc).to_a
    render_template :index
  end

  def show
    render_template :show
  end

  private def load_post
    @post = Post.find(params["id"])
  end
end
```

Use `assigns` to declare view-facing instance variables with concrete default values so Crystal does not widen them to nilable types across actions:

```crystal
assigns posts: [] of Post, post: Post.new
assigns current_user : User?
```

Inside any action or filter, you have access to:

- `context` (`HTTP::Server::Context`)
- `request` (`HTTP::Request`, with host helpers `request.host`, `request.host_with_port`, `request.port`, `request.domain(tld_length: 1)`, `request.subdomain(tld_length: 1)`, `request.ssl?`, `request.protocol`, and `request.raw_body`)
- `response` (`HTTP::Server::Response`)
- `params` (`Saci::Params`)
- `action_name` (`Symbol`)
- `cookies` (`Saci::CookieJar`), `session` (`Saci::Session`), `flash` (`Saci::Flash`)
- `performed?` (`Bool`)

Every action must render, redirect, send a file/data, or call `head`. If an action finishes without producing a response, the router returns `500` with a JSON error pointing to the missing render or redirect.

## Rendering and redirecting

### `render`

`render` accepts keyword arguments to write the response body and status. Template, action, and partial options must be compile-time literals because Crystal resolves ECR templates at compile time.

```crystal
render json: {id: @post.id, title: @post.title}, status: :created, location: path_for(:post, @post.id)
render html: "<h1>Hello</h1>"
render plain: "ok"
render text: "ok"
render xml: "<feed/>"
render body: "id,title\n1,Hello\n", content_type: "text/csv; charset=utf-8"
render file: "public/terms.html"
render template: "shared/error", layout: false, status: :unprocessable_content
render action: :new, status: 422
render partial: "posts/card", post: @post
render turbo_stream: Saci::Turbo.append("posts", render_partial("posts/card", post: @post))
```

`render` keyword options:

| Option | Default | Description |
| --- | --- | --- |
| `json` | `nil` | Serializes any JSON-serializable object (`application/json; charset=utf-8`). Streams directly to the response when possible. |
| `html` | `nil` | Renders an HTML string (`text/html; charset=utf-8`). |
| `text` / `plain` / `body` | `nil` | Renders a plain string (`text/plain; charset=utf-8`). |
| `xml` | `nil` | Renders an XML string (`application/xml; charset=utf-8`). |
| `file` | `nil` | Reads and renders a file confined to `Saci::Controller.render_file_root` (defaults to `Dir.current`). Raises `UnsafeFilePath` on traversal/symlink escape or `MissingFile` if absent. |
| `template` / `action` | `nil` | Compile-time literal ECR template path or action symbol; delegates to `render_template`. |
| `partial` | `nil` | Compile-time literal partial path; delegates to `render_partial`. Accepts locals as keyword arguments or `locals: {key: value}`. |
| `turbo_stream` | `nil` | `String` or `Array(String)` rendered with `text/vnd.turbo-stream.html` (also available as `render_turbo_stream`). See [Frontend](frontend.md). |
| `layout` | `"application"` | Layout name under `src/views/layouts/` for `template:`/`action:`, or `false` to disable. |
| `status` | `200` | `Int32` or status `Symbol` (`:ok`, `:created`, `:accepted`, `:no_content`, `:moved_permanently`, `:found`, `:see_other`, `:not_modified`, `:bad_request`, `:unauthorized`, `:forbidden`, `:not_found`, `:method_not_allowed`, `:not_acceptable`, `:conflict`, `:gone`, `:unprocessable_entity`, `:unprocessable_content`, `:too_many_requests`, `:internal_server_error`, `:bad_gateway`, `:service_unavailable`). |
| `content_type` | per format | Overrides the response `Content-Type` header. |
| `location` | `nil` | Sets the `Location` response header. |

You can also call `render_template :show, layout: "application", status: 200` and `render_partial "posts/card", post: @post` directly (see [Views](views.md)), or render without writing to the HTTP response via `render_to_string`:

```crystal
html = render_to_string(partial: "posts/card", post: @post)
json = render_to_string(json: {ok: true})
page = render_to_string(template: :show, layout: false)
```

### `head`

Send a status-only response without a body:

```crystal
head :no_content
head 202
```

### `redirect_to` and `redirect_back`

`redirect_to` sends a `302` redirect by default and rejects cross-host URLs with `Saci::Controller::UnsafeRedirectError` to prevent open redirects:

```crystal
redirect_to path_for(:post, @post.id)
redirect_to "/posts", status: :see_other
redirect_to "https://docs.example.com", allow_other_host: true
```

`redirect_back` redirects to the `Referer` header when it is present and allowed, falling back to `fallback_location:` otherwise:

```crystal
redirect_back fallback_location: path_for(:posts), status: :see_other
```

Control characters and non-HTTP schemes (`javascript:`, `data:`) are always rejected, even when `allow_other_host: true`. To disable open-redirect checks globally for legacy applications, set `Saci.raise_on_open_redirects = false`.

## Content negotiation with `respond_to`

Use `respond_to` to branch on the request format. Saci determines `request_format` from `params["format"]` first (for example `/posts.json` or `?format=rss`), then from the `Accept` header (`:rss`, `:json`, `:xml`, `:html`, `:text`, or `:unknown`; an empty or `*/*` `Accept` header resolves to `:html`).

```crystal
def index
  @posts = Post.order(created_at: :desc).to_a
  respond_to do |f|
    f.html { render_template :index }
    f.json { render json: @posts }
    f.xml  { render xml: build_xml(@posts) }
    f.rss  { render xml: rss_feed(title: "Posts", link: "/posts", description: "Latest", items: feed_items) }
    f.text { render plain: @posts.map(&.title).join("\n") }
    f.any  { head :not_acceptable }
  end
end
```

If no handler matches and no `f.any` block is defined, `respond_to` raises `Saci::Controller::UnknownFormat`, which the router renders as `406 Not Acceptable`.

## Parameters (`Saci::Params`)

`params` merges three sources in ascending precedence: query string `<` request body (`application/json`, `application/x-www-form-urlencoded`, or `multipart/form-data`) `<` path parameters. Path parameters always take precedence over body and query parameters.

### Flat and nested access

```crystal
id = params["id"]                      # raises KeyError if missing
page = params["page"]?                 # String?
limit = params.int("limit", 25)        # Int32? (falls back when missing or non-numeric)
has_q = params.has_key?("q")
title = params.dig(:post, :title)      # JSON::Any?
tags = params.array(:post, :tags)      # Array(String)
```

Bracket notation in query strings and forms (`post[title]=Hello&post[tags][]=crystal&items[][name]=a`) and JSON objects build a nested `JSON::Any` tree accessible through `dig`, `require`, and `expect`.

### Strong parameters: `require`, `permit`, and `expect`

Use `params.permit` for top-level flat scalars, or `params.require(...).permit(...)` for nested objects:

```crystal
# Flat top-level scalars -> Hash(String, String)
filters = params.permit(:q, :sort)

# Nested object -> Hash(String, JSON::Any)
attrs = params.require(:post).permit(:title, :body, tags: [] of String)
```

Plain keys passed to `Value#permit` allow only scalar values (nested hashes and arrays are dropped). Keyword entries with an array value (for example `tags: [] of String`) or a positional `Array(Symbol)` (for example `permit(:title, [:tags])`) permit array values for those keys. `params.require` raises `Saci::ParameterMissing` (rendered as `400`) when the key is missing or an empty scalar.

Use `params.expect` (or `params.expect!`, which raises `Saci::Params::ExpectedParameterMissing`, a subclass of `ParameterMissing`) to require and filter nested shapes in a single call:

```crystal
user = params.expect(user: [:name, :email])
id = params.expect(:id)
tags = params.expect(tags: [] of Symbol)
rows = params.expect(rows: [[:name, :email]])
tree = params.expect(user: {address: [:street, :city]})
```

With one filter, `expect` returns the filtered `JSON::Any`; with multiple filters, it returns a `JSON::Any` array of the filtered values.

### Wrapping JSON parameters

Use `wrap_parameters` to automatically nest top-level JSON request fields under a root key derived from the controller name (`PostsController` -> `"post"`):

```crystal
class PostsController < ApplicationController
  wrap_parameters format: :json, include: [:title, :body]
end
```

Options: `format:` (`:json` or `[:json]`), `include:` (`Array(Symbol)`), `exclude:` (`Array(Symbol)`), and `name:` (custom root key). Existing top-level keys remain accessible alongside the wrapped key.

### File uploads

Multipart file fields are available via `params.file` (returns `Saci::Params::UploadedFile?`) and `params.expect_file` (raises `Saci::ParameterMissing` when absent):

```crystal
def update_avatar
  upload = params.expect_file(:avatar)
  filename = upload.original_filename   # also upload.filename
  mime = upload.content_type
  size = upload.size
  bytes = upload.bytes                  # Bytes
  content = upload.read                 # reads from IO::Memory; call upload.rewind to re-read
  render json: {filename: filename, size: size, content_type: mime}
end
```

When multiple files share the same field name, `params.file` retains the last uploaded file.

### Raw body and webhook HMAC verification

`raw_body` (or `request.raw_body`) returns the exact buffered request body string before parameter parsing (bounded by `config.max_request_body`). Use `verify_hmac_signature` to verify webhook signatures in constant time:

```crystal
def webhook
  unless verify_hmac_signature(
    header: "X-Hub-Signature-256",
    secret: ENV["WEBHOOK_SECRET"],
    prefix: "sha256=",
    algorithm: :sha256
  )
    return head :unauthorized
  end
  head :ok
end
```

`header:` accepts either a request header name or a raw signature string. `algorithm:` accepts an `OpenSSL::Algorithm`, `Symbol`, or `String` (`:sha256`, `:sha512`, `:sha1`, etc.).

## Cookies

Access cookies through `cookies` (`Saci::CookieJar`). Saci supports plain, permanent (20-year), HMAC-signed, and AES-256-GCM encrypted cookies:

```crystal
# Plain cookie
cookies[:theme] = "dark"
theme = cookies[:theme]

# Plain cookie with explicit attributes
cookies.write(:theme, "dark", expires: Time.utc + 30.days, secure: true, httponly: true, samesite: :lax)

# Permanent cookie (20 years)
cookies.permanent[:ref] = "newsletter"

# HMAC-signed cookie (tamper-evident, readable)
cookies.signed[:user_id] = user.id.to_s
user_id = cookies.signed[:user_id]

# Purpose-scoped signed or encrypted cookies
cookies.signed(purpose: "remember")[:token] = token
cookies.encrypted(purpose: "prefs")[:secret] = "value"

# Delete a cookie
cookies.delete(:theme)
```

Options for `cookies.write`:

| Option | Default | Description |
| --- | --- | --- |
| `expires` | `nil` | `Time?` expiration timestamp (`nil` creates a browser session cookie). |
| `path` | `"/"` | Cookie path attribute. |
| `domain` | `nil` | Optional cookie domain. |
| `secure` | `false` | Sets the `Secure` attribute. |
| `httponly` | `true` | Sets the `HttpOnly` attribute. |
| `samesite` | `nil` | `:lax`, `:strict`, `:none`, or `nil` (falls back to `Saci::Cookies.same_site_protection`, default `:lax`). |

Signed and encrypted cookies serialize values exclusively as JSON (`Saci::Cookies.serializer = :json`). The legacy `:hybrid` serializer was removed in Saci 0.14, and `:marshal` is unsupported (assigning either raises `ArgumentError`). Values exceeding `Saci::Cookies.max_value_bytes` (default `4096`) raise `Saci::CookieOverflow`. Configure secret rotation with `Saci::Cookies.rotations = [old_secret]` to re-sign or re-encrypt cookies on read (see [Security](security.md)).

## Sessions and session stores

Access the per-client session via `session`. Sessions load lazily on first access and commit only when modified.

```crystal
session[:user_id] = user.id
user_id = session.int(:user_id)        # Int64?
role = session.string(:role)           # String?
admin = session.bool(:admin)           # Bool?
session.delete(:draft)
taken = session.take(:one_time)        # removes and returns JSON::Any?
```

Call `reset_session` on login or logout to clear session data, clear flash, and rotate the session ID against session fixation (the built-in authentication helper calls `reset_session` automatically; see [Authentication](authentication.md)). You can also call `session.rotate_id` directly.

By default, `Saci::Session` uses `Saci::SessionStore::CookieStore`, storing signed JSON in `_saci_session` (4096-byte limit). Enable AES-256-GCM encryption for cookie sessions before launch with `Saci::Session.encrypt = true` (see [Security](security.md)).

To keep session payloads on the server and store only a signed session ID in the cookie, assign `Saci::Session.store` at boot:

```crystal
# In-process memory store (single-process apps / tests)
Saci::Session.store = Saci::SessionStore::MemoryStore.new(
  expire_after: 2.hours,
  max_entries: 100_000
)

# Cache-backed store (shares sessions across processes with RedisStore)
Saci::Session.store = Saci::SessionStore::CacheStore.new(
  namespace: "session",
  expire_after: 2.hours
)

# Database-backed store (lazily creates `saci_sessions` table)
Saci::Session.store = Saci::SessionStore::DatabaseStore.new(
  expire_after: 7.days,
  secure: true
)
```

Shared `SessionStore` options (also configurable via `Saci::Session.expire_after=`, `.secure=`, `.httponly=`, `.same_site=`, `.path=`, `.domain=`):

| Option | Default | Description |
| --- | --- | --- |
| `expire_after` | `nil` | `Time::Span?` controlling both server-side expiration and cookie expiry. |
| `secure` | `false` | Sets the `Secure` cookie flag. |
| `httponly` | `true` | Sets the `HttpOnly` cookie flag. |
| `same_site` | `:lax` | `:lax`, `:strict`, `:none`, or `nil`. |
| `path` | `"/"` | Cookie path attribute. |
| `domain` | `nil` | Optional cookie domain. |

For `MemoryStore` and `DatabaseStore`, call `Saci::Session.gc` periodically (for example from a recurring job) to remove expired entries.

## Flash messages

`flash` stores short-lived messages in the session across one redirect:

```crystal
def create
  if @post.save
    flash[:notice] = "Post created."
    redirect_to path_for(:post, @post.id)
  else
    flash.now[:alert] = "Could not save post."
    render_template :new, status: :unprocessable_content
  end
end
```

- `flash[:notice] = "..."` and `flash[:alert] = "..."` persist into the next request and are cleared after being read once.
- `flash.now[:alert] = "..."` is visible only during the current request (useful when re-rendering a form without redirecting).
- `flash[:notice]` reads the current request's flash first, then entries queued for the next request.

## Filters (callbacks)

Controllers support `before_action`, `after_action`, and `around_action`, along with `prepend_before_action`, `prepend_after_action`, `prepend_around_action`, and `skip_before_action`, `skip_after_action`, `skip_around_action`. All filter macros accept `only:` and `except:` (either a `Symbol` or an `Array(Symbol)`).

```crystal
class PostsController < ApplicationController
  before_action :require_login, except: [:index, :show]
  before_action only: [:create] do
    response.headers["X-Create"] = "1"
  end

  around_action :with_timing, only: [:index]
  around_action only: [:update] do |action|
    action.call
  end

  after_action :log_completion

  private def with_timing(&)
    started = Time.instant
    yield
  ensure
    ms = (Time.instant - started).total_milliseconds
    response.headers["X-Runtime"] = ms.round(2).to_s
  end

  private def log_completion
    Saci.logger.info { "finished #{action_name}" }
  end
end
```

Execution order and halting rules:

- **Before filters**: `prepend_before_action` runs before inherited filters; normal `before_action` runs parent-first, then child. A before filter that renders, redirects, calls `head`, or returns `false` halts remaining before filters and skips the action.
- **Around filters**: run after before filters and wrap the action. Method-form around filters must take a block and call `yield`. Block-form around filters receive the continuation `Proc` as `|action|` (or `|controller, action|`) and call `action.call`.
- **After filters**: run child-first, then parent, even when a before filter halted or `rescue_from` handled an exception.
- **Skipping inherited filters**: call `skip_before_action :require_login, only: [:preview]` (or `skip_after_action` / `skip_around_action`) in a subclass.

## Exception handling with `rescue_from` and `rescue_responses`

Use `rescue_from` to catch exceptions raised by filters or actions in a controller and its subclasses (child handlers run before parent handlers):

```crystal
class ApplicationController < Saci::Controller
  rescue_from Saci::Record::RecordNotFound do
    render json: {error: "Not found"}, status: :not_found
  end

  rescue_from ArgumentError do |ex|
    render json: {error: ex.message}, status: :bad_request
  end

  rescue_from MyDomainError, with: :handle_domain_error

  private def handle_domain_error(ex : MyDomainError)
    render json: {error: ex.message}, status: :unprocessable_content
  end
end
```

To map an exception class name to an HTTP status globally without writing a custom response body, use `rescue_responses`:

```crystal
class ApplicationController < Saci::Controller
  rescue_responses({"MyApp::ConflictError" => :conflict})
end
```

## Streaming responses and Server-Sent Events

Saci does not add a separate streaming wrapper; `response` is Crystal's `HTTP::Server::Response`, which supports incremental writes via `response.print` and `response.flush`. Set the status and headers first, call `head` (or write after setting `status_code` and `content_type` and mark the response performed via `head :ok`), and flush each chunk.

`Saci::Middleware::Compression` automatically skips responses whose `Content-Type` starts with `text/event-stream`, so Server-Sent Events flush immediately without compression buffering:

```crystal
class EventsController < ApplicationController
  def feed
    response.content_type = "text/event-stream; charset=utf-8"
    response.headers["Cache-Control"] = "no-cache"
    head :ok

    3.times do |i|
      response.print("event: tick\ndata: #{i}\n\n")
      response.flush
      sleep 1.second
    end
  end
end
```

When a client disconnects mid-stream (`HTTP::Server::ClientError` or `response.closed?`), the router logs the disconnect at debug level rather than treating it as a server error.

## Sending files and binary data

Use `send_file` to stream a file from disk with automatic MIME detection (`Saci::MimeTypes`), strong `ETag`, `Last-Modified`, and HTTP `Range` / `If-Range` (`206 Partial Content` / `416 Range Not Satisfiable`) support. Use `send_data` for in-memory `Bytes` or `String` payloads.

```crystal
def download
  send_file "/var/data/report.pdf",
    filename: "monthly-report.pdf",
    content_type: "application/pdf",
    disposition: "attachment"
end

def preview
  send_data pdf_bytes,
    filename: "invoice.pdf",
    content_type: "application/pdf",
    disposition: "inline"
end
```

Options for `send_file` and `send_data`:

| Option | Default | Description |
| --- | --- | --- |
| `filename` | basename (`send_file`) / `nil` (`send_data`) | `String` filename for `Content-Disposition`, `false` for bare disposition without filename, or `nil`. |
| `content_type` | detected (`send_file`) / `"application/octet-stream"` (`send_data`) | Response `Content-Type` header. |
| `disposition` | `"attachment"` | `"attachment"`, `"inline"`, or `nil` to omit `Content-Disposition`. |

## Pagination

Paginate `Saci::Record::Query` objects with `Saci::Pagination.paginate` and raw SQL `SELECT` queries with `Saci::Pagination.paginate_sql`. Both run two queries: a `COUNT(*)` and a `LIMIT`/`OFFSET` fetch.

```crystal
def index
  @page = Saci::Pagination.paginate(
    Post.where(published: true).order(created_at: :desc),
    page: params.int("page", 1) || 1,
    per_page: params.int("per_page", 25) || 25,
    max_per_page: 100
  )
  render_template :index
end
```

`Saci::Pagination::Page(T)` exposes `records`, `total_count`, `total_pages`, `current_page`, `per_page`, `next_page`, and `prev_page`. Out-of-range page numbers clamp to `1..total_pages`, and `per_page` clamps to `1..max_per_page` (default `DEFAULT_PER_PAGE = 25`, `MAX_PER_PAGE = 100`; values below `1` fall back to `25`).

For raw SQL queries (including grouped or aggregate queries):

```crystal
page = Saci::Pagination.paginate_sql(
  "SELECT year, COUNT(*) AS total FROM posts GROUP BY year ORDER BY year DESC",
  [] of Saci::Record::Value,
  page: params.int("page", 1) || 1,
  per: 20,
  max_per: 100
)
```

`paginate_sql` also accepts `as:` with a `Tuple` or `NamedTuple` of types (matching `Saci::Record.select_rows`) and `db:` for non-default database connections.

Build pagination URLs and navigation HTML with:

```crystal
next_url = Saci::Pagination.page_url(request, 2) # preserves existing query params
nav_html = Saci::Pagination.paginate_nav(@page, "/posts", window: 2)
```

`paginate_nav` renders `<nav class="pagination">` with `rel="prev"`, `rel="next"`, `aria-current="page"`, and I18n labels (`saci.pagination.prev`, `next`, `gap`, and optional `label`).

## Conditional GET (`stale?`, `fresh_when`, `expires_in`)

Avoid regenerating unchanged responses by setting `ETag` and `Last-Modified` validators with `stale?` or `fresh_when`:

```crystal
def show
  @post = Post.find(params["id"])
  return unless stale?(@post)
  render json: @post
end
```

- `stale?(record, strong: false)` derives an ETag from the model's table, primary key, and `updated_at`, sets `ETag` and `Last-Modified`, sends `304 Not Modified` and returns `false` when the client's `If-None-Match` or `If-Modified-Since` matches, and returns `true` otherwise.
- `stale?(etag: "...", last_modified: time, strong: false)` accepts explicit validators.
- `fresh_when(...)` has the same overloads as `stale?` without returning a boolean.
- `expires_in(10.minutes, public: true)` sets `Cache-Control: max-age=600, public` (defaults to `private`).

See [Caching](caching.md) for fragment caching, page caching, and cache stores.

## Additional controller macros

Saci includes built-in controller macros for common request policies:

- **HTTP authentication**: `authenticate_with_http_basic`, `authenticate_or_request_with_http_basic`, `authenticate_with_http_token` (supports `Token token="..."` and `Bearer ...`), `authenticate_or_request_with_http_token`, and the declarative `http_basic_authenticate_with name: ..., password: ...` (or `credentials: "key"`, which fails closed if missing). See [Authentication](authentication.md).
- **Rate limiting**: `rate_limit to: 10, within: 1.minute, only: [:create]` (backed by `Saci::Throttle`, with optional `by:`, `with:`, `name:`, `headers: true`, and `skip_rate_limit`). See [Security](security.md).
- **Browser filtering**: `allow_browser versions: :modern` (or `versions: {chrome: 120, firefox: 121, safari: 16.4}`, `allow: [...]`, `block: [...]`), returning `406 Not Acceptable` for unsupported user agents.
- **Multi-tenancy**: `set_current_tenant_by { ... }` runs via `prepend_before_action` to bind `Saci::Tenant.current` for the request.
- **Database statement timeouts**: `statement_timeout 2.seconds, only: [:show]` wraps actions in `Saci::Record.with_statement_timeout` (PostgreSQL/MySQL; skipped on SQLite), raising `Saci::Record::StatementTimeout` (default status `503`).
