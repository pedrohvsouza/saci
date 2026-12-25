require "uri"
require "../http_range"
require "../mime_types"
require "./compression"

module Saci
  module Middleware
    # Serves files from a public root.
    #
    # ```
    # Saci.configure do |config|
    #   config.public_file_server.enabled = true
    #   config.public_file_server.root = "public"
    #   config.public_file_server.cache_control = "public, max-age=86400"
    #   config.public_file_server.headers["X-Content-Type-Options"] = "nosniff"
    # end
    # ```
    #
    # Safety properties:
    # * only `GET`/`HEAD` are considered; everything else falls through;
    # * percent-encoded paths are decoded up to three times and rejected if a
    #   `..` segment, a backslash, a NUL byte or a dotfile appears;
    # * the resolved file is checked against the expanded public root, including
    #   symlink resolution, so a symlink cannot escape it unless its target is
    #   inside one of `Settings#extra_roots`;
    # * missing files fall through to the router (which renders its 404);
    #   traversal/dotfile attempts return `404` directly and never touch disk
    #   outside the root.
    #
    # Responses carry a strong `ETag`, `Last-Modified`, `Accept-Ranges` and
    # `Cache-Control` (when configured), answer `If-None-Match` /
    # `If-Modified-Since` with `304 Not Modified` and single byte ranges with
    # `206 Partial Content` (see `Saci::HTTPRange`), so range readers such as
    # PMTiles work against files in the public root. Content types come from
    # `Saci::MimeTypes`.
    #
    # When `<file>.gz` exists and is not older than `<file>` (as written by
    # `saci assets:precompile`), gzip-accepting `GET`/`HEAD` requests get that
    # precompressed file with `Content-Encoding: gzip`, the original's
    # `Content-Type`, a distinct strong `ETag` and `Vary: Accept-Encoding`.
    # Requests with `Range` always get the identity file.
    #
    # Unless `cache_control` is set explicitly, development and test send
    # `no-cache` (the browser revalidates every time, which the validators
    # above make cheap, so edits show up on reload) and other environments
    # `public, max-age=3600`. Fingerprinted files (`app-<sha256>.css`, as
    # written by `saci assets:precompile`) never change, so they get
    # `digest_cache_control` (`public, max-age=31536000, immutable`).
    # `digest_pattern` decides which file names count as fingerprinted (for
    # tiles or data files named with a shorter hash, for instance).
    class Static
      include HTTP::Handler
      include Conditional

      class Settings
        property enabled : Bool = true
        property root : String = "public"
        property headers : Hash(String, String) = {} of String => String
        # For files whose name carries a SHA-256 digest; nil falls back to
        # `cache_control`.
        property digest_cache_control : String? = "public, max-age=31536000, immutable"
        @digest_pattern : Regex? = nil

        def digest_pattern : Regex
          @digest_pattern ||= DIGEST_FILENAME
        end

        def digest_pattern=(value : Regex) : Regex
          @digest_pattern = value
        end

        def custom_digest_pattern : Regex?
          @digest_pattern
        end

        property index_files : Array(String) = ["index.html"]
        # Directories outside `root` that symlink targets may resolve into
        # (for example generated map tiles kept on another disk). Anything
        # outside `root` and these directories is refused.
        property extra_roots : Array(String) = [] of String
        # How long the root's existence and its top-level entries are
        # remembered. Requests whose first path segment is not one of those
        # entries (e.g. `/api/...`) skip the filesystem entirely instead of
        # paying several stat calls each. Zero re-reads on every request.
        property entry_cache_ttl : Time::Span = 1.second
        # Optional compression settings: when enabled, compressible files
        # without a `.gz` sibling are gzipped once into memory on the first
        # gzip request (used by `DevAssets`).
        property memory_gzip : Compression::Settings? = nil

        @cache_control : String? = nil
        @cache_control_set = false

        def initialize
        end

        # Explicit value, or the per-environment default (see class docs).
        # nil sends no `Cache-Control` header.
        def cache_control : String?
          return @cache_control if @cache_control_set
          Saci.development? || Saci.test? ? "no-cache" : "public, max-age=3600"
        end

        def cache_control=(value : String?) : String?
          @cache_control_set = true
          @cache_control = value
        end
      end

      DIGEST_FILENAME = /-[0-9a-f]{64}(\.[^\/]+)?\z/

      # True for `name-<64 hex>.ext` (a `Saci::Assets` fingerprint).
      def self.digested?(path : String | Path) : Bool
        base = File.basename(path.to_s)
        dot = base.rindex('.')
        stem = dot ? base[0...dot] : base
        return false if stem.bytesize < 65
        return false unless stem.byte_at(stem.bytesize - 65) == 45_u8 # '-'
        i = stem.bytesize - 64
        while i < stem.bytesize
          b = stem.byte_at(i)
          return false unless (48_u8 <= b <= 57_u8) || (97_u8 <= b <= 102_u8)
          i += 1
        end
        true
      end

      EMPTY_MEMORY_GZIP = {} of String => MemoryGzip

      @entries : Set(String)? = nil
      @entries_at : Time::Instant? = nil
      @entries_root : String? = nil
      @entries_mutex = Mutex.new
      @expanded_root : Path? = nil
      @expanded_root_source : String? = nil
      @memory_gzip_cache = Atomic(Hash(String, MemoryGzip)).new(EMPTY_MEMORY_GZIP)
      @memory_gzip_mutex = Mutex.new

      private class MemoryGzip
        getter mtime : Time
        getter size : Int64
        getter body : String
        getter body_size : Int64
        getter etag : String
        getter last_modified : String
        getter content_type : String

        def initialize(@mtime : Time, @size : Int64, @body : String, @body_size : Int64,
                       @etag : String, @last_modified : String, @content_type : String)
        end
      end

      # Defers a small in-memory body until the response closes (preserving
      # the normal buffered-response header timing) and then writes it
      # unbuffered, avoiding `IO::Buffered`'s 32 KiB output buffer allocation.
      private class DeferredBodyOutput < IO
        @committed = false
        @closed = false
        @extra : IO::Memory? = nil

        def initialize(@inner : HTTP::Server::Response::Output, @body : String, @offset : Int32, @length : Int32)
        end

        def read(slice : Bytes) : Int32
          raise IO::Error.new("response body is write-only")
        end

        def write(slice : Bytes) : Nil
          return if slice.empty?
          if @committed
            @inner.write(slice)
          else
            (@extra ||= IO::Memory.new).write(slice)
          end
        end

        def flush : Nil
          commit
          @inner.flush
        end

        def closed? : Bool
          @closed
        end

        def close : Nil
          return if @closed
          @closed = true
          commit
          @inner.close
        end

        private def commit : Nil
          return if @committed
          @committed = true
          @inner.sync = true
          @inner.write(@body.to_slice[@offset, @length]) if @length > 0
          if extra = @extra
            extra.rewind
            IO.copy(extra, @inner)
          end
        end
      end

      def initialize(@config : Configuration)
        @settings = nil
      end

      def initialize(root : String, cache_control : String? = "public, max-age=3600", extra_roots : Array(String)? = nil)
        @config = nil
        @settings = Settings.new
        @settings.not_nil!.root = root
        @settings.not_nil!.cache_control = cache_control
        @settings.not_nil!.extra_roots = extra_roots if extra_roots
      end

      def settings : Settings
        @settings || @config.not_nil!.public_file_server
      end

      # GET routes without parameters that a file under the root answers
      # first, as "pattern => file" pairs (the router never sees them).
      def shadowed_routes(routes : Enumerable(Router::Route)) : Array({String, String})
        return [] of {String, String} unless settings.enabled && Dir.exists?(settings.root)
        root = Path.new(settings.root).expand
        routes.compact_map do |route|
          next unless route.http_method == "GET"
          pattern = route.pattern
          next if pattern.includes?(':') || pattern.includes?('*') || pattern.includes?('(')
          file = root
          pattern.split('/').reject(&.empty?).each { |segment| file = file.join(segment) }
          next unless (found = directory_index(file)) && File.file?(found)
          {pattern, Path.new(settings.root).join(found.relative_to(root)).to_s}
        end.uniq
      end

      def enabled? : Bool
        settings.enabled && !top_level_entries.nil?
      end

      # Names directly under the root (nil when the root does not exist),
      # cached for `entry_cache_ttl`.
      private def top_level_entries : Set(String)?
        root = settings.root
        ttl = settings.entry_cache_ttl
        now = Time.instant
        @entries_mutex.synchronize do
          if ttl > Time::Span.zero && @entries_root == root && (at = @entries_at) && now - at < ttl
            return @entries
          end
          entries = Dir.exists?(root) ? Dir.children(root).to_set : nil
          @entries, @entries_at, @entries_root = entries, now, root
          entries
        end
      rescue File::Error
        nil
      end

      def call(context : HTTP::Server::Context) : Nil
        return call_next(context) unless settings.enabled
        request = context.request
        return call_next(context) unless request.method.in?("GET", "HEAD")
        return call_next(context) unless entries = top_level_entries
        call_next(context) unless try_serve(context, request.path || "/", entries)
      end

      # Serves *raw_path* (URL path, still percent-encoded) relative to the
      # root. Returns false when no file matches (the caller falls through);
      # true when it responded, including the `404` for unsafe paths.
      # `entries` (the root's top-level names) short-circuits misses; nil
      # skips that check.
      def try_serve(context : HTTP::Server::Context, raw_path : String, entries : Set(String)? = nil) : Bool
        decoded = decode_path(raw_path)
        if decoded.nil? || unsafe_path?(decoded)
          Middleware.respond_text(context.response, 404, "Not Found")
          return true
        end

        segments = decoded.to_slice
        size = segments.size
        first_start = -1
        first_end = -1
        i = 0
        start = 0
        while i <= size
          if i == size || segments[i] == 47_u8
            if i > start && first_start < 0
              first_start = start
              first_end = i
            end
            start = i + 1
          end
          i += 1
        end
        if known = entries
          if first_start >= 0
            return false unless known.includes?(decoded.byte_slice(first_start, first_end - first_start))
          else
            return false unless settings.index_files.any? { |name| known.includes?(name) }
          end
        end
        root = expanded_root
        root_string = root.to_s
        file = Path.new(String.build(root_string.bytesize + size + 1) do |io|
          io << root_string
          root_ends = root_string.ends_with?('/')
          written = false
          i = 0
          start = 0
          while i <= size
            if i == size || segments[i] == 47_u8
              if i > start
                if written
                  io << '/'
                else
                  io << '/' unless root_ends
                  written = true
                end
                io.write(segments[start, i - start])
              end
              start = i + 1
            end
            i += 1
          end
        end)

        resolved = resolve_file(file)
        return false unless resolved
        file, info = resolved
        unless within_root?(root, file)
          log_refused(root, file) if Saci.development?
          return false
        end

        serve(context, root, file, info)
        true
      end

      private def resolve_file(path : Path) : {Path, File::Info}?
        info = File.info?(path)
        return nil unless info
        if info.directory?
          settings.index_files.each do |name|
            candidate = path.join(name)
            if candidate_info = File.info?(candidate)
              return {candidate, candidate_info} if candidate_info.file?
            end
          end
          return nil
        end
        return nil unless info.file?
        {path, info}
      end

      private def serve(context : HTTP::Server::Context, root : Path, file : Path, info : File::Info) : Nil
        response = context.response
        request = context.request
        last_modified = info.modification_time
        gz = gzip_variant(root, file, info)
        accepts_gzip = !request.headers.has_key?("Range") && Compression.accepts_gzip?(request)
        memory_entry = accepts_gzip && gz.nil? ? memory_gzip_variant(file, info) : nil
        # Range requests always use the identity representation.
        gzip_representation = (gz && accepts_gzip) ? gz : nil
        if gz || memory_entry
          add_vary(response, "Accept-Encoding")
        end

        content_type : String? = nil
        last_modified_header : String
        if gzip_representation
          gz_path, gz_info = gzip_representation
          body = gz_path
          body_size = gz_info.size
          etag = format_etag(gz_info, "-gzip")
          last_modified_header = HTTP.format_time(last_modified)
          response.headers["Content-Encoding"] = "gzip"
        elsif compressed = memory_entry
          body = nil
          body_size = compressed.body_size
          etag = compressed.etag
          last_modified_header = compressed.last_modified
          content_type = compressed.content_type
          response.headers["Content-Encoding"] = "gzip"
        else
          body = file.to_s
          body_size = info.size
          etag = format_etag(info)
          last_modified_header = HTTP.format_time(last_modified)
        end

        response.headers["ETag"] = etag
        response.headers["Last-Modified"] = last_modified_header
        file_string = file.to_s
        digested = if custom = settings.custom_digest_pattern
                     File.basename(file_string).matches?(custom)
                   else
                     Static.digested?(file_string)
                   end
        cache_control = digested ? (settings.digest_cache_control || settings.cache_control) : settings.cache_control
        if cache_control
          response.headers["Cache-Control"] = cache_control
        end

        if not_modified?(request, etag, last_modified)
          response.status_code = 304
          apply_custom_headers(response)
          return
        end

        response.headers["Content-Type"] = content_type || MimeTypes.from_filename(file)
        apply_custom_headers(response)

        begin
          if compressed = memory_entry
            send_memory_body(request, response, compressed.body, body_size, etag, last_modified)
          else
            send_body(request, response, body.not_nil!, body_size, etag, last_modified)
          end
        rescue File::Error
          # The file disappeared between stat and open. Fall back to a plain
          # 404; headers may already be committed, but the status is the useful
          # signal for clients and logs.
          response.status_code = 404
        end
      end

      # Same wire behavior as `HTTPRange.send_file`, but reads the file
      # unbuffered: `File#read` would allocate its 32 KiB read buffer for the
      # short final read of every response.
      private def send_body(request : HTTP::Request, response : HTTP::Server::Response, path : String, size : Int64, etag : String, last_modified : Time) : Nil
        plan = HTTPRange.plan(request, size, etag, last_modified)
        HTTPRange.apply(response, plan, size)
        if plan.status == 416
          response.headers.delete("Content-Type")
          return
        end
        return if request.method == "HEAD" || plan.length == 0
        File.open(path, "rb") do |file|
          file.read_buffering = false
          file.seek(plan.offset) if plan.offset > 0
          IO.copy(file, response, plan.length)
        end
      end

      private def send_memory_body(request : HTTP::Request, response : HTTP::Server::Response, body : String, size : Int64, etag : String, last_modified : Time) : Nil
        plan = HTTPRange.plan(request, size, etag, last_modified)
        HTTPRange.apply(response, plan, size)
        if plan.status == 416
          response.headers.delete("Content-Type")
          return
        end
        return if request.method == "HEAD" || plan.length == 0
        if plan.length < IO::DEFAULT_BUFFER_SIZE && (output = response.output.as?(HTTP::Server::Response::Output))
          response.output = DeferredBodyOutput.new(output, body, plan.offset.to_i32, plan.length.to_i32)
        else
          response.write(body.to_slice[plan.offset.to_i32, plan.length.to_i32])
        end
      end

      private def memory_gzip_variant(file : Path, info : File::Info) : MemoryGzip?
        {% if flag?(:without_zlib) %}
          nil
        {% else %}
          compression = settings.memory_gzip
          return nil unless compression && compression.enabled
          key = file.to_s
          if cached = @memory_gzip_cache.get(:acquire)[key]?
            if cached.mtime == info.modification_time && cached.size == info.size
              return cached
            end
            discard_stale_memory_gzip(key, info)
          end
          return nil if info.size < compression.min_size
          raw_content_type = MimeTypes.from_filename(file)
          content_type = raw_content_type.downcase
          return nil if content_type.starts_with?("text/event-stream")
          return nil unless compression.content_types.any? do |candidate|
                              candidate == "*" || content_type.starts_with?(candidate)
                            end
          compressed = begin
            capacity = (info.size // 2 + 64).clamp(0_i64, Int32::MAX.to_i64).to_i32
            String.build(capacity) do |io|
              Compress::Gzip::Writer.open(io, level: compression.level) do |gzip|
                File.open(key, "rb") do |source|
                  source.read_buffering = false
                  IO.copy(source, gzip)
                end
              end
            end
          rescue File::Error
            return nil
          end
          entry = MemoryGzip.new(info.modification_time, info.size, compressed,
            compressed.bytesize.to_i64, format_etag(info, "-gzip"),
            HTTP.format_time(info.modification_time), raw_content_type)
          @memory_gzip_mutex.synchronize do
            current = @memory_gzip_cache.get(:relaxed)
            if existing = current[key]?
              if existing.mtime == info.modification_time && existing.size == info.size
                return existing
              end
            end
            updated = current
            if updated.has_key?(key)
              updated = updated.dup
              updated.delete(key)
            end
            if updated.size >= 128
              updated = {} of String => MemoryGzip
            elsif updated.same?(current)
              updated = current.dup
            end
            updated[key] = entry
            @memory_gzip_cache.set(updated, :release)
          end
          entry
        {% end %}
      end

      private def discard_stale_memory_gzip(key : String, info : File::Info) : Nil
        @memory_gzip_mutex.synchronize do
          current = @memory_gzip_cache.get(:relaxed)
          if cached = current[key]?
            return if cached.mtime == info.modification_time && cached.size == info.size
            updated = current.dup
            updated.delete(key)
            @memory_gzip_cache.set(updated, :release)
          end
        end
      end

      # :nodoc:
      def __saci_memory_gzip_cache_size : Int32
        @memory_gzip_cache.get(:acquire).size
      end

      # `<file>.gz` when it is at least as new as the original and stays
      # inside the root (symlinks are checked).
      private def gzip_variant(root : Path, file : Path, info : File::Info) : {String, File::Info}?
        file_string = file.to_s
        gz = String.build(file_string.bytesize + 3) do |io|
          io << file_string << ".gz"
        end
        gz_info = File.info?(gz, false)
        return nil unless gz_info
        if gz_info.symlink?
          gz_info = File.info?(gz)
          return nil unless gz_info && gz_info.file?
          return nil unless within_root?(root, Path.new(gz))
        else
          return nil unless gz_info.file?
        end
        return nil if gz_info.modification_time < info.modification_time
        {gz, gz_info}
      end

      private def add_vary(response : HTTP::Server::Response, value : String) : Nil
        if existing = response.headers["Vary"]?
          return if existing == value
          Middleware.vary(response, value)
        else
          response.headers["Vary"] = value
        end
      end

      private def format_etag(info : File::Info, suffix : String = "") : String
        time = info.modification_time
        String.build(40) do |io|
          io << '"'
          time.to_unix.to_s(io, 16)
          nanosecond = time.nanosecond
          shift = 28
          while shift >= 0
            nibble = (nanosecond >> shift) & 0x0f
            io.write_byte(nibble < 10 ? (48 + nibble).to_u8 : (87 + nibble).to_u8)
            shift -= 4
          end
          io << '-'
          info.size.to_s(io, 16)
          io << suffix
          io << '"'
        end
      end

      private def apply_custom_headers(response : HTTP::Server::Response) : Nil
        settings.headers.each do |name, value|
          response.headers[name] = value
        end
      end

      private def not_modified?(request : HTTP::Request, etag : String, last_modified : Time) : Bool
        if if_none_match = request.headers["If-None-Match"]?
          return if_none_match.split(',').any? do |candidate|
            candidate = candidate.strip
            candidate == "*" || candidate == etag ||
              candidate.lchop("W/") == etag.lchop("W/")
          end
        end

        if if_modified_since = request.headers["If-Modified-Since"]?
          if time = HTTP.parse_time(if_modified_since)
            return last_modified <= time + 1.second
          end
        end
        false
      end

      private def expanded_root : Path
        source = settings.root
        if (cached = @expanded_root) && @expanded_root_source == source
          return cached
        end
        expanded = Path.new(source).expand
        @expanded_root_source = source
        @expanded_root = expanded
        expanded
      end

      private def directory_index(path : Path) : Path?
        return path unless File.directory?(path)
        settings.index_files.each do |name|
          candidate = path.join(name)
          return candidate if File.file?(candidate)
        end
        nil
      end

      private def within_root?(root : Path, file : Path) : Bool
        {% if flag?(:win32) %}
          real_root = File.realpath(root.to_s)
          real_file = File.realpath(file.to_s)
          return true if within_path?(real_root, real_file)
          settings.extra_roots.any? do |extra|
            real_extra = File.realpath(Path.new(extra).expand.to_s)
            within_path?(real_extra, real_file)
          end
        {% else %}
          root_buffer = uninitialized UInt8[4096]
          file_buffer = uninitialized UInt8[4096]
          real_root = realpath_slice(root.to_s, root_buffer.to_slice)
          real_file = realpath_slice(file.to_s, file_buffer.to_slice)
          return false unless real_root && real_file
          return true if within_path_bytes?(real_root, real_file)
          unless settings.extra_roots.empty?
            extra_buffer = uninitialized UInt8[4096]
            extra_slice = extra_buffer.to_slice
            settings.extra_roots.each do |extra|
              expanded = Path.new(extra).expand.to_s
              if real_extra = realpath_slice(expanded, extra_slice)
                return true if within_path_bytes?(real_extra, real_file)
              end
            end
          end
          false
        {% end %}
      rescue File::Error
        false
      end

      private def realpath_slice(path : String, buffer : Bytes) : Bytes?
        pointer = LibC.realpath(path.to_unsafe.as(LibC::Char*), buffer.to_unsafe.as(LibC::Char*))
        return nil if pointer.null?
        length = LibC.strlen(pointer)
        Slice.new(pointer.as(UInt8*), length.to_i)
      end

      private def within_path?(base : String, candidate : String) : Bool
        return true if candidate == base
        return false unless candidate.bytesize > base.bytesize
        return false unless candidate.starts_with?(base)
        base.ends_with?('/') || candidate.byte_at(base.bytesize) == '/'.ord.to_u8
      end

      private def within_path_bytes?(base : Bytes, candidate : Bytes) : Bool
        base_size = base.size
        candidate_size = candidate.size
        return false unless candidate_size >= base_size
        i = 0
        while i < base_size
          return false if base[i] != candidate[i]
          i += 1
        end
        return true if candidate_size == base_size
        base[base_size - 1] == 47_u8 || candidate[base_size] == 47_u8
      end

      private def log_refused(root : Path, file : Path) : Nil
        target = begin
          File.realpath(file.to_s)
        rescue File::Error
          file.to_s
        end
        roots = ([root.to_s] + settings.extra_roots).join(", ")
        Saci.logger.debug do
          "Static: refusing symlink #{file}: target #{target} is outside the public root and extra_roots (#{roots})"
        end
      end

      private def decode_path(path : String) : String?
        Static.decode_path(path)
      end

      private def unsafe_path?(path : String) : Bool
        Static.unsafe_path?(path)
      end

      # Decode until stable (bounded) so `%252e%252e` cannot slip through.
      def self.decode_path(path : String) : String?
        return path unless path.includes?('%')
        decoded = path
        3.times do
          next_value = URI.decode(decoded)
          break if next_value == decoded
          decoded = next_value
        end
        decoded
      rescue
        nil
      end

      # Traversal (`..`), dotfiles, backslashes and NUL bytes.
      def self.unsafe_path?(path : String) : Bool
        at_segment_start = true
        path.each_byte do |byte|
          return true if byte == 0_u8 || byte == 92_u8
          if byte == 47_u8
            at_segment_start = true
          else
            return true if at_segment_start && byte == 46_u8
            at_segment_start = false
          end
        end
        false
      end
    end
  end
end
