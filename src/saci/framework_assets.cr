{% unless flag?(:without_zlib) %}
  require "compress/gzip"
{% end %}
require "./crypto_primitives"

module Saci
  # JavaScript that ships inside the framework (Turbo Drive, the Stimulus
  # loader), served by Saci itself so apps never copy vendored files:
  #
  # ```text
  # /saci/turbo_drive-<sha256>.js
  # /saci/stimulus-<sha256>.js
  # ```
  #
  # `turbo_drive_tags` / `stimulus_tags` reference these URLs instead of
  # inlining the scripts, so the browser downloads them once and caches
  # them (`Cache-Control: public, max-age=31536000, immutable`; the digest
  # changes whenever the vendored source does). Being same-origin files,
  # they also run under the default `default-src 'self'` policy without a
  # nonce, which keeps pages free of per-request values and so compatible
  # with ETag/304 caching.
  #
  # `Middleware::FrameworkAssets` (installed by default) answers these
  # paths from memory. A request for an older digest (a page rendered by
  # the previous deploy) gets the current file with `Cache-Control:
  # no-cache`, so it works without being pinned in caches.
  module FrameworkAssets
    PREFIX        = "/saci/"
    CONTENT_TYPE  = "text/javascript; charset=utf-8"
    CACHE_CONTROL = "public, max-age=31536000, immutable"

    # One served file. The digest is the SHA-256 of `body`, computed lazily so
    # requiring the framework does not initialize OpenSSL at boot.
    class Asset
      getter name : String
      getter body : String

      @digest : String? = nil
      @path : String? = nil
      @etag : String? = nil

      @gz_body : String? = nil

      def initialize(@name : String, @body : String)
      end

      def digest : String
        @digest ||= CryptoPrimitives::SHA256.hexdigest(@body)
      end

      def path : String
        @path ||= "#{PREFIX}#{@name}-#{digest}.js"
      end

      def etag : String
        @etag ||= %("#{digest}")
      end

      # Gzip-compressed body, built lazily.
      def gz_body : String
        {% if flag?(:without_zlib) %}
          raise "gzip compression is unavailable when compiled with -Dwithout_zlib"
        {% else %}
          @gz_body ||= String.build(@body.bytesize // 2 + 64) do |io|
            Compress::Gzip::Writer.open(io) do |gzip|
              gzip.write(@body.to_slice)
            end
          end
        {% end %}
      end
    end

    TURBO_DRIVE = Asset.new("turbo_drive", TurboDrive::JS)
    STIMULUS    = Asset.new("stimulus", Stimulus::JS)

    def self.turbo_drive : Asset
      TURBO_DRIVE
    end

    def self.stimulus : Asset
      STIMULUS
    end

    def self.all : Array(Asset)
      [TURBO_DRIVE, STIMULUS]
    end

    def self.[]?(name : String) : Asset?
      all.find { |asset| asset.name == name }
    end

    # `{asset, current}` for a request path under `PREFIX`, where `current`
    # is false for a digest that does not match the file being served.
    def self.match(path : String) : {Asset, Bool}?
      return nil unless path.starts_with?(PREFIX)
      rest = path[PREFIX.size..]
      return nil unless rest.ends_with?(".js")
      stem = rest[0...-3]
      dash = stem.rindex('-')
      return nil unless dash && dash > 0 && stem.size - dash - 1 == 64
      name = stem[0...dash]
      name.each_byte do |b|
        return nil unless (b >= 'a'.ord && b <= 'z'.ord) || b == '_'.ord
      end
      digest = stem[(dash + 1)..]
      digest.each_byte do |b|
        return nil unless (b >= '0'.ord && b <= '9'.ord) || (b >= 'a'.ord && b <= 'f'.ord)
      end
      asset = self[name]?
      return nil unless asset
      {asset, digest == asset.digest}
    end
  end
end
