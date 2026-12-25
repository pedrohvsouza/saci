module Saci
  module Middleware
    # Serves the framework's own JavaScript (`Saci::FrameworkAssets`:
    # `/saci/turbo_drive-<sha256>.js`, `/saci/stimulus-<sha256>.js`) from
    # memory, with `immutable` caching for the current digest and an `ETag`
    # for revalidation. Every other path falls through untouched.
    #
    # Installed by default after `Compression`, so the files are gzipped
    # when compression is enabled. Apps that build their own handler chain
    # add `Saci::Middleware::FrameworkAssets.new` (or render the tags with
    # `inline: true`).
    class FrameworkAssets
      include HTTP::Handler

      def initialize(@config : Configuration? = nil)
      end

      def call(context : HTTP::Server::Context) : Nil
        request = context.request
        path = request.path || "/"
        unless path.starts_with?(Saci::FrameworkAssets::PREFIX) && request.method.in?("GET", "HEAD")
          return call_next(context)
        end
        found = Saci::FrameworkAssets.match(path)
        return call_next(context) unless found
        asset, current = found

        response = context.response
        use_gzip = gzip_variant?(request, asset)
        gzip_etag = %(W/#{asset.etag})
        response.headers["Content-Type"] = Saci::FrameworkAssets::CONTENT_TYPE
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["ETag"] = use_gzip ? gzip_etag : asset.etag
        if use_gzip
          response.headers["Content-Encoding"] = "gzip"
          response.headers["Vary"] = "Accept-Encoding"
        end
        # An outdated digest still gets the current file, but never one a
        # cache may keep for a year under the old name.
        response.headers["Cache-Control"] = current ? Saci::FrameworkAssets::CACHE_CONTROL : "no-cache"

        if not_modified?(request, asset.etag)
          response.status_code = 304
          return
        end

        response.status_code = 200
        if use_gzip
          body = asset.gz_body
          response.headers["Content-Length"] = body.bytesize.to_s
          response.write(body.to_slice)
        else
          response.headers["Content-Length"] = asset.body.bytesize.to_s
          response.print(asset.body)
        end
      end

      private def gzip_variant?(request : HTTP::Request, asset : Saci::FrameworkAssets::Asset) : Bool
        {% if flag?(:without_zlib) %}
          return false
        {% else %}
          config = @config
          return false unless config
          settings = config.compression
          return false unless settings.enabled
          return false if asset.body.bytesize < settings.min_size
          content_type = Saci::FrameworkAssets::CONTENT_TYPE.downcase
          return false unless settings.content_types.any? { |candidate| candidate == "*" || content_type.starts_with?(candidate) }
          Compression.accepts_gzip?(request)
        {% end %}
      end

      private def not_modified?(request : HTTP::Request, etag : String) : Bool
        header = request.headers["If-None-Match"]?
        return false unless header
        normalized = etag.lchop("W/")
        header.split(',').any? do |candidate|
          candidate = candidate.strip
          candidate == "*" || candidate.lchop("W/") == normalized
        end
      end
    end
  end
end
