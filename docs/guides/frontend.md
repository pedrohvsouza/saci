# Frontend

Saci supports browser-native ES modules via import maps, vendored dependency-free subsets of Turbo Drive and Stimulus, server-side Turbo Frames and Turbo Streams, Vite-powered islands (with SolidJS scaffolding), Progressive Web App helpers, and a built-in asset pipeline. All frontend modules are part of core `require "saci"`.

## Import maps (`Saci::Importmap`)

Import maps map bare ES module specifiers to URLs without npm or a JavaScript bundler. Draw your pins at boot with `Saci::Importmap.draw`:

```crystal
Saci::Importmap.draw do |map|
  map.pin "application", to: "app/javascript/application.js", preload: true
  map.pin "@hotwired/turbo", to: "https://cdn.jsdelivr.net/npm/@hotwired/turbo@8/+esm"
  map.pin_all_from "app/javascript/controllers", under: "controllers"
  map.pin "admin", to: "app/javascript/admin.js", group: :admin, preload: true
  map.pin_all_from "app/javascript/admin", under: "admin", group: :admin
end
```

Emit the `<script type="importmap">` block and `<link rel="modulepreload">` tags in your layout `<head>`:

```erb
<%= importmap_tags %>
<%# Or include optional groups alongside :default: %>
<%= importmap_tags(groups: [:admin]) %>
<%# Disable modulepreload links: %>
<%= importmap_tags(preload: false) %>
```

`javascript_importmap_tags` is available as an alias for `importmap_tags`.

Key behaviors:

- **Groups**: pins default to `group: :default`. Passing `groups: [:admin]` includes `:default` pins plus every requested group; pins in other groups are omitted from the HTML.
- **Asset fingerprinting**: local pins resolve through `Saci::Assets`. Known module roots (`app/javascript`, `vendor/javascript`, `app/assets/javascripts`, `app/assets/builds`, `public`) are stripped when looking up entries in the asset manifest, so `app/javascript/application.js` resolves to `/assets/application-<sha256>.js` after `saci assets:precompile`. Absolute URLs (`http://`, `https://`, `//`, `data:`, `blob:`) pass through unchanged.
- **Release binaries without `src/`**: if the directory passed to `pin_all_from` does not exist on disk at runtime, `pin_all_from` reads matching `.js` keys from the precompiled asset manifest instead.
- **Script safety and CSP**: inline JSON escapes `</`, `<!--`, and line separators. Because browsers treat `<script type="importmap">` as an inline script, controller `importmap_tags` attaches the request CSP nonce automatically whenever the response CSP uses `'nonce'` (see [Security](security.md)). `Saci::Views.importmap_tags` accepts `nonce:` directly.
- **CLI tasks**: `saci importmap:install`, `saci importmap:json`, `saci importmap:pin NAME [--to=PATH] [--preload]`, and `saci importmap:pin_all_from DIR [--under=NAME]` manage `config/importmap.json` (see [CLI reference](../reference/cli.md)).

## Turbo Drive

Saci vendors a dependency-free subset of Turbo Drive that intercepts same-origin link clicks and form submissions, swaps `<body>` and `<title>` via `DOMParser`, manages History API state and scroll restoration, and dispatches `turbo:before-fetch-request`, `turbo:before-render`, `turbo:render`, and `turbo:load` events. Any network error or non-HTML response falls back to normal browser navigation.

Include it in your layout `<head>`:

```erb
<%= turbo_drive_tags %>
```

- Disable globally with `Saci.configure { |c| c.turbo_drive = false }` (or `Saci.turbo_drive = false`), or per layout with `turbo_drive_tags(false)`.
- Opt out specific links, forms, or `<html>` with `data-turbo="false"`.
- By default, Saci serves the script from memory as a fingerprinted same-origin asset (`/saci/turbo_drive-<sha256>.js` with `Cache-Control: public, max-age=31536000, immutable`), so it runs under `default-src 'self'` without a nonce. Pass `inline: true` to embed the script directly.
- When your response CSP includes `'nonce'`, `turbo_drive_tags` adds the request nonce to the `<script>` tag. Include `<%= csp_meta_tag %>` in `<head>` if swapped pages contain inline `<script>` elements that need to receive the nonce during Turbo Drive navigation.

For the full Hotwire Turbo library, disable or omit `turbo_drive_tags` and pin `@hotwired/turbo` in your import map.

## Turbo Frames

