require "json"
require "html"
require "./framework_assets"

module Saci
  # Minimal Stimulus-compatible controller layer (G71), vendored without npm.
  #
  # ```
  # Saci::Stimulus.draw do |map|
  #   map.controller "hello", path: "controllers/hello_controller"
  # end
  #
  # # layout
  # <%= stimulus_tags %>
  # # data-controller="hello"
  # # data-action="click->hello#greet"
  # # data-hello-target="name"
  # # data-hello-url-value="/greet"
  # ```
  #
  # The loader resolves unregistered identifiers through
  # `window.__SACI_STIMULUS_MODULES__` using dynamic `import()` (so it works
  # with `Saci::Importmap`), or explicit classes registered with
  # `window.SaciStimulus.register("hello", class extends SaciStimulus.Controller {...})`.
  #
  # The loader is an external, fingerprinted file served by Saci
  # (`/saci/stimulus-<sha256>.js`, see `Saci::FrameworkAssets`); the module
  # manifest travels in a `<script type="application/json"
  # data-stimulus-modules>` data block, which CSP does not treat as a
  # script. Module scripts run in document order, so app modules placed
  # after `stimulus_tags` see `window.SaciStimulus`. `inline: true` embeds
  # the loader and manifest in one inline module script instead; `nonce:`
  # adds a CSP nonce to the script tag (the controller helper passes the
  # request's nonce whenever the response's policy uses one).
  #
  # Implemented subset: `data-controller` scanning, `data-action` event
  # binding (including `.prevent`/`.stop`/`.self`/`.once`/`.capture` and
  # basic key filters), `this.targets.find/findAll/has`, and
  # `this.values.get/has/set`. Morphing, outlets, classes and CSS classes
  # APIs are intentionally out of scope.
  module Stimulus
    JS = {{ read_file("#{__DIR__}/assets/stimulus.js") }}

    EMPTY_GROUPS = [] of Symbol

    # One identifier -> ES module specifier entry from the manifest.
    struct ControllerEntry
      getter identifier : String
      getter path : String?
      getter group : Symbol
      getter module_path : String

      def initialize(identifier : String, @path : String? = nil, @group : Symbol = :default)
        @identifier = Stimulus.normalize_identifier(identifier)
        raise ArgumentError.new("stimulus controller identifier cannot be empty") if @identifier.empty?
        @module_path = @path || "controllers/#{@identifier.gsub("--", "/").gsub('-', '_')}_controller"
      end

      def ==(other : ControllerEntry) : Bool
        @identifier == other.identifier && @path == other.path && @group == other.group && @module_path == other.module_path
      end
    end

    class Manifest
      getter controllers : Array(ControllerEntry) = [] of ControllerEntry

      private struct CachedRender
        getter controllers : Array(ControllerEntry)
        getter modules_json : String
        getter names : String
        getter tags_external : String

        def initialize(@controllers, @modules_json, @names, @tags_external)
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

      def controller(identifier : String, path : String? = nil, group : Symbol = :default) : ControllerEntry
        normalized = Stimulus.normalize_identifier(identifier)
        raise ArgumentError.new("stimulus controller identifier cannot be empty") if normalized.empty?
        @controllers.reject! { |entry| entry.identifier == normalized }
        entry = ControllerEntry.new(normalized, path, group)
        @controllers << entry
        entry
      end

      def stimulus_controllers : Array(ControllerEntry)
        @controllers
      end

      def controllers_for(groups : Enumerable(Symbol) = EMPTY_GROUPS) : Array(ControllerEntry)
        @controllers.select { |entry| entry.group == :default || groups.includes?(entry.group) }
      end

      def empty? : Bool
        @controllers.empty?
      end

      def to_h(*, groups : Enumerable(Symbol)? = nil) : Hash(String, String)
        entries = groups ? controllers_for(groups) : @controllers
        result = {} of String => String
        entries.each { |entry| result[entry.identifier] = entry.module_path }
        result
      end

      # :nodoc:
      def render_data(*, groups : Enumerable(Symbol)) : {String, String}
        entry = fetch_render(groups)
        {entry.modules_json, entry.names}
      end

      # :nodoc:
      def render_cached_tags(*, groups : Enumerable(Symbol), inline : Bool, nonce : String?) : String?
        return nil if inline || (nonce && !nonce.empty?)
        entry = fetch_render(groups)
        entry.tags_external
      end

      private def fetch_render(groups : Enumerable(Symbol)?) : CachedRender
        if entry = cached_render(groups)
          return entry
        end
        @render_mutex.synchronize do
          if entry = cached_render(groups)
            return entry
          end
          if groups.nil?
            entry = build_render(nil)
            publish_render(entry, nil)
          else
            key = groups.is_a?(Array(Symbol)) ? groups : groups.to_a
            entry = build_render(groups)
            publish_render(entry, key)
          end
          entry
        end
      end

      private def cached_render(groups : Enumerable(Symbol)?) : CachedRender?
        snapshot = @render_cache.get(:acquire)
        if groups.nil?
          if entry = snapshot.all
            return entry if entry.controllers == @controllers
          end
        else
          key = groups.is_a?(Array(Symbol)) ? groups : groups.to_a
          if entry = snapshot.groups[key]?
            return entry if entry.controllers == @controllers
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

      private def build_render(groups : Enumerable(Symbol)?) : CachedRender
        entries = groups ? controllers_for(groups) : @controllers
        json = JSON.build do |json|
          json.object do
            entries.each { |entry| json.field entry.identifier, entry.module_path }
          end
        end
        escaped = Stimulus.escape_json_for_script(json)
        names = String.build do |io|
          entries.each_with_index do |entry, index|
            io << ' ' if index > 0
            io << entry.identifier
          end
        end
        CachedRender.new(@controllers.dup, escaped, names, Stimulus.render_tags(escaped, names, false, nil))
      end
    end

    @@default : Atomic(Manifest) = Atomic(Manifest).new(Manifest.new)

    def self.default : Manifest
      @@default.get(:acquire)
    end

    def self.manifest : Manifest
      default
    end

    def self.reset! : Manifest
      @@default.set(Manifest.new, :release)
    end

    def self.draw(& : Manifest ->) : Manifest
      manifest = Manifest.new
      yield manifest
      @@default.set(manifest, :release)
      manifest
    end

    def self.controller(identifier : String, path : String? = nil, group : Symbol = :default) : ControllerEntry
      default.controller(identifier, path, group)
    end

    # Convenience alias for the manifest contents.
    def self.stimulus_controllers : Array(ControllerEntry)
      default.stimulus_controllers
    end

    # Meta marker, the module manifest and the loader module script. Module
    # specifiers are passed as escaped JSON; the loader JSON parses
    # `data-*-value` attributes.
    def self.stimulus_tags(manifest : Manifest = default, *, groups : Enumerable(Symbol) = EMPTY_GROUPS, nonce : String? = nil, inline : Bool = false) : String
      if tags = manifest.render_cached_tags(groups: groups, inline: inline, nonce: nonce)
        return tags
      end
      data = manifest.render_data(groups: groups)
      render_tags(data[0], data[1], inline, nonce)
    end

    # :nodoc:
    def self.render_tags(modules_json : String, names : String, inline : Bool, nonce : String?) : String
      nonce_bytes = nonce && !nonce.empty? ? nonce.bytesize + 9 : 0
      capacity = 45 + names.bytesize + nonce_bytes
      capacity += if inline
                    36 + 1 + 35 + modules_json.bytesize + 2 + JS.bytesize + 9
                  else
                    55 + modules_json.bytesize + 9 + 28 + FrameworkAssets.stimulus.path.bytesize + 15 + 10
                  end

      String.build(capacity) do |io|
        io << %(<meta name="stimulus-controllers" content=")
        HTML.escape(names, io)
        io << %(">)
        if inline
          io << %(\n<script type="module" data-stimulus)
          Saci.nonce_attribute(io, nonce)
          io << '>'
          io << %(window.__SACI_STIMULUS_MODULES__ = ) << modules_json << ";\n"
          io << JS
          io << %(</script>)
        else
          io << %(\n<script type="application/json" data-stimulus-modules>) << modules_json << %(</script>)
          io << %(\n<script type="module" src=") << FrameworkAssets.stimulus.path << %(" data-stimulus)
          Saci.nonce_attribute(io, nonce)
          io << %(></script>)
        end
      end
    end

    # JS template for `saci generate stimulus_controller NAME`. Returns the
    # source string; the CLI command decides where to write it.
    def self.controller_template(name : String, actions : Array(String) = ["greet"]) : String
      identifier = identifier_for(name)
      file_path = identifier.gsub("--", "/").gsub('-', '_')
      String.build do |io|
        io << "// app/javascript/controllers/#{file_path}_controller.js\n"
        io << "// data-controller=\"#{identifier}\"\n"
        io << "// data-action=\"click->#{identifier}##{actions.first? || "greet"}\"\n"
        io << "export default class extends window.SaciStimulus.Controller {\n"
        io << "  connect() {\n"
        io << "  }\n\n"
        io << "  disconnect() {\n"
        io << "  }\n"
        actions.each do |action|
          io << "\n  #{method_name(action)}(event) {\n"
          io << "    // this.targets.find(\"name\")\n"
          io << "    // this.values.get(\"url\")\n"
          io << "  }\n"
        end
        io << "}\n"
      end
    end

    def self.stimulus_controller(name : String, actions : Array(String) = ["greet"]) : String
      controller_template(name, actions)
    end

    # "HelloController" / "hello_controller" / "hello" => "hello";
    # subdirectories become `--` and underscores become `-`.
    def self.identifier_for(name : String) : String
      base = name.strip
      base = base.sub(/_controller$/, "").sub(/Controller$/, "")
      normalize_identifier(base)
    end

    def self.normalize_identifier(name : String) : String
      name.strip.split(%r{/|--}).map do |part|
        part = part.gsub(/([a-z0-9])([A-Z])/) { |_, match| "#{match[1]}_#{match[2]}" }
        part.gsub(/[^A-Za-z0-9]+/, "_").downcase.gsub('_', '-').strip('-')
      end.reject(&.empty?).join("--")
    end

    private def self.method_name(action : String) : String
      cleaned = action.strip.gsub(/[^A-Za-z0-9_]+/, "_")
      cleaned = "action" if cleaned.empty?
      cleaned
    end

    # :nodoc:
    def self.escape_json_for_script(json : String) : String
      return json unless json.includes?("</") || json.includes?("<!--") || json.includes?("\u2028") || json.includes?("\u2029")
      json.gsub("</", "<\\/")
        .gsub("<!--", "<\\u0021--")
        .gsub("\u2028", "\\u2028")
        .gsub("\u2029", "\\u2029")
    end
  end

  module CLI
    module Generate
      def self.stimulus_controller(name : String, actions : Array(String) = ["greet"]) : String
        Stimulus.controller_template(name, actions)
      end
    end
  end
end
