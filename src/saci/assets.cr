{% unless flag?(:without_zlib) %}
  require "compress/gzip"
{% end %}
require "./crypto_primitives"
require "./html_escape"
require "file_utils"
require "json"
require "set"

module Saci
  # Minimal asset pipeline.
  #
  # Sources live in `src/assets/`. In development `asset_path("app.css")`
  # falls back to `/assets/app.css` for `Middleware::DevAssets`. In
  # production, `saci assets:precompile` copies them into `public/assets/`
  # under fingerprinted names plus a manifest; `saci assets:clobber`
  # removes that output.
  #
  # ```
  # Saci::Assets.asset_path("app.css") # => "/assets/app-<digest>.css"
  # Saci::Assets.asset_url("app.css", host: "cdn.example.com")
  # # => "http://cdn.example.com/assets/app-<digest>.css"
  # ```
  #
  # Manifest discovery checks `public/assets/.manifest.json`,
  # `public/assets/manifest.json`, then `manifest.json`, reloading when its
  # mtime changes. Absolute URLs and rooted paths pass through unchanged.
  module Assets
    MANIFEST_NAMES          = [".manifest.json", "manifest.json"]
    DEFAULT_PREFIX          = "/assets"
    COMPRESSIBLE_EXTENSIONS = Set{
      ".js", ".css", ".svg", ".json", ".map",
      ".txt", ".html", ".xml", ".wasm", ".ico",
    }
    PRECOMPRESS_MIN_SIZE = 1024

    private class ManifestState
      getter manifest : Hash(String, String)?
      getter mtime : Time?
      getter absent : Bool
      getter revision : UInt64

      def initialize(@manifest : Hash(String, String)? = nil, @mtime : Time? = nil, @absent : Bool = false, @revision : UInt64 = 0_u64)
      end
    end

    @@root : Atomic(String) = Atomic(String).new(Dir.current)
    @@manifest_path : Atomic(String?) = Atomic(String?).new(nil)
    @@state = Atomic(ManifestState).new(ManifestState.new)
    @@mutex = Mutex.new
    @@candidates : Tuple(String, Array(String))? = nil
    @@trusted_until = Atomic(Int64).new(0_i64)

    # In production the manifest only changes with a deploy: how long a check of
    # the file holds, instead of one for each asset on a page.
    PRODUCTION_CHECK_INTERVAL = 1.second

    # Project root used for manifest discovery. Defaults to the compile-time
    # working directory (the project root, matching `render_template`).
    def self.root : String
      @@root.get(:acquire)
    end

    def self.root=(path : String) : Nil
      @@mutex.synchronize do
        @@root.set(path, :release)
        reset_manifest_locked
      end
    end

    # Pins the manifest path (or resets discovery when nil). Clears the
    # cached manifest.
    def self.manifest_path=(path : String?) : Nil
      @@mutex.synchronize do
        @@manifest_path.set(path, :release)
        reset_manifest_locked
      end
    end

    def self.configure(root : String = Dir.current, manifest_path : String? = nil) : Nil
      @@mutex.synchronize do
        @@root.set(root, :release)
        @@manifest_path.set(manifest_path, :release)
        reset_manifest_locked
      end
    end

    # Clears cached manifest data (configuration is kept).
    def self.reset! : Nil
      @@mutex.synchronize { reset_manifest_locked }
    end

    private def self.reset_manifest_locked : Nil
      @@trusted_until.set(0_i64, :release)
      current = @@state.get(:relaxed)
      @@state.set(ManifestState.new(nil, nil, current.absent, current.revision), :release)
    end

    def self.manifest_path : String?
      if configured = @@manifest_path.get(:acquire)
        return configured
      end
      manifest_candidates.find { |candidate| File.file?(candidate) }
    end

    private def self.manifest_candidates : Array(String)
      root = @@root.get(:acquire)
      if (cached = @@candidates) && cached[0] == root
        return cached[1]
      end
      paths = MANIFEST_NAMES.map { |name| File.join(root, "public", "assets", name) }
      paths << File.join(root, "manifest.json")
      @@candidates = {root, paths}
      paths
    end

    # Loaded manifest (logical path => fingerprinted path). Empty when no
    # manifest is configured/found. Automatically refreshes on mtime change.
    def self.manifest : Hash(String, String)
      return check_manifest unless Saci.production?
      now = Time.instant.duration_since(CLOCK_START).total_milliseconds.to_i64
      if now < @@trusted_until.get(:acquire) && (cached = @@state.get(:acquire).manifest)
        return cached
      end
      manifest = check_manifest
      @@trusted_until.set(now + PRODUCTION_CHECK_INTERVAL.total_milliseconds.to_i64, :release)
      manifest
    end

    CLOCK_START = Time.instant

    private def self.check_manifest : Hash(String, String)
      path = manifest_path
      unless path && File.file?(path)
        state = @@state.get(:acquire)
        unless state.absent
          @@mutex.synchronize do
            current = @@state.get(:relaxed)
            unless current.absent
              @@state.set(ManifestState.new(current.manifest, current.mtime, true, current.revision &+ 1), :release)
            end
          end
        end
        return {} of String => String
      end
      mtime = File.info(path).modification_time
      state = @@state.get(:acquire)
      if !state.absent && (cached = state.manifest) && state.mtime == mtime
        return cached
      end
      @@mutex.synchronize do
        current = @@state.get(:relaxed)
        revision = current.revision
        absent = current.absent
        if absent
          absent = false
          revision &+= 1
        end
        if (cached = current.manifest) && current.mtime == mtime
          if absent != current.absent || revision != current.revision
            @@state.set(ManifestState.new(cached, current.mtime, absent, revision), :release)
          end
          return cached
        end
        loaded = parse_manifest(path)
        revision &+= 1
        @@state.set(ManifestState.new(loaded, mtime, false, revision), :release)
        loaded
      end
    end

    # Changes whenever the effective manifest or root changes, so render
    # caches keyed on resolved asset URLs can validate cheaply.
    def self.revision : UInt64
      manifest
      @@state.get(:acquire).revision
    end

    # Resolves a logical asset (`"app.css"`, `"images/logo.png"`) to its
    # public URL. `digest: false` always returns the logical path.
    def self.asset_path(source : String, digest : Bool = true) : String
      return source if passthrough?(source)
      key = normalize_key(source)
      if digest && (hashed = manifest[key]?)
        return hashed if hashed.starts_with?("/") || hashed.starts_with?("http://") || hashed.starts_with?("https://") || hashed.starts_with?("//")
        return "/#{hashed}" if hashed.starts_with?("assets/")
        return "#{DEFAULT_PREFIX}/#{hashed}"
      end
      return source if source.starts_with?("/")
      "#{DEFAULT_PREFIX}/#{key}"
    end

    # Absolute asset URL. `host` may include a scheme (`https://cdn`), in
    # which case `protocol`/`port` are ignored.
    def self.asset_url(source : String, *, host : String, protocol : String = "http", port : Int32? = nil) : String
      path = asset_path(source)
      return path if passthrough?(path)
      base = if host.starts_with?("http://") || host.starts_with?("https://") || host.starts_with?("//")
               host
             else
               "#{protocol}://#{host}"
             end
      if port_value = port
        base = "#{base}:#{port_value}" unless base.matches?(/:\d+\z/)
      end
      "#{base.rstrip('/')}#{path.starts_with?("/") ? path : "/#{path}"}"
    end

    # Fingerprinted filename for a file path (`"app.css"` ->
    # `"app-<sha256>.css"`). Files without an extension still work.
    def self.digest_name(path : String) : String
      base = File.basename(path)
      ext = File.extname(base)
      stem = ext.empty? ? base : base[0...-ext.size]
      digest = CryptoPrimitives::SHA256.hexdigest(File.read(path))
      "#{stem}-#{digest}#{ext}"
    end

    # Builds (and writes) a fingerprint manifest by hashing every file under
    # `source_dir` and copying it to `output_dir` under its digested name.
    # The manifest maps logical relative paths to fingerprinted paths.
    #
    # `precompile` wraps it for `saci assets:precompile`; it is plain
    # Crystal (no external shard).
    def self.build_manifest(source_dir : String, output_dir : String, manifest_name : String = ".manifest.json") : Hash(String, String)
      source = source_dir.rstrip('/')
      output = output_dir.rstrip('/')
      raise ArgumentError.new("assets source directory does not exist: #{source_dir}") unless Dir.exists?(source)
      manifest = {} of String => String
      Dir.mkdir_p(output_dir)
      separate_output = output != source
      Dir.glob(File.join(source, "**", "*")) do |file|
        next unless File.file?(file)
        next if separate_output && file.starts_with?(output + "/")
        logical = file[(source.size + 1)..]
        next if logical.empty? || logical == manifest_name || logical == ".manifest.json" || logical == "manifest.json"
        next if logical.split('/').any?(&.starts_with?("."))
        ext = File.extname(logical)
        stem = ext.empty? ? logical : logical[0...-ext.size]
        digest = CryptoPrimitives::SHA256.hexdigest(File.read(file))
        hashed = "#{stem}-#{digest}#{ext}"
        dest = File.join(output_dir, hashed)
        Dir.mkdir_p(File.dirname(dest))
        File.copy(file, dest)
        manifest[logical] = hashed
      end
      File.write(File.join(output_dir, manifest_name), manifest.to_json)
      path = File.join(output_dir, manifest_name)
      # Make the freshly built manifest active immediately (a subsequent
      # `configure(root:)` may point discovery somewhere else).
      @@mutex.synchronize do
        current = @@state.get(:relaxed)
        @@manifest_path.set(path, :release)
        @@state.set(ManifestState.new(manifest, File.info(path).modification_time, false, current.revision &+ 1), :release)
      end
      manifest
    end

    DEFAULT_SOURCE = "src/assets"
    DEFAULT_OUTPUT = "public/assets"

    # `saci assets:precompile`: rebuilds *output* from *source*. Every file
    # is written under its fingerprinted name (served by `Static` with
    # `immutable` caching) and under its plain name (for references such
    # as a CSS `url(font.woff2)` that cannot know the digest), next to the
    # manifest. Previous output is clobbered first, so removed sources do
    # not linger.
    def self.precompile(source : String = DEFAULT_SOURCE, output : String = DEFAULT_OUTPUT) : Hash(String, String)
      source_dir = File.expand_path(source)
      output_dir = File.expand_path(output)
      raise ArgumentError.new("assets source directory does not exist: #{source}") unless Dir.exists?(source_dir)
      if source_dir == output_dir || output_dir.starts_with?(source_dir + "/") || source_dir.starts_with?(output_dir + "/")
        raise ArgumentError.new("assets source (#{source}) and output (#{output}) must be separate directories")
      end
      clobber(output, source)
      manifest = build_manifest(source, output)
      manifest.each_value do |digested|
        precompress(File.join(output, digested))
      end
      manifest.each_key do |logical|
        dest = File.join(output, logical)
        Dir.mkdir_p(File.dirname(dest))
        File.copy(File.join(source, logical), dest)
        precompress(dest)
      end
      manifest
    end

    private def self.precompress(path : String) : Nil
      {% unless flag?(:without_zlib) %}
        ext = File.extname(path).downcase
        return unless COMPRESSIBLE_EXTENSIONS.includes?(ext)
        info = File.info?(path)
        return unless info && info.file? && info.size >= PRECOMPRESS_MIN_SIZE
        gz_path = "#{path}.gz"
        Compress::Gzip::Writer.open(gz_path, level: Compress::Gzip::BEST_COMPRESSION) do |gzip|
          File.open(path, "rb") do |file|
            IO.copy(file, gzip)
          end
        end
        stamp = File.info(path).modification_time
        File.utime(stamp, stamp, gz_path)
      {% end %}
    end

    # `saci assets:clobber`: deletes what `precompile` wrote to *output* —
    # the manifest, the fingerprinted files it lists and the plain copies of
    # files that exist in *source* — and prunes emptied directories. Files
    # it did not produce are left alone, so pointing it at a directory of
    # hand-written assets is harmless. Returns the number of files removed.
    def self.clobber(output : String = DEFAULT_OUTPUT, source : String = DEFAULT_SOURCE) : Int32
      removed = 0
      MANIFEST_NAMES.each do |name|
        path = File.join(output, name)
        next unless File.file?(path)
        entries = begin
          parse_manifest(path)
        rescue ArgumentError
          {} of String => String
        end
        separate = File.expand_path(output) != File.expand_path(source)
        entries.each do |logical, hashed|
          digested = File.join(output, hashed.lchop("/").lchop("assets/"))
          removed += delete_with_gz(digested)
          plain = File.join(output, logical)
          if separate && File.file?(File.join(source, logical))
            removed += delete_with_gz(plain)
          end
        end
        File.delete(path)
        removed += 1
      end
      prune_empty_dirs(output)
      reset!
      @@mutex.synchronize { @@manifest_path.set(nil, :release) }
      removed
    end

    private def self.delete_with_gz(path : String) : Int32
      removed = 0
      {path, "#{path}.gz"}.each do |candidate|
        if File.file?(candidate)
          File.delete(candidate)
          removed += 1
        end
      end
      removed
    end

    private def self.prune_empty_dirs(dir : String) : Nil
      return unless Dir.exists?(dir)
      Dir.children(dir).each do |child|
        path = File.join(dir, child)
        prune_empty_dirs(path) if File.directory?(path) && !File.symlink?(path)
      end
      Dir.delete(dir) if Dir.empty?(dir)
    rescue File::Error
    end

    def self.exists?(source : String) : Bool
      manifest.has_key?(normalize_key(source))
    end

    def self.digest_path(source : String) : String?
      manifest[normalize_key(source)]?
    end

    private def self.normalize_key(source : String) : String
      key = source
      key = key.lstrip('/') if key.starts_with?("/")
      key = key[(DEFAULT_PREFIX.size + 1)..] if key.starts_with?("#{DEFAULT_PREFIX}/")
      key
    end

    private def self.passthrough?(source : String) : Bool
      source.starts_with?("http://") || source.starts_with?("https://") ||
        source.starts_with?("//") || source.starts_with?("data:") || source.starts_with?("blob:")
    end

    private def self.parse_manifest(path : String) : Hash(String, String)
      parsed = JSON.parse(File.read(path))
      result = {} of String => String
      if hash = parsed.as_h?
        hash.each do |key, value|
          if str = value.as_s?
            result[key] = str
          elsif obj = value.as_h?
            if entry = obj["path"]?.try(&.as_s?) || obj["digest"]?.try(&.as_s?)
              result[key] = entry
            end
          end
        end
      end
      result
    rescue ex : JSON::ParseException
      raise ArgumentError.new("invalid asset manifest #{path}: #{ex.message}")
    end
  end
end
