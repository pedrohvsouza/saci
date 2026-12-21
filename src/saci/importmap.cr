require "json"
require "html"
require "./assets"

module Saci
  # Import maps for browser-native ES modules (Rails `importmap-rails`
  # equivalent), without npm or a bundler.
  #
  # ```
  # Saci::Importmap.draw do |map|
  #   map.pin "application", to: "app/javascript/application.js", preload: true
  #   map.pin "@hotwired/turbo", to: "vendor/javascript/turbo.js"
  #   map.pin_all_from "app/javascript/controllers", under: "controllers"
  # end
  #
  # Saci::Importmap.write("config/importmap.json")
  # # in a layout:
  # <%= importmap_tags %>
  # ```
  #
  # Pins are resolved through `Saci::Assets`, so a fingerprinted asset
  # manifest turns `app/javascript/application.js` into
  # `/assets/application-<digest>.js`. Known module roots are stripped while
  # resolving (`app/javascript`, `vendor/javascript`, `app/assets/javascripts`,
  # `app/assets/builds`, `public`); paths that do not match a root are kept
  # relative and served under `/assets/`.
  #
  # Inline JSON is escaped for a `<script>` element (`</` becomes `<\/`), so
  # pin names/paths containing `</script>` cannot break out. `pin_all_from`
  # scans `*.js` recursively at draw time; a missing directory is a no-op.
  class Importmap
    MODULE_ROOTS = [
      "app/javascript",
      "vendor/javascript",
      "app/assets/javascripts",
      "app/assets/builds",
      "public",
    ]

    EMPTY_GROUPS = [] of Symbol

    # One import-map entry. `to` may be a project-relative source path, an
    # `/assets/...` URL, or an absolute/CDN URL.
    struct Pin
      getter name : String
      getter to : String?
      getter preload : Bool
      getter group : Symbol

      def initialize(@name : String, @to : String? = nil, @preload : Bool = false, @group : Symbol = :default)
        raise ArgumentError.new("importmap pin name cannot be empty") if @name.empty?
      end

      def ==(other : Pin) : Bool
        @name == other.name && @to == other.to && @preload == other.preload && @group == other.group
      end

      # The source string used when resolving this pin.
      def target : String
        @to || "#{@name}.js"
      end

      def resolved_path : String
        Importmap.resolve(self)
      end
    end

    # Mutable manifest built by the DSL. Pin names are unique: pinning the
    # same name twice replaces the earlier entry (last one wins).
    class Manifest
      getter pins : Array(Pin) = [] of Pin

      private struct CachedRender
        getter pins : Array(Pin)
        getter assets_revision : UInt64
        getter assets_root : String
        getter json : String
        getter escaped_json : String
        getter preload_urls : Array(String)
        getter tags_preload : String
        getter tags_no_preload : String

        def initialize(@pins, @assets_revision, @assets_root, @json, @escaped_json, @preload_urls, @tags_preload, @tags_no_preload)
        end
      end

      private class RenderCache
        getter all : CachedRender?
        getter groups : Hash(Array(Symbol), CachedRender)

        def initialize(@all : CachedRender? = nil, @groups : Hash(Array(Symbol), CachedRender) = {} of Array(Symbol) => CachedRender)
        end
      end

      @render_cache = Atomic(RenderCache).new(RenderCache.new)
      @render_mutex = Mutex.new

      def pin(name : String, to : String? = nil, preload : Bool = false, group : Symbol = :default) : Pin
        @pins.reject! { |existing| existing.name == name }
        entry = Pin.new(name, to, preload, group)
        @pins << entry
        entry
      end

      # Pins every `.js` file under `dir` recursively. `under` prefixes the
      # logical names (`controllers/hello_controller`) and `to` optionally
      # prefixes the source path used for resolution. When the source
      # directory is not on disk (a release binary), pins are read from the
      # precompiled asset manifest instead. Returns `self` so calls can be
      # chained.
      def pin_all_from(dir : String, under : String? = nil, to : String? = nil, preload : Bool = false, group : Symbol = :default) : self
        stripped = dir.rstrip('/')
        relative_dir = Importmap.relative_to_root(stripped)
        root = stripped.starts_with?("/") ? stripped : File.join(Assets.root, relative_dir)
        if Dir.exists?(root)
          Dir.glob(File.join(root, "**", "*.js")).sort.each do |file|
            next unless File.file?(file)
            relative = file[(root.size + 1)..]
            next if relative.empty? || relative.starts_with?(".")

            source = if target_prefix = to.try(&.rstrip('/'))
                       target_prefix.empty? ? relative : "#{target_prefix}/#{relative}"
                     else
                       Importmap.relative_to_root(file)
                     end
            pin_js(relative, source, under, preload, group)
          end
        else
          pin_all_from_manifest(relative_dir, under, to, preload, group)
        end
        self
      end

      private def pin_all_from_manifest(relative_dir : String, under : String?, to : String?, preload : Bool, group : Symbol) : Nil
        dir_key = if target_prefix = to.try(&.rstrip('/'))
                    target_prefix.sub(/\A\.\//, "").lstrip('/')
                  else
                    key = relative_dir.sub(/\A\.\//, "")
                    Importmap::MODULE_ROOTS.each do |module_root|
                      prefix = "#{module_root}/"
                      if key.starts_with?(prefix)
                        key = key[prefix.size..]
                        break
                      end
                    end
                    key.lstrip('/')
                  end
        key_prefix = dir_key.rstrip('/')
        key_prefix = "#{key_prefix}/" unless key_prefix.empty?
        source_prefix = relative_dir.rstrip('/')

        Assets.manifest.keys.sort.each do |asset_key|
          next unless asset_key.ends_with?(".js")
          next unless asset_key.starts_with?(key_prefix)
          relative = asset_key[key_prefix.size..]
          next if relative.empty? || relative.split('/').any?(&.starts_with?("."))

          source = if target_prefix = to.try(&.rstrip('/'))
                     target_prefix.empty? ? relative : "#{target_prefix}/#{relative}"
                   else
                     source_prefix.empty? ? relative : "#{source_prefix}/#{relative}"
                   end
          pin_js(relative, source, under, preload, group)
        end
      end

      private def pin_js(relative : String, source : String, under : String?, preload : Bool, group : Symbol) : Nil
        name = relative[0...-3]
        return if name.empty?
        if prefix = under.try(&.strip('/'))
          name = "#{prefix}/#{name}" unless prefix.empty?
        end
        pin(name, to: source, preload: preload, group: group)
      end

      def empty? : Bool
        @pins.empty?
      end

      def pins_for(groups : Enumerable(Symbol) = EMPTY_GROUPS) : Array(Pin)
        @pins.select { |entry| entry.group == :default || groups.includes?(entry.group) }
      end

      def imports(*, groups : Enumerable(Symbol)? = nil) : Hash(String, String)
        entries = groups ? pins_for(groups) : @pins
        result = {} of String => String
        entries.each { |entry| result[entry.name] = Importmap.resolve(entry) }
        result
      end

      def preloads(*, groups : Enumerable(Symbol)? = nil) : Array(Pin)
        entries = groups ? pins_for(groups) : @pins
        entries.select(&.preload)
      end

      def to_json(*, groups : Enumerable(Symbol)? = nil) : String
        fetch_render(groups).json
      end

      # :nodoc:
      def render_data(*, groups : Enumerable(Symbol)) : {String, Array(String)}
        entry = fetch_render(groups)
        {entry.escaped_json, entry.preload_urls}
      end

      # :nodoc:
      def render_cached_tags(*, groups : Enumerable(Symbol), preload : Bool, nonce : String?) : String?
        return nil if nonce && !nonce.empty?
        entry = fetch_render(groups)
        preload ? entry.tags_preload : entry.tags_no_preload
      end

      private def fetch_render(groups : Enumerable(Symbol)?) : CachedRender
        if entry = cached_render(groups)
          return entry
        end
        @render_mutex.synchronize do
          if entry = cached_render(groups)
            return entry
          end
          revision = Assets.revision
          root = Assets.root
          if groups.nil?
            entry = build_render(nil, revision, root)
            publish_render(entry, nil)
          else
            key = groups.is_a?(Array(Symbol)) ? groups : groups.to_a
            entry = build_render(groups, revision, root)
            publish_render(entry, key)
          end
          entry
        end
      end

      private def cached_render(groups : Enumerable(Symbol)?) : CachedRender?
        revision = Assets.revision
        root = Assets.root
        snapshot = @render_cache.get(:acquire)
        if groups.nil?
          if entry = snapshot.all
            return entry if entry.assets_revision == revision && entry.assets_root == root && entry.pins == @pins
          end
        else
          key = groups.is_a?(Array(Symbol)) ? groups : groups.to_a
          if entry = snapshot.groups[key]?
            return entry if entry.assets_revision == revision && entry.assets_root == root && entry.pins == @pins
          end
        end
        nil
      end

      private def publish_render(entry : CachedRender, key : Array(Symbol)?) : Nil
        current = @render_cache.get(:relaxed)
        if key.nil?
          @render_cache.set(RenderCache.new(entry, current.groups), :release)
        else
          groups = current.groups.dup
          groups[key.dup] = entry
          @render_cache.set(RenderCache.new(current.all, groups), :release)
        end
      end

      private def build_render(groups : Enumerable(Symbol)?, revision : UInt64, root : String) : CachedRender
        entries = groups ? pins_for(groups) : @pins
        resolved = entries.map { |entry| {entry.name, Importmap.resolve(entry), entry.preload} }
        json = JSON.build do |json|
          json.object do
            json.field "imports" do
              json.object do
                resolved.each do |item|
                  json.field item[0], item[1]
                end
              end
            end
          end
        end
        escaped = Importmap.escape_json_for_script(json)
        preload_urls = [] of String
        resolved.each do |item|
          preload_urls << item[1] if item[2]
        end
        tags_preload = Importmap.render_tags(escaped, preload_urls, true, nil)
        tags_no_preload = Importmap.render_tags(escaped, preload_urls, false, nil)
        CachedRender.new(@pins.dup, revision, root, json, escaped, preload_urls, tags_preload, tags_no_preload)
      end
    end

    @@default : Atomic(Manifest) = Atomic(Manifest).new(Manifest.new)

    # Process-wide manifest used by `importmap_tags` and the CLI.
    def self.default : Manifest
      @@default.get(:acquire)
    end

    def self.reset! : Manifest
      @@default.set(Manifest.new, :release)
    end

    # Replaces the default manifest with a freshly drawn one.
    def self.draw(& : Manifest ->) : Manifest
      manifest = Manifest.new
      yield manifest
      @@default.set(manifest, :release)
      manifest
    end

    def self.pin(name : String, to : String? = nil, preload : Bool = false, group : Symbol = :default) : Pin
      default.pin(name, to: to, preload: preload, group: group)
    end

    def self.pin_all_from(dir : String, under : String? = nil, to : String? = nil, preload : Bool = false, group : Symbol = :default) : Manifest
      default.pin_all_from(dir, under: under, to: to, preload: preload, group: group)
    end

    def self.to_json : String
      default.to_json
    end

    # Writes `config/importmap.json` (or the given path) and returns the path.
    # The file is standard `{"imports": {...}}` JSON with a trailing newline.
    def self.write(path : String = "config/importmap.json", manifest : Manifest = default) : String
      dir = File.dirname(path)
      Dir.mkdir_p(dir) unless dir == "." || dir.empty?
      File.write(path, "#{manifest.to_json}\n")
      path
    end

    # Resolves one pin to its public URL. Passthrough URLs and explicit
    # rooted paths are left alone unless an `/assets/...` manifest entry
    # provides a fingerprinted name.
    def self.resolve(pin : Pin) : String
      resolve_source(pin.target)
    end

    def self.resolve_source(source : String) : String
      return source if passthrough?(source)

      if source.starts_with?("/")
        key = normalize_asset_key(source)
        return Assets.asset_path(key) if key && Assets.exists?(key)
        return source
      end

      normalized = relative_to_root(source.sub(/\A\.\//, ""))
      relative = relative_key(normalized)
      [relative, normalized, File.basename(relative)].uniq.each do |candidate|
        return Assets.asset_path(candidate) if Assets.exists?(candidate)
      end

      Assets.asset_path(relative)
    end

    # `<script type="importmap">` plus optional modulepreload links. JSON is
    # escaped for inline use; preload hrefs are HTML-escaped. An import map
    # is an inline script as far as CSP goes, so a policy without
    # `'unsafe-inline'` needs `script-src 'self' 'nonce'` and `nonce:` (the
    # controller helper passes the request's nonce when the policy uses
    # one); the preload links carry it too, as in Rails.
    def self.importmap_tags(manifest : Manifest = default, preload : Bool = true, *, groups : Enumerable(Symbol) = EMPTY_GROUPS, nonce : String? = nil) : String
      if tags = manifest.render_cached_tags(groups: groups, preload: preload, nonce: nonce)
        return tags
      end
      data = manifest.render_data(groups: groups)
      render_tags(data[0], data[1], preload, nonce)
    end

    # :nodoc:
    def self.render_tags(json : String, urls : Array(String), preload : Bool, nonce : String?) : String
      nonce_bytes = nonce && !nonce.empty? ? nonce.bytesize + 9 : 0
      capacity = 34 + json.bytesize + nonce_bytes
      if preload
        urls.each { |url| capacity += 35 + url.bytesize + nonce_bytes }
      end
      String.build(capacity) do |io|
        io << %(<script type="importmap")
        Saci.nonce_attribute(io, nonce)
        io << '>'
        io << json
        io << %(</script>)
        if preload
          urls.each do |url|
            io << %(\n<link rel="modulepreload" href=")
            HTML.escape(url, io)
            io << '"'
            Saci.nonce_attribute(io, nonce)
            io << '>'
          end
        end
      end
    end

    # Prevents a JSON string from terminating the surrounding `<script>`.
    def self.escape_json_for_script(json : String) : String
      return json unless json.includes?("</") || json.includes?("<!--") || json.includes?("\u2028") || json.includes?("\u2029")
      json.gsub("</", "<\\/")
        .gsub("<!--", "<\\u0021--")
        .gsub("\u2028", "\\u2028")
        .gsub("\u2029", "\\u2029")
    end

    # Absolute filesystem paths under the project root become root-relative.
    def self.relative_to_root(path : String) : String
      root = Assets.root.rstrip('/')
      return path unless path.starts_with?("#{root}/")
      path[(root.size + 1)..]
    end

    private def self.relative_key(path : String) : String
      MODULE_ROOTS.each do |root|
        prefix = "#{root}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end

    private def self.normalize_asset_key(path : String) : String?
      key = path.lstrip('/')
      prefix = "#{Assets::DEFAULT_PREFIX.lstrip('/')}/"
      key = key[prefix.size..] if key.starts_with?(prefix)
      key.empty? ? nil : key
    end

    private def self.passthrough?(source : String) : Bool
      source.starts_with?("http://") || source.starts_with?("https://") ||
        source.starts_with?("//") || source.starts_with?("data:") ||
        source.starts_with?("blob:")
    end
  end
end