Wrap a page region in `<turbo-frame>` with `turbo_frame_tag`:

```erb
<%= turbo_frame_tag("profile") { "<p>#{h(@user.name)}</p>" } %>
<%= turbo_frame_tag("comments", src: path_for(:post_comments, @post.id), loading: "lazy") { "<p>Loading...</p>" } %>
```

`id`, `src`, and `loading` attributes are HTML-escaped. The block's return value is inserted raw, so escape any user-supplied text inside the block with `h()`.

## Turbo Streams

### Controller responses

Build `<turbo-stream>` elements with `Saci::Turbo` helpers (`append`, `prepend`, `replace`, `update`, `before`, `after`, `remove`, or generic `turbo_stream(action, target:, html:)`), and return them from a controller action with `render turbo_stream:` (sets `Content-Type: text/vnd.turbo-stream.html`):

```crystal
class CommentsController < ApplicationController
  def create
    @comment = Comment.create!(body: params["body"])
    card = render_partial("comments/comment", comment: @comment)
    render turbo_stream: [
      Saci::Turbo.append("comments", card),
      Saci::Turbo.update("comment_count", "<span>#{Comment.count}</span>"),
    ]
  end

  def destroy
    @comment = Comment.find(params["id"])
    @comment.destroy
    render_turbo_stream Saci::Turbo.remove(dom_id(@comment))
  end
end
```

All stream action builders accept `targets:` (a CSS selector) instead of `target:` (a single DOM ID):

```crystal
Saci::Turbo.replace("", "<p>Updated</p>", targets: ".status-badge")
Saci::Turbo.remove("", targets: ".flash-message")
Saci::Turbo.turbo_stream("refresh", targets: ".feed", html: "<p>Reloaded</p>")
```

**Escaping contract**: `target`, `targets`, and `action` attributes are HTML-escaped, while `html` is placed inside `<template>` unescaped because Turbo parses `<template>` content as HTML. Always escape user input with `h()` or render through an escaping helper/partial before passing it to a stream builder.

### Broadcasting streams over WebSockets

Broadcast `<turbo-stream>` elements to subscribed clients through `Saci::Cable`:

```crystal
Saci::Turbo.broadcast_append("room:1", "messages", "<p>#{HTML.escape(text)}</p>")
Saci::Turbo.broadcast_prepend("room:1", "messages", html)
Saci::Turbo.broadcast_replace("room:1", dom_id(msg), html)
Saci::Turbo.broadcast_update("room:1", "counter", "<span>42</span>")
Saci::Turbo.broadcast_before("room:1", dom_id(msg), html)
Saci::Turbo.broadcast_after("room:1", dom_id(msg), html)
Saci::Turbo.broadcast_remove("room:1", dom_id(msg))
```

In a template, emit `<turbo-cable-stream-source>` tags with `turbo_stream_from`:

```erb
<%= turbo_stream_from("room:#{@room.id}") %>
<%# Optional custom channel name: %>
<%= turbo_stream_from("room:1", "alerts", channel: "StreamsChannel") %>
```

See [WebSockets](websockets.md) for wiring `r.cable` channels and multi-process pub/sub.

## Stimulus (`Saci::Stimulus`)

Saci vendors a dependency-free Stimulus-compatible loader that scans `data-controller`, binds `data-action` (including `.prevent`, `.stop`, `.self`, `.once`, `.capture`, and basic key filters), and provides `this.targets.find`/`findAll`/`has` and `this.values.get`/`has`/`set`.

Register controller modules at boot with `Saci::Stimulus.draw`:

```crystal
Saci::Stimulus.draw do |map|
  map.controller "hello", path: "controllers/hello_controller"
  map.controller "admin--panel", path: "controllers/admin/panel_controller", group: :admin
end
```

Identifier rules match Stimulus conventions: `spike_map_controller.js` normalizes to `spike-map`, and subdirectories become `--` (`admin/panel_controller.js` becomes `admin--panel`). The loader treats `-` and `_` as equivalent when matching manifest entries, registered classes, and `data-controller` values.

Emit the loader in your layout `<head>`:

```erb
<%= stimulus_tags %>
<%# Include optional groups alongside :default: %>
<%= stimulus_tags(groups: [:admin]) %>
```

Like `turbo_drive_tags`, `stimulus_tags` serves `/saci/stimulus-<sha256>.js` as a fingerprinted same-origin file and passes the module map in a `<script type="application/json" data-stimulus-modules>` data block (which CSP does not execute as script). Pass `inline: true` to inline the loader instead.

