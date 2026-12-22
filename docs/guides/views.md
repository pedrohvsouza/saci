# Views

Saci compiles Embedded Crystal (`.ecr`) templates directly into your controller methods at compile time, giving templates access to controller instance variables and view helpers with zero runtime template parsing. You can compose pages with layouts, named `content_for` slots, partials, form builders, asset tags, SEO metadata, XML sitemaps, and sanitized rich text. Core views, helpers, SEO, sitemaps, and rich text sanitization are included in `require "saci"`; rich text blob attachments require `require "saci/storage"`.

## ECR templates and HTML escaping

Templates live under `src/views/` with the `.ecr` extension. Calling `render_template :show` inside `PostsController` compiles `src/views/posts/show.ecr` inside `src/views/layouts/application.ecr`. Pass a string or symbol containing a slash (for example `"shared/feed"`) to resolve relative to `src/views/`.

```crystal
class PostsController < ApplicationController
  assigns posts: [] of Post, post: Post.new

  def show
    @post = Post.find(params["id"])
    render_template :show
  end

  def preview
    @post = Post.find(params["id"])
    render_template :show, layout: false, status: :ok
  end
end
```

Declare view-facing instance variables in the controller class body with `assigns` so Crystal knows their concrete types across actions (`assigns current_user : User?` for nilable values).

### Escaping rules

ECR `<%= ... %>` does **not** escape HTML automatically, and Saci does not use a `SafeHTML` wrapper or `raw` helper. Follow two rules in templates:

1. Wrap every untrusted or user-supplied value in `h(...)` (`HTML.escape`).
2. Emit helper output directly with `<%= ... %>` without `h()`. Built-in helpers (`link_to`, `tag`, `form_with`, `rich_text`, `sanitize`, etc.) escape their own text and attribute arguments and return HTML strings.

```erb
<h1><%= h(@post.title) %></h1>
<p><%= simple_format(@post.summary) %></p>
<div><%= rich_text(@post.body) %></div>
```

Saci preprocesses `.ecr` files with a custom `ecr_process` hook so whitespace between `<% case x %>` and the first `<% when %>` is not emitted as output.

## Layouts, `content_for`, and `capture`

Layouts live in `src/views/layouts/` and default to `application.ecr`. Use `<%= content %>` to insert the rendered template body, and `<%= content_for(:name) %>` (or its alias `<%= yield_content(:name) %>`) to insert named slots.

```erb
<!DOCTYPE html>
<html lang="<%= h(Saci::I18n.locale) %>">
<head>
  <meta charset="utf-8">
  <%= seo_tags %>
  <%= csrf_meta_tags %>
  <%= csp_meta_tag %>
  <%= stylesheet_link_tag "application.css" %>
  <%= content_for(:head) %>
</head>
<body>
  <main>
    <%= content %>
  </main>
</body>
</html>
```

Inside any page template or partial, populate a named slot using `<% content_for(:name) do %> ... <% end %>` (note `<% %>`, not `<%= %>`) or `content_for(:name, "value")`. Repeated calls append to the same slot. Check whether a slot has content with `content_for?(:name)`.

```erb
<% content_for(:head) do %>
  <link rel="preload" href="/fonts/inter.woff2" as="font" crossorigin>
<% end %>
```

Use `capture` to capture ECR output from a block into a `String` variable:

```erb
<% badge = capture do %>
  <span class="badge"><%= h(@post.status) %></span>
<% end %>
<%= badge %>
```

Pass `layout: "admin"` to `render_template` to choose a different layout under `src/views/layouts/`, or `layout: false` to skip the layout.

## Partials and collections

Partials live under `src/views/` with **no leading underscore** (`render_partial("shared/header")` compiles `src/views/shared/header.ecr`).

Pass local variables as keyword arguments:

```erb
<%= render_partial("shared/header", title: @post.title) %>
```

Render a partial once per element with `collection:`. Inside the partial, the item variable defaults to the partial's basename with a trailing `s` removed (for example `comments/comment` binds `comment`); pass `as:` to choose another variable name:

```erb
<%= render_partial("comments/comment", collection: @post.comments.to_a) %>
<%= render_partial("shared/row", collection: @rows, as: "row") %>
```

