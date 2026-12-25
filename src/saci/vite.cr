require "html"
require "json"
require "./controller"
require "./csp_nonce"

module Saci
  # Tags for a Vite build (islands or any front-end entry).
  #
  # ```
  # <%= vite_tags %> # layout, after stimulus_tags
  # <%= island_tag("counter", {start: 3}) %>
  # ```
  #
  # Production reads `<root>/.vite/manifest.json` (entry script, modulepreload
  # links, CSS); `SACI_VITE_DEV_SERVER` points tags at the dev server.
  # `saci serve --vite` starts `npm run dev` in `frontend/`. In development,
  # Saci's CSP allows the dev origin; set `Saci::Vite.csp_auto = false` to opt
  # out (default follows the environment).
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
      begin
        uri = URI.parse(raw)
        scheme = uri.scheme.try(&.downcase)
        host = uri.host
        if (scheme == "http" || scheme == "https") && host && !host.empty?
          host_fmt = host.includes?(':') && !host.starts_with?('[') ? "[#{host}]" : host
          origin = "#{scheme}://#{host_fmt}"
          if port = uri.port
            unless (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
              origin = "#{origin}:#{port}"
            end
          end
          return origin
        end
      rescue URI::Error
      end
      raw.rstrip.rchop('/')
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
