# Routing

The Saci router matches incoming HTTP requests and WebSocket upgrades to controller actions, block handlers, redirects, or mounted sub-routers. You declare routes in a `Saci::Router#draw` block (or in `Saci::Routes.define` when you want compile-time path helper methods), and the router builds a segment trie for dispatch while maintaining a named-route registry for path and URL generation. Routing is part of core `require "saci"`.

## Drawing routes

Instantiate `Saci::Router` and pass a block to `draw`. Drawing a router returns the router and sets it as `Saci::Routes.current_router` so controller and view helpers resolve against it.

```crystal
require "saci"

router = Saci::Router.new.draw do |r|
  r.root HomeController, :index
  r.get "/about", PagesController, :about, as: :about
  r.post "/contact", ContactController, :create
  r.get("/ping") { |ctx, _params| ctx.response.print("pong") }
end

app = Saci::Application.new(router)
app.listen(3000)
```

### HTTP verbs

The router provides methods for standard HTTP verbs: `get`, `post`, `put`, `patch`, and `delete`. Each accepts either a `Controller` subclass and action `Symbol`, or a block receiving `HTTP::Server::Context` and `Saci::Params`.

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/posts", PostsController, :index
  r.post "/posts", PostsController, :create
  r.put "/posts/:id", PostsController, :update
  r.patch "/posts/:id", PostsController, :update
  r.delete "/posts/:id", PostsController, :destroy

  # Block handler
  r.get("/status") do |ctx, _params|
    ctx.response.content_type = "application/json"
    ctx.response.print({status: "ok"}.to_json)
  end

  # Custom HTTP verb via add
  r.add("OPTIONS", "/posts") do |ctx, _params|
    ctx.response.headers["Allow"] = "GET, POST, OPTIONS"
    ctx.response.status_code = 204
  end
end
```

Every verb method accepts the following keyword options:

| Option | Default | Description |
| --- | --- | --- |
| `constraints` | `nil` | `Hash(String, Regex)` restricting parameter segments on this route. |
| `defaults` | `nil` | `Hash(String, String)` of parameter defaults merged into `params`. |
| `as` | `nil` | `String` or `Symbol` registering a named route helper. |

`HEAD` requests match an explicit `HEAD` route if one is registered, or fall back to the matching `GET` route. `Saci::Middleware::Head` strips the response body for `HEAD` requests.

`r.root` registers `GET /` and names the route `root` (or `<namespace>_root` inside a namespace). It accepts either a controller/action pair or a block.

### Method override for HTML forms

HTML forms only submit `GET` and `POST`. When a `POST` request includes a `_method` parameter set to `PUT`, `PATCH`, or `DELETE` (case-insensitive), the router re-dispatches the request under that verb. Form and link helpers emit this hidden `_method` parameter automatically (see [Views](views.md)).

## Route parameters, optional segments, and wildcards

Path segments support named parameters, inline literal prefixes and suffixes, optional parenthesized groups, and wildcards:

- `:name` captures a single segment (`[^/]+`) and exposes it in `params["name"]` (URL-decoded).
- Literal prefixes and suffixes can surround parameters in the same segment: `/~:username`, `/@:handle`, `/avatars/:name.png`, or `/files/:year_:slug.pdf`.
- Parenthesized groups `(...)` mark optional segments. The router expands each optional combination, registering the most specific pattern first. For example, `/top(/:length(/page/:page))` matches `/top`, `/top/3`, and `/top/3/page/2`, and `/domains/:id(.:format)` sets `params["format"]` when an extension is present.
- `*name` captures the remainder of the path, including slashes (bare `*` captures into `params["splat"]`).

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/~:username", UsersController, :show
  r.get "/avatars/:name.png", AvatarsController, :show
  r.get "/top(/:length(/page/:page))", StoriesController, :top
  r.get "/domains/:id(.:format)", DomainsController, :show
  r.get "/docs/*path", DocsController, :show
end
```

Paths match strictly: a route declared as `/posts` does not match `/posts/`.

