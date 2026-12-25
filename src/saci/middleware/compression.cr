{% unless flag?(:without_zlib) %}
  require "compress/gzip"
{% end %}

module Saci
  module Middleware
    # Buffered gzip response compression.
    #
    # ```
    # Saci.configure do |config|
    #   config.compression.enabled = true
    #   config.compression.min_size = 1024
    # end
    # ```
    #
    # The middleware buffers the downstream body so it can decide based on the
    # final size and content type. It only compresses:
    # * statuses `200..299` (not 204/304) except `206 Partial Content`,
    # * non-`HEAD` requests,
    # * bodies at least `min_size` bytes,
    # * compressible content types and `Accept-Encoding: gzip` (q=0 is honored),
    # * responses that do not already carry `Content-Encoding` or
    #   `Content-Range`.
    #
    # `Content-Length` is rewritten to the compressed size and
    # `Vary: Accept-Encoding` is added. A compressed body is a different
    # representation, so a strong `ETag` becomes weak and `Accept-Ranges` is
    # dropped (byte ranges only apply to the uncompressed file). This is
    # intentionally not a streaming compressor: a response is buffered only
    # when its headers, at the first write, still allow compression (so
    # large binary files, ranges and event streams pass straight through).
    class Compression
      include HTTP::Handler
      include Conditional

      class Settings
        property enabled : Bool = false
        property min_size : Int32 = 1024
        property level : Int32 = {% if flag?(:without_zlib) %} 6 {% else %} Compress::Gzip::DEFAULT_COMPRESSION {% end %}
        property content_types : Array(String) = [
          "text/",
          "application/json",
          "application/javascript",
          "application/xml",
          "application/xhtml+xml",
          "image/svg+xml",
          "application/geo+json",
          "application/vnd.mapbox-vector-tile",
        ]

        def initialize
        end
      end

      def initialize(@config : Configuration)
        @settings = nil
      end

      def initialize(enabled : Bool = true, min_size : Int32 = 1024)
        @config = nil
        @settings = Settings.new
        @settings.not_nil!.enabled = enabled
        @settings.not_nil!.min_size = min_size
      end

      def settings : Settings
        @settings || @config.not_nil!.compression
      end

      def enabled? : Bool
        settings.enabled
      end

      def call(context : HTTP::Server::Context) : Nil
        {% if flag?(:without_zlib) %}
          return call_next(context)
        {% else %}
          return call_next(context) unless enabled?
          return call_next(context) if context.request.method == "HEAD"
          return call_next(context) unless Compression.accepts_gzip?(context.request)

          response = context.response
          return call_next(context) if response.headers.has_key?("Content-Encoding") || response.headers.has_key?("Content-Range")
          original_output = response.output
          output = DeferredOutput.new(self, response, original_output)
          response.output = output

          begin
            call_next(context)
          ensure
            response.output = original_output
          end

          body = output.buffered
          return unless body
          if body.size >= settings.min_size && eligible?(response)
            compressed = IO::Memory.new
            Compress::Gzip::Writer.open(compressed, level: settings.level) do |gzip|
              gzip.write(body)
            end
            payload = compressed.to_slice
            headers = response.headers
            headers["Content-Encoding"] = "gzip"
            headers["Content-Length"] = payload.size.to_s
            headers.delete("Accept-Ranges")
            if (etag = headers["ETag"]?) && etag.starts_with?('"')
              headers["ETag"] = "W/#{etag}"
            end
            add_vary(response, "Accept-Encoding")
            original_output.write(payload)
          else
            original_output.write(body)
          end
        {% end %}
      end

      # Header-only part of the decision (status, encoding, range, type and
      # a declared `Content-Length` below `min_size`).
      def eligible?(response : HTTP::Server::Response) : Bool
        return false unless response.status_code.in?(200..299)
        return false if response.status_code == 206
        headers = response.headers
        return false if headers.has_key?("Content-Encoding") || headers.has_key?("Content-Range")
        if declared = headers["Content-Length"]?.try(&.to_i64?)
          return false if declared < settings.min_size
        end
        content_type = headers["Content-Type"]?
        return false unless content_type
        content_type = content_type.downcase if content_type.each_byte.any? { |byte| byte >= 65_u8 && byte <= 90_u8 }
        return false if content_type.starts_with?("text/event-stream")
        settings.content_types.any? do |candidate|
          candidate == "*" || content_type.starts_with?(candidate)
        end
      end

      # Response output that decides at the first write whether the body
      # may be compressed: if so it buffers, otherwise it writes through.
      class DeferredOutput < IO
        @buffer : IO::Memory? = nil
        @small : String? = nil
        @compressible = false
        @decided = false
        @closed = false

        def initialize(@middleware : Compression, @response : HTTP::Server::Response, @inner : IO)
        end

        # The buffered body, or nil when it was written through.
        def buffered : Bytes?
          decide
          if buffer = @buffer
            buffer.to_slice
          elsif small = @small
            small.to_slice
          end
        end

        def read(slice : Bytes) : Int32
          raise IO::Error.new("response body is write-only")
        end

        def write(slice : Bytes) : Nil
          return if slice.empty?
          decide
          if @compressible
            buffer(slice)
          else
            @inner.write(slice)
          end
        end

        def flush : Nil
          @inner.flush if @decided && !@compressible
        end

        def closed? : Bool
          @closed
        end

        def close : Nil
          return if @closed
          decide
          @closed = true
          @inner.close unless @compressible
        end

        private def decide : Nil
          return if @decided
          @decided = true
          @compressible = @middleware.eligible?(@response)
        end

        # Small bodies (below `min_size`) are held in a single String rather
        # than allocating an `IO::Memory`; once they reach the threshold the
        # bytes move into a pre-sized buffer for compression.
        private def buffer(slice : Bytes) : Nil
          if existing = @buffer
            existing.write(slice)
          elsif small = @small
            min_size = @middleware.settings.min_size
            if small.bytesize + slice.size >= min_size
              buffer = IO::Memory.new(small.bytesize + slice.size)
              buffer.write(small.to_slice)
              buffer.write(slice)
              @small = nil
              @buffer = buffer
            else
              @small = String.build(small.bytesize + slice.size) do |io|
                io << small
                io.write(slice)
              end
            end
          elsif slice.size >= @middleware.settings.min_size
            buffer = IO::Memory.new(slice.size)
            buffer.write(slice)
            @buffer = buffer
          else
            @small = String.new(slice)
          end
        end
      end

      # True when the request's `Accept-Encoding` allows gzip (q=0 refuses).
      # Parses without splitting so the common single-token header allocates
      # nothing. An explicit `gzip` entry overrides `*`.
      def self.accepts_gzip?(request : HTTP::Request) : Bool
        header = request.headers["Accept-Encoding"]?
        header ? accepts_gzip?(header) : false
      end

      def self.accepts_gzip?(header : String) : Bool
        slice = header.to_slice
        n = slice.size
        i = 0
        explicit : Bool? = nil
        wildcard = false
        while i < n
          while i < n && (slice[i] == 32_u8 || slice[i] == 9_u8 || slice[i] == 44_u8)
            i += 1
          end
          break if i >= n
          name_start = i
          while i < n && slice[i] != 59_u8 && slice[i] != 44_u8
            i += 1
          end
          name_end = trim_end(slice, name_start, i)
          quality = 1.0
          while i < n && slice[i] == 59_u8
            i += 1
            while i < n && (slice[i] == 32_u8 || slice[i] == 9_u8)
              i += 1
            end
            param_start = i
            while i < n && slice[i] != 59_u8 && slice[i] != 44_u8
              i += 1
            end
            param_end = trim_end(slice, param_start, i)
            if param_end - param_start >= 2 && (slice[param_start] | 32_u8) == 113_u8 && slice[param_start + 1] == 61_u8
              quality = quality_value(slice, param_start + 2, param_end)
            end
          end
          if equals_ascii_ci?(slice, name_start, name_end, "gzip")
            explicit = quality > 0
          elsif name_end - name_start == 1 && slice[name_start] == 42_u8
            wildcard = quality > 0
          end
          while i < n && slice[i] != 44_u8
            i += 1
          end
        end
        explicit.nil? ? wildcard : explicit
      end

      private def self.trim_end(slice : Bytes, start : Int32, finish : Int32) : Int32
        while finish > start && (slice[finish - 1] == 32_u8 || slice[finish - 1] == 9_u8)
          finish -= 1
        end
        finish
      end

      private def self.equals_ascii_ci?(slice : Bytes, start : Int32, finish : Int32, expected : String) : Bool
        return false unless finish - start == expected.bytesize
        expected.to_slice.each_with_index do |byte, index|
          actual = slice[start + index]
          actual |= 32_u8 if actual >= 65_u8 && actual <= 90_u8
          return false unless actual == byte
        end
        true
      end

      private def self.quality_value(slice : Bytes, start : Int32, finish : Int32) : Float64
        i = start
        while i < finish && (slice[i] == 32_u8 || slice[i] == 9_u8)
          i += 1
        end
        return 0.0 if i >= finish
        digits = 0
        value = 0.0
        while i < finish
          byte = slice[i]
          break unless byte >= 48_u8 && byte <= 57_u8
          value = value * 10.0 + (byte - 48_u8)
          digits += 1
          i += 1
        end
        return 0.0 if digits == 0
        if i < finish && slice[i] == 46_u8
          i += 1
          scale = 0.1
          frac_digits = 0
          while i < finish
            byte = slice[i]
            break unless byte >= 48_u8 && byte <= 57_u8
            value += (byte - 48_u8) * scale
            scale *= 0.1
            frac_digits += 1
            i += 1
          end
          return 0.0 if frac_digits == 0
        end
        return 0.0 if i < finish
        value
      end

      private def add_vary(response : HTTP::Server::Response, value : String) : Nil
        if existing = response.headers["Vary"]?
          return if existing == value
          Middleware.vary(response, value)
        else
          response.headers["Vary"] = value
        end
      end
    end
  end
end
