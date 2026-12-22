require "html"
require "json"
require "./controller"
require "./csp_nonce"

module Saci
  # Tags for a Vite build (islands or any other front-end entry).
  #
  # ```
  # # layout <head>, after stimulus_tags
  # <%= vite_tags %>                       # entry "src/islands.ts"
  #
  # # a page
  # <%= island_tag("counter", {start: 3}) %>
  # ```
  #
  # In production the tags come from `<root>/.vite/manifest.json` (Vite's
  # `build.manifest`): the entry script, `modulepreload` links for its
  # static imports and its CSS. With `SACI_VITE_DEV_SERVER` set (for
  # example `http://localhost:5173`), they point at the Vite dev server.
  #
  # `saci serve --vite` starts `npm run dev` in `frontend/` (installing
  # dependencies when needed), detects its URL, sets `SACI_VITE_DEV_SERVER`
  # for the app process and stops Vite when Saci exits. `--watch` uses Vite
  # automatically when `frontend/package.json` has a `dev` script
  # (`--no-vite` disables that, `--vite-port` sets the fallback port,
  # default 5173).
  #
  # In development, when `dev_server` is set, Saci's CSP automatically
  # allows that origin in `script-src`, `style-src` (when the policy has
  # that directive), `connect-src`, and its `ws://`/`wss://` origin in
  # `connect-src`. The nonce placeholder and custom policies keep working.
  # Set `Saci::Vite.csp_auto = false` to opt out; `true` forces the behavior
  # outside development (for example in test). The default `nil` follows
  # the environment: enabled only in development.
  module Vite
    class_property root : String = "public/islands"
    class_property base : String = "/islands/"
    class_property default_entry : String = "src/islands.ts"
    class_property dev_server : String? = ENV["SACI_VITE_DEV_SERVER"]?.presence
    class_property csp_auto : Bool? = nil

    # Effective value of `csp_auto`: `nil` follows the environment
    # (development only) and an explicit bool overrides it.
    def self.csp_enabled? : Bool
      value = csp_auto
      value.nil? ? Saci.development? : value
    end

    # Origin (`scheme://host[:port]`) of *server*, without path or trailing
    # slash; nil when unset. A missing scheme defaults to `http://`.
    def self.dev_origin(server : String? = dev_server) : String?
      return nil unless server
      raw = server.strip
      lower = raw.downcase
      raw = "http://#{raw}" unless lower.starts_with?("http://") || lower.starts_with?("https://")
      if match = raw.match(/^(https?):\/\/(\[[^\]]+\]|[^\/:?#]+)(?::(\d+))?/i)
        scheme = match[1].downcase
        host = match[2]
        port = match[3]?
        origin = "#{scheme}://#{host}"
        if port && !((scheme == "http" && port == "80") || (scheme == "https" && port == "443"))
          origin = "#{origin}:#{port}"
        end
        origin
      else
        raw.rstrip.rchop('/')
      end
    end

    # WebSocket origin matching *origin* (`ws://` for HTTP, `wss://` for
    # HTTPS).
    def self.dev_ws_origin(origin : String? = dev_origin) : String?
      return nil unless origin
      if origin.starts_with?("https://")
        "wss://#{origin[8..]}"
      elsif origin.starts_with?("http://")
        "ws://#{origin[7..]}"
      else
        origin
      end
    end

    record Chunk, file : String, imports : Array(String), css : Array(String)

    @@manifest = {} of String => Chunk
    @@manifest_mtime : Time? = nil
    @@mutex = Mutex.new

    def self.manifest_path : String
      File.join(root, ".vite", "manifest.json")
    end

    def self.manifest : Hash(String, Chunk)
      path = manifest_path
      mtime = File.info?(path).try(&.modification_time)
      @@mutex.synchronize do
        if mtime != @@manifest_mtime
          @@manifest = mtime ? parse(File.read(path)) : {} of String => Chunk
          @@manifest_mtime = mtime
        end
        @@manifest
      end
    end

    def self.reset! : Nil
      @@mutex.synchronize do
        @@manifest = {} of String => Chunk
        @@manifest_mtime = nil
      end
    end

    def self.parse(json : String) : Hash(String, Chunk)
      result = {} of String => Chunk
      JSON.parse(json).as_h.each do |key, value|
        result[key] = Chunk.new(
          file: value["file"].as_s,
          imports: value["imports"]?.try(&.as_a.map(&.as_s)) || [] of String,
          css: value["css"]?.try(&.as_a.map(&.as_s)) || [] of String,
        )
      end
      result
    end

    def self.tags(entry : String = default_entry, nonce : String? = nil) : String
      nonce_attr = nonce ? %( nonce="#{HTML.escape(nonce)}") : ""
      if server = dev_server
        origin = "#{server.rchop('/')}#{base.rchop('/')}"
        return %(<script type="module"#{nonce_attr} src="#{HTML.escape(origin)}/@vite/client"></script>\n) +
          %(<script type="module"#{nonce_attr} src="#{HTML.escape(origin)}/#{HTML.escape(entry)}"></script>)
      end
      chunks = manifest
      chunk = chunks[entry]?
      return "<!-- vite entry #{HTML.escape(entry).gsub("--", "")} not built (#{HTML.escape(manifest_path)} missing or without it) -->" unless chunk
      String.build do |io|
        seen = Set(String).new
        css = [] of String
        preload = [] of String
        collect(chunks, chunk, seen, css, preload)
        css.uniq.each { |file| io << %(<link rel="stylesheet" href="#{HTML.escape(url(file))}">\n) }
        preload.uniq.each { |file| io << %(<link rel="modulepreload" href="#{HTML.escape(url(file))}">\n) }
        io << %(<script type="module"#{nonce_attr} src="#{HTML.escape(url(chunk.file))}"></script>)
      end
    end

    # A container the `island` Stimulus controller mounts *name* into, with
    # *props* as JSON. *fallback* (HTML) shows until the island mounts.
    def self.island_tag(name : String | Symbol, props = nil, *, fallback : String = "", tag : String = "div",
                        id : String? = nil, class klass : String? = nil) : String
      json = (props.nil? ? "{}" : props.to_json)
      String.build do |io|
        io << '<' << tag
        io << %( id="#{HTML.escape(id)}") if id
        io << %( class="#{HTML.escape(klass)}") if klass
        io << %( data-controller="island" data-island-name-value="#{HTML.escape(name.to_s)}")
        io << %( data-island-props-value="#{HTML.escape(json)}">)
        io << fallback << "</" << tag << '>'
      end
    end

    def self.url(file : String) : String
      "#{base.ends_with?('/') ? base : "#{base}/"}#{file}"
    end

    private def self.collect(chunks : Hash(String, Chunk), chunk : Chunk, seen : Set(String), css : Array(String), preload : Array(String)) : Nil
      css.concat(chunk.css)
      chunk.imports.each do |key|
        next if seen.includes?(key)
        seen << key
        next unless imported = chunks[key]?
        preload << imported.file
        collect(chunks, imported, seen, css, preload)
      end
    end
  end

  class Controller
    def vite_tags(entry : String = Vite.default_entry) : String
      Vite.tags(entry, SecureHeaders.policy_nonce(response))
    end

    def island_tag(name : String | Symbol, props = nil, *, fallback : String = "", tag : String = "div",
                   id : String? = nil, class klass : String? = nil) : String
      Vite.island_tag(name, props, fallback: fallback, tag: tag, id: id, class: klass)
    end
  end
end