## Constraints and defaults

Restrict parameter matching with `constraints:` on a single route or with a `constraints` block for multiple routes. Block constraints accept either a `Hash(String, Regex)` or keyword arguments. Per-route constraints override block constraints for the same parameter name.

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/tags/:tag", TagsController, :show, constraints: {"tag" => /[^,.\/]+/}

  r.constraints(id: /\d+/) do |c|
    c.get "/stories/:id", StoriesController, :show
    c.get "/stories/:id/comments", CommentsController, :index
  end
end
```

Use `defaults:` on a route or a `defaults` block to populate `params` automatically when the route matches:

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/feed", PostsController, :index, defaults: {"format" => "rss"}

  r.defaults(format: "json") do |d|
    d.get "/v1/posts", Api::PostsController, :index
  end
end
```

## RESTful resources

### Plural resources

`r.resources` declares the standard seven RESTful actions:

```crystal
router = Saci::Router.new.draw do |r|
  r.resources "posts", PostsController
end
```

This generates the following routes and helper names:

| HTTP verb | Path | Action | Helper name |
| --- | --- | --- | --- |
| `GET` | `/posts` | `:index` | `posts` |
| `GET` | `/posts/new` | `:new` | `new_post` |
| `GET` | `/posts/:id` | `:show` | `post` |
| `POST` | `/posts` | `:create` | `posts` |
| `PUT` | `/posts/:id` | `:update` | `post` |
| `PATCH` | `/posts/:id` | `:update` | `post` |
| `DELETE` | `/posts/:id` | `:destroy` | `post` |
| `GET` | `/posts/:id/edit` | `:edit` | `edit_post` |

`r.resources` registers `new` before `show` so `/posts/new` matches `:new` rather than `:show` with `id = "new"`.

Options for `r.resources`:

| Option | Default | Description |
| --- | --- | --- |
| `only` | `nil` | `Array(Symbol)` of actions to include (for example `[:index, :show]`). |
| `except` | `nil` | `Array(Symbol)` of actions to omit (for example `[:destroy]`). |
| `as` | `nil` | `String` or `Symbol` overriding the base route helper name. |
| `path` | `nil` | `String` overriding the URL path segment while keeping helper names based on `name`. |
| `shallow` | `false` | When `true`, member routes omit the parent prefix in nested resources. |
| `constraints` | `nil` | `Hash(String, Regex)` applied to all generated resource routes. |
| `defaults` | `nil` | `Hash(String, String)` applied to all generated resource routes. |

### Singular resources

`r.resource` registers six routes without an `:id` segment or an `:index` action (`GET /profile`, `GET /profile/new`, `POST /profile`, `PUT /profile`, `PATCH /profile`, `DELETE /profile`, `GET /profile/edit`).

```crystal
router = Saci::Router.new.draw do |r|
  r.resource "profile", ProfileController, only: [:show, :edit, :update]
end
```

`r.resource` supports `only:`, `except:`, `as:`, `path:`, `constraints:`, and `defaults:`.

### Member, collection, and nested resources

Pass a block to `resources` (or `resource`) to add `member` routes, `collection` routes, and nested resources. Member and collection routes register before the parent's `show` route so collection paths such as `/posts/search` match before `/posts/:id`.

```crystal
router = Saci::Router.new.draw do |r|
  r.resources "posts", PostsController do |s|
    s.member do |m|
      m.post :upvote                                  # POST /posts/:id/upvote -> #upvote (upvote_post)
      m.get "preview", PreviewsController, :show, as: :preview_post
    end

    s.collection do |c|
      c.get :search                                   # GET /posts/search -> #search (search_posts)
    end

    s.resources "comments", CommentsController        # /posts/:post_id/comments
  end
end
```

Use `shallow: true` on nested `resources` or wrap nested declarations in `s.shallow` so member routes drop the parent prefix while collection routes keep it:

```crystal
router = Saci::Router.new.draw do |r|
  r.resources "posts", PostsController do |s|
    s.resources "comments", CommentsController, shallow: true
    # GET  /posts/:post_id/comments      -> post_comments
    # POST /posts/:post_id/comments      -> post_comments
    # GET  /comments/:id                 -> comment
    # GET  /comments/:id/edit            -> edit_comment
  end
end
```

### Reusable concerns

Define shared resource extensions once with `r.concern` and apply them inside resource blocks with `s.concerns`:

```crystal
router = Saci::Router.new.draw do |r|
  r.concern(:commentable) do |s|
    s.resources "comments", CommentsController, only: [:index, :create]
  end

  r.resources "posts", PostsController do |s|
    s.concerns :commentable
  end

  r.resources "photos", PhotosController do |s|
    s.concerns :commentable
  end
end
```

## Scopes and namespaces

`r.namespace` prefixes both the URL path and the generated helper names. Crystal resolves controller constants at compile time, so pass fully qualified controller classes (`Admin::PostsController`). The optional `mod:` argument records module metadata for readers.

```crystal
router = Saci::Router.new.draw do |r|
  r.namespace :admin do |a|
    a.root Admin::DashboardController, :index          # GET /admin (admin_root)
    a.resources "posts", Admin::PostsController        # /admin/posts (admin_posts)
  end
end
```

`r.scope` prefixes the URL path by default and only prefixes helper names when you pass `as:`. You can pass the path as a positional argument or with `path:`.

```crystal
router = Saci::Router.new.draw do |r|
  r.scope "/api/v1", as: :api_v1, defaults: {"format" => "json"} do |s|
    s.resources "posts", Api::V1::PostsController
  end

  r.scope(path: "account", as: :account) do |s|
    s.get "/", AccountController, :show, as: :home     # GET /account (account_home)
  end
end
```

Inside a `scope` or `namespace`, `get "/"` (and `root`) resolves to the scope's own path without a trailing slash: `r.scope(":locale") { |s| s.get "/", HomeController, :index }` registers `/:locale`, not `/:locale/`.

Options for `namespace` and `scope`:

| Option | Default | Description |
| --- | --- | --- |
| `path` | `prefix` (`namespace`) / `nil` (`scope`) | Custom URL prefix string. |
| `as` | underscored `prefix` (`namespace`) / `nil` (`scope`) | Helper name prefix. |
| `mod` (`namespace`) / `module` (`scope`) | `nil` | Optional module metadata string. |
| `constraints` | `nil` | `Hash(String, Regex)` applied to routes inside the block. |
| `defaults` | `nil` | `Hash(String, String)` applied to routes inside the block. |

## Named routes and URL helpers

Saci provides two complementary helper APIs backed by the same route registry: runtime lookup (`path_for`, `url_for`, `full_url_for`, `polymorphic_path`) and compile-time `*_path` methods generated by `Saci::Routes.define`.

### Compile-time helpers with `Saci::Routes.define`

Crystal does not have runtime `method_missing`. Wrap your route block in `Saci::Routes.define` to generate ordinary Crystal `*_path` methods checked at compile time:

```crystal
Saci::Routes.define AppRoutes do |r|
  r.root HomeController, :index
  r.get "/about", PagesController, :about, as: :about
  r.resources "posts", PostsController do |s|
    s.member { |m| m.post :upvote }
    s.collection { |c| c.get :search }
    s.resources "comments", CommentsController
  end
  r.namespace :admin do |a|
    a.resources "posts", Admin::PostsController
  end
end

AppRoutes.root_path                       # => "/"
AppRoutes.about_path                      # => "/about"
AppRoutes.posts_path                      # => "/posts"
AppRoutes.post_path(12)                   # => "/posts/12"
AppRoutes.post_path(id: 12, page: 2)      # => "/posts/12?page=2"
AppRoutes.edit_post_path(12)              # => "/posts/12/edit"
AppRoutes.upvote_post_path(4)             # => "/posts/4/upvote"
AppRoutes.search_posts_path               # => "/posts/search"
AppRoutes.post_comments_path(3)           # => "/posts/3/comments"
AppRoutes.edit_post_comment_path(3, 9)    # => "/posts/3/comments/9/edit"
AppRoutes.admin_posts_path                # => "/admin/posts"

# Access the underlying Saci::Router
router = AppRoutes.router
# Or draw the same routes into an existing router
AppRoutes.draw(existing_router)
# Or activate as Saci::Routes.current_router explicitly
AppRoutes.activate!
```