Saci does not include a separate view-component base class; extract reusable UI fragments into partials or plain Crystal helper methods/classes returning HTML strings. You can also fragment-cache partials with `cache`, `cache_if`, `cache_unless`, and `cache_key` (see [Caching](caching.md)).

## Form helpers

### `form_with` (model-bound and scoped forms)

`form_with` builds a `<form>` element with an automatic hidden `authenticity_token` (for non-`GET` methods) and hidden `_method` override (for `PUT`, `PATCH`, and `DELETE`). With `model:` and `scope:`, inputs populate default values from the model, name fields `scope[field]`, set `id="scope_field"`, and add the `field-with-errors` CSS class when `model.errors[field]` is non-empty.

In ECR, use `<% form_with(...) do |f| %>` (without `=`) so markup inside the block writes into the form:

```erb
<% form_with(path_for(:post, @post.id), method: :patch, model: @post, scope: "post") do |f| %>
  <%= f.error_messages %>

  <div>
    <%= f.label("title", "Title") %>
    <%= f.text_field("title", required: true) %>
  </div>

  <div>
    <%= f.label("body", "Body") %>
    <%= f.textarea("body", rows: 8) %>
  </div>

  <div>
    <%= f.label("category", "Category") %>
    <%= f.select("category", [{"Tech", "tech"}, {"News", "news"}]) %>
  </div>

  <div>
    <%= f.check_box("published") %>
    <%= f.label("published", "Published") %>
  </div>

  <%= f.submit("Update post") %>
<% end %>
```

When a block returns a `String` directly (for example outside ECR or in a single expression), use `<%= %>`:

```erb
<%= form_with("/search", method: :get) { |f| f.search_field("q") + f.submit("Search") } %>
```

Options for `form_with`:

| Option | Default | Description |
| --- | --- | --- |
| `method` | `"post"` | HTTP verb (`String` or `Symbol`). Non-`GET`/`POST` verbs submit as `POST` with `<input type="hidden" name="_method" value="...">`. |
| `authenticity_token` | auto | Custom CSRF token string. Defaults to `form_authenticity_token` for non-`GET` forms. |
| `model` | `nil` | `Saci::Record::Base?` used for default values and validation error classes/messages. |
| `scope` | `nil` | `String?` prefix for field names (`scope[field]`) and IDs (`scope_field`). |
| `multipart` | `false` | Adds `enctype="multipart/form-data"` for file uploads. |

`Saci::FormBuilder` input methods:

- Text and standard inputs: `label`, `text_field`, `password_field`, `hidden_field`, `textarea`, `check_box` (emits a hidden `0` input followed by the `1` checkbox), `radio_button`, `file_field`, `submit`.
- HTML5 inputs: `email_field`, `number_field`, `url_field`, `telephone_field`, `search_field`, `color_field`, `range_field`, `date_field`, `datetime_local_field`, `time_field`, `month_field`, `week_field`.
- Select helpers: `select`, `collection_select`, `grouped_collection_select`, `date_select`, `datetime_select`.
- Nested attributes: `f.fields_for("author", @post.author) { |a| a.text_field("name") }` (scopes names to `post[author][name]`).
- Validation errors: `f.error_messages` renders `<div class="errors"><ul><li>...</li></ul></div>` from `model.errors.full_messages` (or `""` when valid).
- Rich text: `f.rich_text_area("body", rows: 8)` renders `<textarea data-rich-text="true">`.

### Non-model form helpers (`form_tag` and `*_tag`)

For forms not bound to a model, use `form_tag` and standalone `*_tag` helpers (`text_field_tag`, `password_field_tag`, `hidden_field_tag`, `email_field_tag`, `number_field_tag`, `search_field_tag`, `url_field_tag`, `telephone_field_tag`, `date_field_tag`, `datetime_local_field_tag`, `time_field_tag`, `month_field_tag`, `week_field_tag`, `color_field_tag`, `range_field_tag`, `file_field_tag`, `text_area_tag`, `check_box_tag`, `radio_button_tag`, `label_tag`, `select_tag`, `submit_tag`, `options_for_select`, `options_from_collection_for_select`, `date_select`, `datetime_select`).

```erb
<%= form_tag("/search", method: :get, class: "search-form") {
  label_tag("q", "Search") + text_field_tag("q", params["q"]?) + submit_tag("Go")
} %>
```

