require "http/client"
require "digest/sha256"
require "json"
require "uri"
require "file_utils"

module Saci
  # Small HTTP client for data ingestion: retries with backoff, timeouts,
  # redirects, conditional GET, resumable downloads and a SHA-256 of every
  # body.
  #
  # ```
  # result = Saci::Fetch.get("https://example.org/data.json")
  # result.body   # => "{...}"
  # result.sha256 # => "9f86d0..."
  #
  # cache = Saci::Fetch::FileCache.new("tmp/fetch")
  # result = Saci::Fetch.download("https://example.org/census.zip", to: "data/census.zip", cache: cache)
  # result.not_modified? # => true on the second run when the server answers 304
  # result.path          # => "data/census.zip"
  # ```
  #
  # Network errors, 5xx and 429 are retried with exponential backoff and
  # jitter (`Retry-After` wins when the server sends it). Other 4xx and a
  # final 5xx raise `HTTPError` (or return the result with
  # `raise_on_error: false`). Downloads stream into `<to>.part` and resume
  # with `Range` / `If-Range` after a dropped connection, in the same call
  # or in a later one.
  module Fetch
    class Error < Exception
    end

    # A non-success status (after retries for 5xx / 429).
    class HTTPError < Error
      getter result : Result

      def initialize(@result : Result)
        super("GET #{@result.url} answered HTTP #{@result.status}")
      end

      def status : Int32
        @result.status
      end
    end

    # The body is larger than `max_bytes`.
    class TooLarge < Error
    end

    class TooManyRedirects < Error
    end

    # Network failures on every attempt (`cause` holds the last one).
    class NetworkError < Error
    end

    class Result
      getter url : String
      getter status : Int32
      getter headers : HTTP::Headers
      getter body : String?
      getter path : String?
      getter sha256 : String?
      getter bytes : Int64
      getter fetched_at : Time
      getter attempts : Int32
      getter redirects : Array(String)
      getter etag : String?
      getter last_modified : String?

      def initialize(@url : String, @status : Int32, @headers : HTTP::Headers, @body : String?,
                     @path : String?, @sha256 : String?, @bytes : Int64, @fetched_at : Time,
                     @attempts : Int32 = 1, @redirects : Array(String) = [] of String,
                     @not_modified : Bool = false, @resumed : Bool = false,
                     etag : String? = nil, last_modified : String? = nil)
        @etag = @headers["ETag"]? || etag
        @last_modified = @headers["Last-Modified"]? || last_modified
      end

      # True when the server answered 304; `body` / `path` then hold the
      # cached copy when one is known.
      def not_modified? : Bool
        @not_modified
      end

      # True when the download continued a partial file.
      def resumed? : Bool
        @resumed
      end

      def success? : Bool
        @not_modified || (200..299).includes?(@status)
      end

      protected def attempts=(@attempts : Int32)
      end

      protected def redirects=(@redirects : Array(String))
      end
    end

    # What a cache keeps per URL: validators, digest and the copy itself
    # (`body` for in-memory fetches, `path` for downloads).
    struct Entry
      include JSON::Serializable

      getter etag : String?
      getter last_modified : String?
      getter sha256 : String?
      getter bytes : Int64
      getter fetched_at : Time
      getter body : String?
      getter path : String?

      def initialize(@etag : String?, @last_modified : String?, @sha256 : String?, @bytes : Int64,
                     @fetched_at : Time, @body : String? = nil, @path : String? = nil)
      end
    end

    abstract class Cache
      abstract def read(url : String) : Entry?
      abstract def write(url : String, entry : Entry) : Nil
      abstract def delete(url : String) : Nil
    end

    class MemoryCache < Cache
      @entries = {} of String => Entry
      @mutex = Mutex.new

      def read(url : String) : Entry?
        @mutex.synchronize { @entries[url]? }
      end

      def write(url : String, entry : Entry) : Nil
        @mutex.synchronize { @entries[url] = entry }
      end

      def delete(url : String) : Nil
        @mutex.synchronize { @entries.delete(url) }
      end
    end

    # One JSON file per URL under *dir* (bodies included).
    class FileCache < Cache
      getter dir : String

      def initialize(@dir : String)
        Dir.mkdir_p(@dir)
      end

      def read(url : String) : Entry?
        file = entry_path(url)
        return nil unless File.exists?(file)
        Entry.from_json(File.read(file))
      rescue JSON::ParseException
        nil
      end

      def write(url : String, entry : Entry) : Nil
        file = entry_path(url)
        tmp = "#{file}.tmp"
        File.write(tmp, entry.to_json)
        File.rename(tmp, file)
      end

      def delete(url : String) : Nil
        File.delete?(entry_path(url))
      end

      private def entry_path(url : String) : String
        File.join(@dir, Digest::SHA256.hexdigest(url) + ".json")
      end
    end

    def self.get(url : String, headers : HTTP::Headers? = nil, *, etag : String? = nil,
                 last_modified : String? = nil, **options) : Result
      Client.new(**options).get(url, headers, etag: etag, last_modified: last_modified)
    end

    def self.download(url : String, to : String, headers : HTTP::Headers? = nil, *,
                      etag : String? = nil, last_modified : String? = nil, **options) : Result
      Client.new(**options).get(url, headers, to: to, etag: etag, last_modified: last_modified)
    end

    class Client
      {% if flag?(:without_openssl) %}
        alias NETWORK_ERRORS = IO::Error
      {% else %}
        alias NETWORK_ERRORS = OpenSSL::Error
      {% end %}

      CHUNK          = 64 * 1024
      REDIRECTS      = {301, 302, 303, 307, 308}
      ERROR_BODY_MAX = 64 * 1024

      property retries : Int32
      property base_delay : Time::Span
      property max_delay : Time::Span
      property max_retry_after : Time::Span
      property connect_timeout : Time::Span
      property read_timeout : Time::Span
      property max_redirects : Int32
      property max_bytes : Int64?
      property headers : HTTP::Headers
      property cache : Cache?
      property? raise_on_error : Bool
      property sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep(span); nil }

      def initialize(@retries : Int32 = 3, @base_delay : Time::Span = 500.milliseconds,
                     @max_delay : Time::Span = 30.seconds, @max_retry_after : Time::Span = 5.minutes,
                     @connect_timeout : Time::Span = 10.seconds, @read_timeout : Time::Span = 60.seconds,
                     @max_redirects : Int32 = 5, max_bytes : Int? = nil,
                     headers : HTTP::Headers? = nil, @cache : Cache? = nil,
                     @raise_on_error : Bool = true, user_agent : String = "Saci::Fetch/#{Saci::VERSION}")
        @max_bytes = max_bytes.try(&.to_i64)
        @headers = headers ? headers.dup : HTTP::Headers.new
        @headers["User-Agent"] = user_agent unless @headers.has_key?("User-Agent")
      end

      # GETs *url* into memory, or into the file *to* when given.
      # *etag* / *last_modified* make the request conditional; without
      # them the cache's validators are used.
      def get(url : String, headers : HTTP::Headers? = nil, *, to : String? = nil,
              etag : String? = nil, last_modified : String? = nil) : Result
        cached = usable_cache_entry(url, to)
        etag ||= cached.try(&.etag)
        last_modified ||= cached.try(&.last_modified)
        attempt = 0
        loop do
          attempt += 1
          begin
            result = follow(url, headers, to, etag, last_modified, cached)
            result.attempts = attempt
            if retryable_status?(result.status) && attempt <= @retries
              pause(retry_after(result.headers) || backoff(attempt))
              next
            end
            return finish(url, result, to)
          rescue ex : IO::Error | NETWORK_ERRORS
            raise NetworkError.new("GET #{url} failed after #{attempt} attempt(s): #{ex.message}", cause: ex) if attempt > @retries
            pause(backoff(attempt))
          end
        end
      end

      # Delay before retry *attempt* (1-based): exponential, capped at
      # `max_delay`, with half of it random.
      def backoff(attempt : Int32) : Time::Span
        exp = @base_delay * (2.0 ** (attempt - 1))
        capped = exp > @max_delay ? @max_delay : exp
        capped * (0.5 + Random.rand * 0.5)
      end

      def retry_after(headers : HTTP::Headers) : Time::Span?
        value = headers["Retry-After"]?.try(&.strip)
        return nil if value.nil? || value.empty?
        span = if seconds = value.to_i?
                 seconds.clamp(0, Int32::MAX).seconds
               elsif time = HTTP.parse_time(value)
                 time - Time.utc
               end
        return nil if span.nil?
        span = Time::Span.zero if span < Time::Span.zero
        span > @max_retry_after ? @max_retry_after : span
      end

      private def pause(span : Time::Span) : Nil
        @sleeper.call(span) if span > Time::Span.zero
      end

      private def retryable_status?(status : Int32) : Bool
        status == 429 || (500..599).includes?(status)
      end

      private def usable_cache_entry(url : String, to : String?) : Entry?
        entry = @cache.try(&.read(url))
        return nil if entry.nil?
        if to
          entry.path == to && File.exists?(to) ? entry : nil
        else
          entry.body.nil? ? nil : entry
        end
      end

      private def finish(url : String, result : Result, to : String?) : Result
        if result.success?
          if (cache = @cache) && !result.not_modified?
            cache.write(url, Entry.new(result.etag, result.last_modified, result.sha256, result.bytes,
              result.fetched_at, result.body, result.path))
          end
          return result
        end
        raise HTTPError.new(result) if raise_on_error?
        result
      end

      private def follow(url : String, headers : HTTP::Headers?, to : String?, etag : String?,
                         last_modified : String?, cached : Entry?) : Result
        origin = URI.parse(url)
        current = origin
        visited = [] of String
        loop do
          unless {"http", "https"}.includes?(current.scheme)
            raise Error.new("GET #{url}: unsupported URL #{current}")
          end
          same_origin = current.scheme == origin.scheme && current.host == origin.host && current.port == origin.port
          result = request(current, headers, same_origin, to, etag, last_modified, cached)
          if REDIRECTS.includes?(result.status) && (location = result.headers["Location"]?)
            if visited.size >= @max_redirects
              raise TooManyRedirects.new("GET #{url}: more than #{@max_redirects} redirect(s)")
            end
            current = current.resolve(location)
            visited << current.to_s
            next
          end
          result.redirects = visited
          return result
        end
      end

      private def request(uri : URI, headers : HTTP::Headers?, credentials : Bool, to : String?,
                          etag : String?, last_modified : String?, cached : Entry?) : Result
        req_headers = @headers.dup
        headers.try &.each { |key, values| req_headers[key] = values }
        unless credentials
          req_headers.delete("Authorization")
          req_headers.delete("Cookie")
        end
        part = to ? "#{to}.part" : nil
        offset = 0_i64
        if part
          offset = resume_offset(part)
          if offset > 0
            req_headers["Range"] = "bytes=#{offset}-"
            req_headers["If-Range"] = File.read(validator_path(part))
          end
        end
        if offset == 0 && (to.nil? || File.exists?(to))
          req_headers["If-None-Match"] = etag if etag
          req_headers["If-Modified-Since"] = last_modified if last_modified
        end

        client = HTTP::Client.new(uri)
        client.connect_timeout = @connect_timeout
        client.read_timeout = @read_timeout
        client.compress = false if to
        result = begin
          client.get(uri.request_target, req_headers) do |response|
            handle(uri, response, to, part, offset, cached)
          end
        ensure
          client.close
        end
        if result.status == 416 && part && offset > 0
          discard_part(part)
          return request(uri, headers, credentials, to, etag, last_modified, cached)
        end
        result
      end

      private def handle(uri : URI, response : HTTP::Client::Response, to : String?, part : String?,
                         offset : Int64, cached : Entry?) : Result
        status = response.status_code
        now = Time.utc
        if status == 304
          return not_modified(uri, response, to, cached, now)
        end
        unless (200..299).includes?(status)
          memory = IO::Memory.new
          response.body_io?.try { |io| IO.copy(io, memory, ERROR_BODY_MAX) }
          body = memory.to_s
          return Result.new(uri.to_s, status, response.headers, body, nil, nil, body.bytesize.to_i64, now)
        end

        if part && to
          download(uri, response, to, part, offset, now)
        else
          digest = Digest::SHA256.new
          io = IO::Memory.new
          check_length!(uri, response, 0_i64)
          total = stream(uri, response, io, digest, 0_i64)
          Result.new(uri.to_s, status, response.headers, io.to_s, nil, digest.hexfinal, total, now)
        end
      end

      private def download(uri : URI, response : HTTP::Client::Response, to : String, part : String,
                           offset : Int64, now : Time) : Result
        status = response.status_code
        resumed = false
        digest = Digest::SHA256.new
        if status == 206
          unless offset > 0 && content_range_start(response) == offset
            discard_part(part)
            raise IO::Error.new("GET #{uri}: unexpected partial response (#{response.headers["Content-Range"]?})")
          end
          File.open(part) { |file| copy_digest(file, digest) }
          resumed = true
        else
          offset = 0_i64
        end
        validator = strong_validator(response)
        if !resumed
          if validator
            File.write(validator_path(part), validator)
          else
            File.delete?(validator_path(part))
          end
        end
        check_length!(uri, response, offset)
        total = File.open(part, resumed ? "a" : "w") do |file|
          stream(uri, response, file, digest, offset)
        end
        File.rename(part, to)
        File.delete?(validator_path(part))
        final_status = resumed ? 200 : status
        Result.new(uri.to_s, final_status, response.headers, nil, to, digest.hexfinal, total, now,
          resumed: resumed)
      rescue ex : TooLarge
        discard_part(part)
        raise ex
      end

      private def not_modified(uri : URI, response : HTTP::Client::Response, to : String?,
                               cached : Entry?, now : Time) : Result
        etag = cached.try(&.etag)
        last_modified = cached.try(&.last_modified)
        if to && File.exists?(to)
          sha = cached.try(&.sha256) || File.open(to) { |file| digest_hex(file) }
          size = File.size(to).to_i64
          Result.new(uri.to_s, 304, response.headers, nil, to, sha, size, now,
            not_modified: true, etag: etag, last_modified: last_modified)
        elsif cached && (body = cached.body)
          Result.new(uri.to_s, 304, response.headers, body, nil, cached.sha256, cached.bytes, now,
            not_modified: true, etag: etag, last_modified: last_modified)
        else
          Result.new(uri.to_s, 304, response.headers, nil, nil, nil, 0_i64, now,
            not_modified: true, etag: etag, last_modified: last_modified)
        end
      end

      private def stream(uri : URI, response : HTTP::Client::Response, sink : IO, digest : Digest::SHA256, offset : Int64) : Int64
        total = offset
        expected = response.headers["Content-Length"]?.try(&.to_i64?)
        received = 0_i64
        if body = response.body_io?
          buffer = Bytes.new(CHUNK)
          while (count = body.read(buffer)) > 0
            chunk = buffer[0, count]
            received += count
            total += count
            if (max = @max_bytes) && total > max
              raise TooLarge.new("GET #{uri}: body is larger than #{max} bytes")
            end
            digest.update(chunk)
            sink.write(chunk)
          end
        end
        if expected && received < expected && !compressed?(response)
          raise IO::EOFError.new("connection closed after #{received} of #{expected} bytes")
        end
        sink.flush
        total
      end

      private def check_length!(uri : URI, response : HTTP::Client::Response, offset : Int64) : Nil
        max = @max_bytes
        return if max.nil?
        length = response.headers["Content-Length"]?.try(&.to_i64?)
        if length && offset + length > max
          raise TooLarge.new("GET #{uri}: Content-Length #{offset + length} is larger than #{max} bytes")
        end
      end

      private def compressed?(response : HTTP::Client::Response) : Bool
        encoding = response.headers["Content-Encoding"]?
        !encoding.nil? && encoding != "identity"
      end

      private def content_range_start(response : HTTP::Client::Response) : Int64?
        range = response.headers["Content-Range"]?
        return nil unless range
        if match = range.match(/\Abytes\s+(\d+)-\d+\/(\d+|\*)\z/)
          match[1].to_i64
        end
      end

      # `If-Range` needs a strong ETag or a Last-Modified date.
      private def strong_validator(response : HTTP::Client::Response) : String?
        etag = response.headers["ETag"]?
        return etag if etag && !etag.starts_with?("W/")
        response.headers["Last-Modified"]?
      end

      private def resume_offset(part : String) : Int64
        return 0_i64 unless File.exists?(part)
        size = File.size(part).to_i64
        if size > 0 && File.exists?(validator_path(part))
          size
        else
          discard_part(part)
          0_i64
        end
      end

      private def discard_part(part : String) : Nil
        File.delete?(part)
        File.delete?(validator_path(part))
      end

      private def validator_path(part : String) : String
        "#{part}.validator"
      end

      private def copy_digest(io : IO, digest : Digest::SHA256) : Nil
        buffer = Bytes.new(CHUNK)
        while (count = io.read(buffer)) > 0
          digest.update(buffer[0, count])
        end
      end

      private def digest_hex(io : IO) : String
        digest = Digest::SHA256.new
        copy_digest(io, digest)
        digest.hexfinal
      end
    end
  end
end