`Saci::Routes.define` emits `*_path` methods for `root`, verb routes with `as:`, `resources`, `resource`, nested resources, `member`, `collection`, `shallow`, `namespace`, `scope` (with `as:`), and `direct`. Routes added through `concern`, `mount`, or dynamic loops still work via `AppRoutes.path_for(...)` at runtime.

### Runtime helpers (`path_for`, `url_for`, `full_url_for`)

On any `Router`, `Saci::Routes`, `AppRoutes`, controller instance, or `Saci::Views`, you can build paths and URLs by route name or by controller and action:

```crystal
# Positional arguments fill required path parameters in order;
# extra keyword arguments become query string parameters.
router.path_for(:post, 12)                        # => "/posts/12"
router.path_for(:post, id: 12, page: 2)           # => "/posts/12?page=2"
router.path_for(:post, 12, tags: ["a", "b"])      # => "/posts/12?tags[]=a&tags[]=b"

# Model objects use #to_param when defined, otherwise #id
router.path_for(:post, post)                      # => "/posts/42"

# Controller/action lookup (returns a relative path)
router.url_for(controller: PostsController, action: :show, id: 12)
# => "/posts/12"

# Absolute URLs using default_url_options (or request host/scheme in controllers)
Saci::RouteHelpers.configure_default_url_options(host: "example.com", protocol: "https")
router.full_url_for(:post, 12)                    # => "https://example.com/posts/12"
```

When a route name is unknown, `path_for` raises `Saci::RouteHelpers::UnknownRoute`. When a required parameter is missing, it raises `Saci::RouteHelpers::MissingRouteParam`. Both inherit from `Saci::RoutingError`.

You can configure default URL options globally with `Saci::RouteHelpers.default_url_options` (or `Saci::RouteHelpers.configure_default_url_options`), per router via `router.default_url_options`, or per controller by overriding `default_url_options`. Supported keys include `"host"`, `"protocol"`, `"port"`, `"subdomain"`, `"domain"`, and `"script_name"`. Setting `"script_name"` (or receiving an `X-Script-Name` header) prefixes generated paths with that mount prefix.

### Direct routes and polymorphic paths

Define custom named path builders with `r.direct`:

```crystal
router = Saci::Router.new.draw do |r|
  r.direct :docs, "https://docs.example.com"
  r.direct(:category, required: ["slug"]) { |p| "/c/#{p["slug"]}" }
end

router.path_for(:docs)                    # => "https://docs.example.com"
router.path_for(:category, "crystal")     # => "/c/crystal"
```

Use `polymorphic_path`, `polymorphic_url`, and `edit_polymorphic_path` to build paths from model instances or nested arrays (including optional leading namespace symbols):

```crystal
polymorphic_path(post)                    # => "/posts/12" (or "/posts/new" if unpersisted)
edit_polymorphic_path(post)               # => "/posts/12/edit"
polymorphic_path([post, comment])         # => "/posts/12/comments/5"
polymorphic_path([:admin, post])          # => "/admin/posts/12"
dom_id(post)                              # => "post_12"
dom_id(post, "edit")                      # => "edit_post_12"
```

Use `r.resolve` to map a model class name to a different route key for `polymorphic_path`:

```crystal
router = Saci::Router.new.draw do |r|
  r.resources "posts", PostsController
  r.resolve "Article", as: :post
end
```

### Recognizing paths

Inspect which route matches a given path and method with `recognize_path`:

```crystal
matched = router.recognize_path("/posts/42", method: "GET")
if matched
  matched.controller # => PostsController
  matched.action     # => :show
  matched.name       # => "post"
  matched.params     # => {"id" => "42"}
end
```