### CSRF and CSP helpers

- `form_authenticity_token` returns the CSRF token and sets the `saci_csrf` cookie lazily when absent.
- `form_authenticity_token(form_options: {action: "posts#create"})` and `per_form_authenticity_token("posts#create")` generate per-form masked tokens; `masked_authenticity_token` returns a masked global token.
- `request_forgery_protection_token` returns `"authenticity_token"`.
- `csrf_meta_tags` emits `<meta name="csrf-param">` and `<meta name="csrf-token">`.
- `csp_meta_tag` emits `<meta name="csp-nonce" content="...">` when a CSP nonce is active (see [Security](security.md)).

## Tag, link, text, number, and date helpers

All helpers are available both as controller instance methods (inside ECR templates) and as module functions on `Saci::Views`.

### Tags and links

- `tag(name, content = nil, **attributes)` and `content_tag(name, content = nil, **attributes)`: build HTML elements. Nested hashes/named tuples expand to `data-*` / `aria-*` attributes, underscores in attribute keys become hyphens, `true` emits a boolean attribute, `false`/`nil` omits it, and arrays join with spaces. String content is escaped; block content is treated as HTML.
- `button_tag(content = nil, **attributes)` and `button_to(text, url, method: "post", **attributes)` (includes CSRF token and `_method` for non-GET verbs; accepts `form_class:`).
- `link_to(text, url, method: nil, **attributes)`, `link_to_if`, `link_to_unless`: when `method:` is given (for example `method: :delete`), `link_to` renders a `<form class="saci-inline-form">` with `_method` and `authenticity_token` so it works without JavaScript under strict CSP.
- `mail_to`, `phone_to`, `sms_to`.
- `div_for(record, **attributes) { ... }`, `dom_id(record, prefix = nil)`, `dom_class(record, prefix = nil)`.
- `javascript_tag`, `escape_javascript`, `json_escape`, `escape_once`, `safe_join`.

### Text, markdown, and RSS

- `truncate(text, length: 30, omission: "...", separator: nil)` and `truncate_words(text, words: 30, omission: "...")`
- `excerpt(text, phrase, radius: 100, omission: "...")`
- `simple_format(text, wrapper_tag: "p", **attributes)`
- `highlight(text, phrase, highlighter: "<mark>\\1</mark>", sanitize: true)`
- `word_wrap(text, line_width: 80, break_sequence: "\n")`
- `pluralize(count, singular, plural = nil)`
- `strip_tags(html)` and `strip_links(html)`
- `sanitize(html, tags: nil, attributes: nil)`: allowlist HTML sanitizer.
- `markdown(text)`: escape-first subset markdown (headings `#`–`###`, `**bold**`, `*italic*`, inline/fenced code, safe links, paragraphs).
- `page_numbers(current, total, base, window: 2)`: renders `<nav class="pagination">`.
- `rss_feed(title:, link:, description:, items:)`: builds an RSS 2.0 XML string from `Array(Saci::Views::RSSItem)`.

### Numbers and dates

- `number_with_delimiter(number, delimiter: ",", separator: ".")`
- `number_with_precision(number, precision: 3, significant: false, strip_insignificant_zeros: false, delimiter: ",", separator: ".")`
- `number_to_currency(number, unit: "$", precision: 2, delimiter: ",", separator: ".", format: "%u%n", negative_format: nil)`
- `number_to_percentage(number, precision: 3, delimiter: ",", separator: ".", format: "%n%")`
- `number_to_human(number, precision: 3, ...)` and `number_to_human_size(number, precision: 3, ...)`
- `distance_of_time_in_words(from_time, to_time = Time.utc, include_seconds: false)` and `time_ago_in_words(from_time, include_seconds: false)`
- `time_tag(time, content = nil, **attributes)`
- `l(time, format: nil, locale: nil)` (formats `Time` with `:short`, `:long`, `:default`, or a strftime format string).

## Asset tags

Asset tag helpers resolve logical names under `src/assets/` through `Saci::Assets` (manifest-digested paths in production, `/assets/<logical>` in development; see [Frontend](frontend.md)):

