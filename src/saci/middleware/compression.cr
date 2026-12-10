require "compress/gzip"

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
        property level : Int32 = Compress::Gzip::DEFAULT_COMPRESSION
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
        return call_next(context) unless enabled?
        return call_next(context) if context.request.method == "HEAD"
        return call_next(context) unless Compression.accepts_gzip?(context.request)

        response = context.response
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
          Middleware.vary(response, "Accept-Encoding")
          original_output.write(payload)
        else
          original_output.write(body)
        end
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
        content_type = content_type.downcase
        return false if content_type.starts_with?("text/event-stream")
        settings.content_types.any? do |candidate|
          candidate == "*" || content_type.starts_with?(candidate)
        end
      end

      # Response output that decides at the first write whether the body
      # may be compressed: if so it buffers, otherwise it writes through.
      class DeferredOutput < IO
        @buffer : IO::Memory? = nil
        @decided = false
        @closed = false

        def initialize(@middleware : Compression, @response : HTTP::Server::Response, @inner : IO)
        end

        # The buffered body, or nil when it was written through.
        def buffered : Bytes?
          decide
          @buffer.try(&.to_slice)
        end

        def read(slice : Bytes) : Int32
          raise IO::Error.new("response body is write-only")
        end

        def write(slice : Bytes) : Nil
          return if slice.empty?
          decide
          if buffer = @buffer
            buffer.write(slice)
          else
            @inner.write(slice)
          end
        end

        def flush : Nil
          @inner.flush if @decided && @buffer.nil?
        end

        def closed? : Bool
          @closed
        end

        def close : Nil
          return if @closed
          decide
          @closed = true
          @inner.close unless @buffer
        end

        private def decide : Nil
          return if @decided
          @decided = true
          @buffer = IO::Memory.new if @middleware.eligible?(@response)
        end
      end

      # True when the request's `Accept-Encoding` allows gzip (q=0 refuses).
      def self.accepts_gzip?(request : HTTP::Request) : Bool
        header = request.headers["Accept-Encoding"]?
        return false unless header
        header.split(',').any? do |entry|
          name, _, params = entry.strip.partition(';')
          next false unless name.strip.downcase == "gzip" || name.strip == "*"
          quality = 1.0
          params.split(';').each do |parameter|
            parameter = parameter.strip
            if parameter.starts_with?("q=")
              quality = parameter[2..].to_f? || 0.0
            end
          end
          quality > 0
        end
      end
    end
  end
end