## Redirects

Use `r.redirect` to declare a `GET` redirect route. Placeholders support both `:name` and `%{name}` syntax, interpolated from path parameters and URL-encoded:

```crystal
router = Saci::Router.new.draw do |r|
  r.redirect "/old-blog", to: "/posts"
  r.redirect "/u/:username", to: "/~%{username}", status: 301
  r.redirect "/items/:id", to: "/products/:id", status: :moved_permanently, constraints: {"id" => /\d+/}
end
```

`status:` accepts an `Int32` or a status `Symbol` (default `302`).

## Locale-prefixed routes

`r.locales` scopes routes under a `/:locale` prefix, sets `Saci::I18n.locale` for every matched request, fills `:locale` automatically in `path_for` from the current locale, and redirects `GET /` to the negotiated locale (checking the configured cookie, then `Accept-Language`, then `default`).

```crystal
router = Saci::Router.new.draw do |r|
  r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
    l.get "/", HomeController, :index, as: :home               # /pt, /en
    l.get "/about", PagesController, :about, as: :about        # /pt/about, /en/about

    l.only_locales(:pt) do |pt|
      pt.get "/impostos", TaxController, :index                # /pt/impostos only (404 for /en)
    end
  end
end
```

Options for `r.locales`:

| Option | Default | Description |
| --- | --- | --- |
| `default` | (required) | Fallback locale (`String` or `Symbol`); must be listed in `*locales`. |
| `param` | `"locale"` | Path parameter name for the locale segment. |
| `cookie` | `"locale"` | Cookie name checked first during root locale negotiation. |
| `hreflang` | `{}` | Map of route locale to BCP-47 `hreflang` value (for example `{"pt" => "pt-BR"}`). |
| `redirect_root` | `true` | When `true`, registers `GET /` redirecting (`302` with `Vary: Accept-Language, Cookie`) to the negotiated locale. |

Helper methods on `Router` for localized apps:

- `router.available_locales_for(path)` returns the locales in which the route matching `path` is available.
- `router.localized_path(path, locale)` swaps the locale prefix in `path` while preserving the query string.
- `router.localized_routes` returns `{Route, Array(String)}` tuples for localized `GET` routes (used by sitemaps).

See [Internationalization](i18n.md) for translation lookup, `I18n.with_locale`, and hreflang tags.

## Mounting endpoints, engines, and built-in routes

### Mounting another router

Use `r.mount` to mount a separate `Saci::Router` at a path prefix. Routes, named helpers, direct routes, and WebSocket routes are copied into the parent router, with helper names prefixed by `as:` (or the last path segment when `as:` is omitted). While handling a request inside the mounted router, `Saci::Routes.current_router` switches to the mounted router so its own controllers keep using their unprefixed helper names.

```crystal
blog = Saci::Router.new.draw do |r|
  r.resources "posts", Blog::PostsController
end

app_router = Saci::Router.new.draw do |r|
  r.mount blog, at: "/blog", as: :blog
end

app_router.path_for(:blog_posts) # => "/blog/posts"
```

### WebSockets and ActionCable channels

Register raw WebSocket endpoints with `r.websocket` or multiplexed channel endpoints with `r.cable` (see [WebSockets](websockets.md)):

```crystal
router = Saci::Router.new.draw do |r|
  r.websocket("/live") do |ws, ctx, params|
    ws.send("connected")
  end

  r.cable "/cable", ChatChannel, NotificationsChannel
end
```

### Sitemaps and `robots.txt`

`r.sitemap` mounts `/sitemap.xml`, `/sitemap.xml.gz`, and numbered part routes when a sitemap splits across multiple files. `r.robots_txt` serves `/robots.txt` with allow/disallow rules and sitemap URLs. Both are covered in detail in [Views](views.md).

```crystal
router = Saci::Router.new.draw do |r|
  r.sitemap("/sitemap.xml", expires_in: 1.hour) do |s|
    s.url "/about", changefreq: :monthly, priority: 0.8
  end

  r.robots_txt(allow: ["/"], disallow: ["/admin"])
end
```

