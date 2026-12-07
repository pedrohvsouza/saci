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
        response.headers["Content-Type"] = Saci::FrameworkAssets::CONTENT_TYPE
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["ETag"] = asset.etag
        # An outdated digest still gets the current file, but never one a
        # cache may keep for a year under the old name.
        response.headers["Cache-Control"] = current ? Saci::FrameworkAssets::CACHE_CONTROL : "no-cache"

        if not_modified?(request, asset.etag)
          response.status_code = 304
          return
        end

        response.status_code = 200
        response.headers["Content-Length"] = asset.body.bytesize.to_s
        response.print(asset.body)
      end

      private def not_modified?(request : HTTP::Request, etag : String) : Bool
        header = request.headers["If-None-Match"]?
        return false unless header
        header.split(',').any? do |candidate|
          candidate = candidate.strip
          candidate == "*" || candidate.lchop("W/") == etag
        end
      end
    end
  end
end