```erb
<%= stylesheet_link_tag "application.css", media: "screen" %>
<%= javascript_include_tag "application.js", defer: true %>
<%= image_tag "images/logo.png", alt: "Site logo", size: "64x64" %>
<%= favicon_link_tag "favicon.png" %>
<%= audio_tag "clip.mp3", controls: true %>
<%= video_tag "intro.mp4", poster: "poster.jpg", size: "640x360" %>
<%= auto_discovery_link_tag :rss, "/posts.rss", title: "Posts RSS" %>
```

You can also resolve paths and URLs directly with `asset_path("app.css", digest: true)` and `asset_url("app.css", host: "cdn.example.com", protocol: "https")`.

## SEO helpers and `RobotsTxt`

Configure site-wide SEO defaults at boot on `Saci::SEO`:

| Setting | Default | Description |
| --- | --- | --- |
| `Saci::SEO.base_url` | `nil` | Canonical origin (for example `"https://example.com"`). Falls back to the request origin when `nil`. |
| `Saci::SEO.site_name` | `nil` | Site name appended to page titles (`"<title> | <site_name>"`) and used for `og:site_name`. |
| `Saci::SEO.title_separator` | `" \| "` | Separator between page title and `site_name`. |
| `Saci::SEO.auto_canonical` | `true` | Emits `<link rel="canonical">` from `request.path` (without query string) unless overridden. |
| `Saci::SEO.open_graph` | `true` | Emits `og:*` meta tags automatically. |
| `Saci::SEO.twitter_card` | `true` | Emits `twitter:card` (`summary_large_image` when `seo.image` is set, otherwise `summary`). |

Populate per-page metadata on `seo` in your controller action and emit all head tags with `<%= seo_tags %>` in your layout:

```crystal
def show
  @post = Post.find(params["id"])
  seo.title = @post.title
  seo.description = @post.summary
  seo.image = "/og/posts/#{@post.id}.png"
  seo.type = "article"
  seo.robots = "index, follow"
  seo.og(article_published_time: @post.created_at.to_rfc3339)
  seo.twitter(creator: "@example")
  seo.meta("author", @post.author_name)
  seo.json_ld({
    "@context" => "https://schema.org",
    "@type"    => "Article",
    "headline" => @post.title,
  })
  render_template :show
end
```

```erb
<head>
  <%= seo_tags %>
</head>
```

Additional SEO features:

- Set `seo.full_title = true` to suppress appending `site_name`, and `seo.canonical = "/custom-path"` to override the canonical URL.
- When your router uses `r.locales`, `seo_tags` automatically emits `<link rel="alternate" hreflang="...">` tags for every locale the current page exists in, plus `x-default` and `og:locale`. You can also add alternates manually with `seo.alternate("pt-BR", "/pt/about")`.
- Emit a standalone JSON-LD script block anywhere in a view with `<%= json_ld(data) %>`. JSON-LD tags escape `<`, `>`, `&`, and line separators (`U+2028`/`U+2029`) and include the response CSP nonce automatically.
- `available_locales` returns the locales the current page is available in; `locale_path(:en)` swaps the locale prefix of the current path while preserving query parameters.

### `Saci::RobotsTxt`

Mount `/robots.txt` directly on your router with `r.robots_txt`, or build a body programmatically with `Saci::RobotsTxt`:

```crystal
router = Saci::Router.new.draw do |r|
  # Simple form (User-agent: *)
  r.robots_txt(
    path: "/robots.txt",
    sitemap: "/sitemap.xml",
    allow: ["/"],
    disallow: ["/admin", "/internal"],
    cache_control: "public, max-age=3600"
  )

  # Block form for multiple user-agent groups
  r.robots_txt("/robots.txt", base_url: "https://example.com") do |robots|
    robots.user_agent("*") do |g|
      g.allow("/")
      g.disallow("/admin")
      g.crawl_delay(2)
    end
    robots.user_agent("BadBot").disallow("/")
    robots.sitemap("/sitemap.xml")
  end
end
```

If your generated app contains a static `public/robots.txt`, delete that file so the `r.robots_txt` route can answer instead of `Saci::Middleware::Static`.

## Sitemaps (`Saci::Sitemap`)

Mount an XML sitemap on the router with `r.sitemap`. Saci serves `/sitemap.xml` and `/sitemap.xml.gz`, and splits automatically into a `<sitemapindex>` with `/sitemap-1.xml`, `/sitemap-2.xml`, ... when the sitemap exceeds 50,000 URLs or 50 MB.