### Feature endpoints

Several subsystems provide a `.mount` helper that registers routes on your router:

- GraphQL: `Saci::GraphQL.mount(router, schema, path: "/graphql")` (see [GraphQL](graphql.md)).
- Inbound email (opt-in `require "saci/mailbox"`): `Saci::Mailbox.mount(router)` (see [Mailers](mailers.md)).
- OpenAPI 3 document generation: `Saci::OpenAPI.json(router, title: "My API", version: "1.0.0")` inspects `router.routes` and can be served from any route block:

```crystal
router.get("/openapi.json") do |ctx, _params|
  ctx.response.content_type = "application/json"
  ctx.response.print(Saci::OpenAPI.json(router, title: "Blog API", version: "1.0.0"))
end
```

### Health check and static files

Two endpoints are served by built-in middleware before the router runs (configured via `Saci.configure`; see [Configuration](../reference/configuration.md)):

- **Health check (`Saci::Middleware::HealthCheck`)**: answers `GET` and `HEAD /up` with `200 OK` (`text/plain; charset=utf-8`, body `"OK"`, `Cache-Control: no-store`). If you register your own route for the same path, your route takes precedence. Change or disable it with `config.healthcheck_path = "/health"` (or `nil`).
- **Static files (`Saci::Middleware::Static`)**: serves files from `public/` (configurable via `config.public_file_server.root`) for `GET` and `HEAD` requests before dispatch reaches the router. Missing files fall through to the router. In development, `Saci::Application#listen` logs a warning if a file under `public/` shadows a declared `GET` route.

## Error handling and fallback routes

When no route matches a request's HTTP verb and path:

1. If you declared `r.fallback`, the router invokes it for any unmatched method and path.
2. Otherwise, the router returns `404 Not Found`. Requests whose `Accept` header prefers HTML receive `public/404.html` (or a built-in HTML error page); all other requests receive JSON `{"error":"Not Found: <METHOD> <PATH>"}`.

Saci does not emit `405 Method Not Allowed` automatically; a request to a known path with an unregistered HTTP verb follows the same unmatched-route path (falling through to `fallback` or `404`).

```crystal
router = Saci::Router.new.draw do |r|
  r.resources "posts", PostsController
  r.fallback ErrorsController, :not_found
end
```

`r.fallback` also accepts a block (`r.fallback { |ctx, params| ... }`).

Unhandled exceptions raised inside route handlers are mapped by the router as follows:

| Exception | Status | Default response |
| --- | --- | --- |
| `Saci::ParameterMissing` | `400` | JSON `{"error": ...}` |
| `Saci::RoutingError` | `404` | JSON `{"error": "Not Found"}` |
| `Saci::Controller::UnknownFormat` | `406` | JSON `{"error": ...}` |
| `Saci::InvalidAuthenticityToken` | `422` | JSON `{"error": ...}` |
| Mapped via `Controller.rescue_responses` | Configured status | HTML (`public/<status>.html` or built-in) for browsers, JSON otherwise |
| Any other `Exception` | `500` | Detailed dev page for local HTML requests when `Saci.show_detailed_exceptions?` is true; otherwise JSON `{"error": "Internal Server Error"}` |

See [Controllers](controllers.md) for controller-level exception handling with `rescue_from`.

## Inspecting routes

From the command line, run `saci routes` to print the application's route table without starting the server (see [CLI reference](../reference/cli.md)):

```bash
saci routes                     # static parse of src/routes.cr or src/<app>.cr
saci routes --boot              # compile and boot the app (SACI_ROUTES_DUMP=1) to dump runtime routes
saci routes --expanded          # multi-line detail block per route
saci routes --grep posts        # case-insensitive regex filter on verb, path, and target
```

Programmatically, `router.routes_table`, `router.routes_table_expanded`, and `router.route_rows` return the registered routes, and `router.ws_routes_table` lists WebSocket endpoints.