Generate a starter controller file with:

```bash
saci generate stimulus_controller hello greet
```

```js
// app/javascript/controllers/hello_controller.js
export default class extends window.SaciStimulus.Controller {
  connect() {}
  disconnect() {}

  greet(event) {
    const input = this.targets.find("name");
    const url = this.values.get("url");
  }
}
```

## Vite and islands (`Saci::Vite`)

For interactive UI regions backed by a TypeScript/SolidJS Vite build, scaffold a project with `--frontend=solid`:

```bash
saci new myapp --frontend=solid
```

This creates a `frontend/` package (Vite, SolidJS, TypeScript, Vitest) configured to build into `public/islands` with `manifest: true` and entry `src/islands.ts`.

### Rendering Vite tags and islands

Place `stimulus_tags` before `vite_tags` in your layout `<head>` (the built-in `island` Stimulus controller ships inside Saci's Stimulus loader):

```erb
<head>
  <%= stimulus_tags %>
  <%= vite_tags %>
</head>
```

Mount an island inside any server-rendered ECR view with `island_tag`:

```erb
<%= island_tag("counter", {start: 3}, fallback: "<p>Loading...</p>", class: "counter-box") %>
```

Options for `island_tag`:

| Option | Default | Description |
| --- | --- | --- |
| `props` | `nil` | Any JSON-serializable object serialized into `data-island-props-value` (`"{}"` when `nil`). |
| `fallback` | `""` | Server-rendered HTML displayed until the island mounts and restored before Turbo caches the page. |
| `tag` | `"div"` | Outer HTML element name. |
| `id` | `nil` | Optional HTML `id` attribute. |
| `class` | `nil` | Optional HTML `class` attribute. |

Register island loaders in `frontend/src/islands.ts`:

```ts
const islands = import.meta.glob(["./islands/*.tsx", "!./islands/*.test.tsx"]);
window.SaciIslands?.register(islands);
```

Each island module exports a `mount(element, props)` function returning a dispose callback, which Saci's `island` Stimulus controller calls when the element leaves the DOM:

```tsx
import { render } from "@solidjs/web";

export const mount = (element: HTMLElement, props: Record<string, unknown>) =>
  render(() => <Counter start={props.start as number} />, element);
```

### Vite configuration and production manifest

Configure `Saci::Vite` at boot if you customize the output directory, public base path, or entry file:

| Property | Default | Description |
| --- | --- | --- |
| `Saci::Vite.root` | `"public/islands"` | Directory containing `.vite/manifest.json`. |
| `Saci::Vite.base` | `"/islands/"` | Public URL prefix for built chunks and dev server paths. |
| `Saci::Vite.default_entry` | `"src/islands.ts"` | Default entry key passed to `vite_tags`. |
| `Saci::Vite.dev_server` | `ENV["SACI_VITE_DEV_SERVER"]?.presence` | Origin of a running Vite dev server (for example `"http://localhost:5173"`). |
| `Saci::Vite.csp_auto` | `nil` | `nil` auto-allows `dev_server` in CSP in development only; `false` disables it; `true` enables it in any environment. |

In production (when `dev_server` is `nil`), `vite_tags(entry)` reads `<root>/.vite/manifest.json` (reloading automatically when the file's mtime changes) and emits `<link rel="stylesheet">` for CSS, `<link rel="modulepreload">` for static imports, and `<script type="module">` for the entry chunk (with the request CSP nonce when active).

### Running Vite in development (`saci serve --vite`)

Saci does not proxy Vite traffic through the Crystal server; instead, when `SACI_VITE_DEV_SERVER` is set, `vite_tags` emits `<script type="module">` tags pointing directly at `<dev_server>/<base>/@vite/client` and `<dev_server>/<base>/<entry>`.

Run Vite alongside your Saci app with the CLI:

```bash
# Start Vite (`npm run dev` in frontend/) and export SACI_VITE_DEV_SERVER automatically
saci serve --vite

# Hot-reload Crystal AND start Vite automatically when frontend/package.json has a "dev" script
saci serve --watch

# Use a custom fallback Vite port (default 5173, or SACI_VITE_PORT)
saci serve --vite --vite-port 5174

# Disable Vite dev server during --watch (falls back to `npm run watch` if present)
saci serve --watch --no-vite
```

While developing with `SACI_VITE_DEV_SERVER` set, `Saci::SecureHeaders` automatically updates the response's `Content-Security-Policy` (and `Content-Security-Policy-Report-Only`) to allow the Vite dev origin in `script-src`, `style-src` (or `default-src`), and `connect-src`, plus its matching `ws://` or `wss://` origin in `connect-src` for HMR. Set `Saci::Vite.csp_auto = false` to manage CSP directives manually (see [Security](security.md)).

## Progressive Web Apps (`Saci::PWA`)

Generate a Web App Manifest (`manifest.json`), a dependency-free cache-first service worker, and `<head>` tags with `Saci::PWA`:

```crystal
# Write files during boot or a build task
Saci::PWA.write_manifest(
  "public/manifest.json",
  name: "My App",
  short_name: "App",
  start_url: "/",
  display: "standalone",
  background_color: "#ffffff",
  theme_color: "#0f172a"
)

Saci::PWA.write_service_worker(
  "public/service-worker.js",
  version: "v1",
  offline_url: "/offline.html",
  precache: ["/", "/manifest.json", "/offline.html"]
)
```

Include the manifest link, theme metadata, and service-worker registration script in your layout `<head>`:

```erb
<%= pwa_tags(theme_color: "#0f172a", icon: "/icon-192.png") %>
<%# Or emit only manifest + theme-color without registering a service worker: %>
<%= manifest_tag("/manifest.json", theme_color: "#0f172a") %>
```

Options for `pwa_tags`:

| Option | Default | Description |
| --- | --- | --- |
| `manifest_path` | `"/manifest.json"` | URL for `<link rel="manifest">`. |
| `service_worker` | `"/service-worker.js"` | Service worker script URL; `nil` omits registration. |
| `theme_color` | `nil` | Emits `<meta name="theme-color">` when provided. |
| `icon` | `nil` | Emits `<link rel="apple-touch-icon">` when provided. |
| `scope` | `"/"` | Service worker registration scope. |
| `register` | `true` | Set `false` to omit the registration `<script>`. |

Controller `pwa_tags` attaches the request CSP nonce to the inline registration `<script>` when the response CSP uses `'nonce'`.

## Static assets pipeline (`Saci::Assets`)

Place source stylesheets, scripts, images, and fonts in `src/assets/`.

- **Development and test**: `Saci::Middleware::DevAssets` serves `src/assets/*` directly under `/assets/*` with `Cache-Control: no-cache`, `ETag`, and `Last-Modified` so edits appear immediately on reload without running a build step. Configure it via `config.assets.source`, `config.assets.prefix`, and `config.assets.enabled`.
- **Production**: run `saci assets:precompile` (also run automatically in the generated `Dockerfile`):

```bash
saci assets:precompile                       # builds frontend/ (if present) and fingerprints src/assets -> public/assets
saci assets:precompile --skip-frontend       # fingerprint src/assets only
saci assets:clobber                          # remove precompiled output from public/assets
```

`saci assets:precompile` performs the following steps:

1. Runs `npm run build` in `frontend/` if `frontend/package.json` exists (unless `--skip-frontend` is passed).
2. Copies every file from `src/assets/` into `public/assets/` twice: once under its SHA-256 fingerprinted name (`app-<sha256>.css`) and once under its plain logical name (for relative references such as CSS `url(font.woff2)`).
3. Writes `public/assets/.manifest.json` mapping logical paths to fingerprinted filenames.
4. Generates best-compression `.gz` siblings for compressible files of at least 1 KB (`.js`, `.css`, `.svg`, `.json`, `.map`, `.txt`, `.html`, `.xml`, `.wasm`, `.ico`).

At runtime, `Saci::Middleware::Static` serves `public/` before the router:

- Fingerprinted assets receive `Cache-Control: public, max-age=31536000, immutable` (configurable via `config.public_file_server.digest_cache_control` and `digest_pattern`).
- Non-fingerprinted static files receive `no-cache` in development/test and `public, max-age=3600` otherwise (configurable via `config.public_file_server.cache_control`).
- When a `.gz` sibling exists and is not older than the source file, gzip-accepting clients receive the precompressed file with `Content-Encoding: gzip` and `Vary: Accept-Encoding`.
- Framework-owned assets (`/saci/turbo_drive-<sha256>.js`, `/saci/stimulus-<sha256>.js`) are served from memory by `Saci::Middleware::FrameworkAssets` with `immutable` caching for the current digest and `no-cache` for older digests.