```crystal
router = Saci::Router.new.draw do |r|
  r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
    l.get "/", HomeController, :index
    l.get "/about", PagesController, :about
  end

  # Declare outside r.locales
  r.sitemap "/sitemap.xml", expires_in: 1.hour do |s|
    s.localized_routes(except: ["/preview"], changefreq: :weekly, priority: 0.7)
    Post.published.each do |post|
      s.localized "/posts/#{post.slug}", locales: ["pt", "en"], lastmod: post.updated_at
    end
    s.url "/terms", lastmod: Time.utc, changefreq: :yearly, priority: 0.3
  end
end
```

`r.sitemap` options: `path` (default `"/sitemap.xml"`), `base_url` (defaults to `Saci::SEO.base_url`, then request host), and `expires_in` (`Time::Span?` for in-memory caching).

You can also generate sitemap files offline without a router:

```crystal
sitemap = Saci::Sitemap.new("https://example.com")
sitemap.url "/about", changefreq: :monthly, priority: 0.8
sitemap.files("sitemap.xml").each do |filename, xml|
  File.write(File.join("public", filename), xml)
end
```

## Rich text (`Saci::RichText`)

`has_rich_text` wraps any existing `String` column in a `Saci::RichText::Content` value object with no extra table or migration. Raw HTML is stored in the column and sanitized on every read using an escape-first allowlist.

```crystal
class Post < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column body : String
  has_rich_text :body
end
```

Reading and rendering rich text:

```crystal
post.body_rich_text.to_s                  # sanitized HTML
post.body_rich_text.to_plain_text         # plain text for search/notifications
post.body_rich_text.to_plain_text(140)    # truncated plain text
post.body_rich_text.excerpt(200)          # truncated plain text with "…"
post.body_rich_text.blank?                # true when no visible text remains
```

In ECR templates, emit sanitized HTML with `rich_text` (without `h()`, which would double-escape) and render an editor input with `f.rich_text_area`:

```erb
<article><%= rich_text(@post.body_rich_text) %></article>

<% form_with(path_for(:post, @post.id), method: :patch, model: @post, scope: "post") do |f| %>
  <%= f.rich_text_area("body", rows: 10) %>
  <%= f.submit %>
<% end %>
```

`Saci::RichText::ALLOWED_TAGS` permits `p`, `br`, `strong`, `em`, `a` (only `http://`, `https://`, `mailto:`, `/`, and `#` `href` targets), `ul`, `ol`, `li`, `code`, `pre`, `blockquote`, `h1`, `h2`, `h3`, and `action-text-attachment`. All other tags (such as `<script>`, `<style>`, `<iframe>`) are escaped as literal text.

`f.rich_text_area` renders a plain `<textarea data-rich-text="true">` with no bundled JavaScript. To enhance it with Trix, load Trix from a CDN in your layout and attach `<trix-editor input="post_body"></trix-editor>`.

### Embedded attachments (opt-in)

Embedded `<action-text-attachment>` tags backed by storage blobs require the opt-in storage feature:

```crystal
require "saci"
require "saci/storage"
```

With `saci/storage` loaded, you can build attachment tags from `Saci::Storage::Blob` (or any model including `Saci::RichText::Attachable`), inspect attachments, and render them in templates:

```crystal
blob = Saci::Storage::Blob.create_and_upload!(io, filename: "chart.png", content_type: "image/png")
tag_html = Saci::RichText.attachment_tag(blob, caption: "Quarterly results")

post.body_rich_text.attachments   # => Array(Saci::RichText::Attachment)
post.body_rich_text.attachables   # => Array(Saci::Record::Base)
```

Render rich text with attachments substituted (surrounding HTML is still sanitized; block output is trusted HTML):

```erb
<%# Default: renders safe links to each blob's URL %>
<%= render_attachments(@post.body_rich_text) %>

<%# Custom rendering per attachment %>
<%= render_attachments(@post.body_rich_text) do |att|
  if (blob = att.blob) && att.content_type.starts_with?("image/")
    %(<figure><img src="#{h(blob.url)}" alt="#{h(att.filename)}"></figure>)
  else
    h(att.to_plain_text)
  end
end %>
```

See [Storage](storage.md) for configuring storage services and blob URLs.
