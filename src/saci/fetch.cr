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
    USER_AGENT = "Saci::Fetch/#{Saci::VERSION}"

    @@default_client : Client? = nil
    @@default_client_mutex = Mutex.new

    private def self.default_client : Client
      @@default_client_mutex.synchronize { @@default_client ||= Client.new }
    end

    class Error < Exception
    end

    # A non-success status (after retries for 5xx / 429).
    class HTTPError < Error
      getter result : Result

      def initialize(@result : Result)
        super("#{@result.method} #{@result.url} answered HTTP #{@result.status}")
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
      getter content_length : Int64?
      getter method : String

      def initialize(@url : String, @status : Int32, @headers : HTTP::Headers, @body : String?,
                     @path : String?, @sha256 : String?, @bytes : Int64, @fetched_at : Time,
                     @attempts : Int32 = 1, @redirects : Array(String) = [] of String,
                     @not_modified : Bool = false, @resumed : Bool = false,
                     etag : String? = nil, last_modified : String? = nil,
                     content_length : Int64? = nil, @method : String = "GET")
        @etag = @headers["ETag"]? || etag
        @last_modified = @headers["Last-Modified"]? || last_modified
        @content_length = content_length || @headers["Content-Length"]?.try(&.to_i64?)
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

      protected def method=(@method : String)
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
      client = options.empty? ? default_client : Client.new(**options)
      client.get(url, headers, etag: etag, last_modified: last_modified)
    end

    def self.head(url : String, headers : HTTP::Headers? = nil, *, etag : String? = nil,
                  last_modified : String? = nil, **options) : Result
      client = options.empty? ? default_client : Client.new(**options)
      client.head(url, headers, etag: etag, last_modified: last_modified)
    end

    def self.download(url : String, to : String, headers : HTTP::Headers? = nil, *,
                      etag : String? = nil, last_modified : String? = nil, **options) : Result
      client = options.empty? ? default_client : Client.new(**options)
      client.get(url, headers, to: to, etag: etag, last_modified: last_modified)
    end

    def self.request(method : String | Symbol, url : String, headers : HTTP::Headers? = nil, *,
                     form : Hash(String, String) | NamedTuple | URI::Params | String | IO | Nil = nil,
                     body : HTTP::Client::BodyType = nil, cookies : HTTP::Cookies? = nil,
                     etag : String? = nil, last_modified : String? = nil, **options) : Result
      client = options.empty? ? default_client : Client.new(**options)
      client.request(method, url, headers, form: form, body: body,
        cookies: cookies, etag: etag, last_modified: last_modified)
    end

    class Client
      {% if flag?(:without_openssl) %}
        alias NETWORK_ERRORS = IO::Error
      {% else %}
        alias NETWORK_ERRORS = OpenSSL::Error
      {% end %}

      CHUNK          = 64 * 1024
      STREAM_CHUNK   = 8 * 1024
      REDIRECTS      = {301, 302, 303, 307, 308}
      ERROR_BODY_MAX = 64 * 1024
      FORM_TYPE      = "application/x-www-form-urlencoded"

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
      property? allow_file_urls : Bool
      property tls : HTTP::Client::TLSContext
      property ca_file : String?
      property cookies : HTTP::Cookies?
      property sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep(span); nil }

      def initialize(@retries : Int32 = 3, @base_delay : Time::Span = 500.milliseconds,
                     @max_delay : Time::Span = 30.seconds, @max_retry_after : Time::Span = 5.minutes,
                     @connect_timeout : Time::Span = 10.seconds, @read_timeout : Time::Span = 60.seconds,
                     @max_redirects : Int32 = 5, max_bytes : Int? = nil,
                     headers : HTTP::Headers? = nil, @cache : Cache? = nil,
                     @raise_on_error : Bool = true, @allow_file_urls : Bool = false, user_agent : String = USER_AGENT,
                     @tls : HTTP::Client::TLSContext = nil, @ca_file : String? = nil,
                     @cookies : HTTP::Cookies? = nil)
        @max_bytes = max_bytes.try(&.to_i64)
        @headers = headers ? headers.dup : HTTP::Headers.new
        @headers["User-Agent"] = user_agent unless @headers.has_key?("User-Agent")
      end

      # GETs *url* into memory, or into the file *to* when given.
      # *etag* / *last_modified* make the request conditional; without
      # them the cache's validators are used.
      def get(url : String, headers : HTTP::Headers? = nil, *, to : String? = nil,
              etag : String? = nil, last_modified : String? = nil,
              tls : HTTP::Client::TLSContext = nil, ca_file : String? = nil,
              cookies : HTTP::Cookies? = nil) : Result
        if file_url?(url)
          result = file_fetch(url, to)
          return finish(url, result, to, cacheable: true)
        end
        cached = usable_cache_entry(url, to)
        etag ||= cached.try(&.etag)
        last_modified ||= cached.try(&.last_modified)
        perform("GET", url, headers, to: to, etag: etag, last_modified: last_modified,
          cached: cached, cookies: cookies, tls: tls, ca_file: ca_file)
      end

      def head(url : String, headers : HTTP::Headers? = nil, *, etag : String? = nil,
               last_modified : String? = nil, tls : HTTP::Client::TLSContext = nil,
               ca_file : String? = nil, cookies : HTTP::Cookies? = nil) : Result
        if file_url?(url)
          return file_head(url)
        end
        perform("HEAD", url, headers, etag: etag, last_modified: last_modified,
          cookies: cookies, tls: tls, ca_file: ca_file)
      end

      def request(method : String | Symbol, url : String, headers : HTTP::Headers? = nil, *,
                  form : Hash(String, String) | NamedTuple | URI::Params | String | IO | Nil = nil,
                  body : HTTP::Client::BodyType = nil, cookies : HTTP::Cookies? = nil,
                  etag : String? = nil, last_modified : String? = nil,
                  tls : HTTP::Client::TLSContext = nil, ca_file : String? = nil) : Result
        verb = method.to_s.upcase
        payload, content_type = prepare_body(form, body)
        perform(verb, url, headers, etag: etag, last_modified: last_modified,
          payload: payload, content_type: content_type, cookies: cookies,
          tls: tls, ca_file: ca_file)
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

      private def finish(url : String, result : Result, to : String?, cacheable : Bool) : Result
        if result.success?
          if cacheable && (cache = @cache) && !result.not_modified?
            cache.write(url, Entry.new(result.etag, result.last_modified, result.sha256, result.bytes,
              result.fetched_at, result.body, result.path))
          end
          return result
        end
        raise HTTPError.new(result) if raise_on_error?
        result
      end

      private def perform(method : String, url : String, headers : HTTP::Headers?,
                          to : String? = nil, etag : String? = nil, last_modified : String? = nil,
                          cached : Entry? = nil, payload : HTTP::Client::BodyType = nil,
                          content_type : String? = nil, cookies : HTTP::Cookies? = nil,
                          tls : HTTP::Client::TLSContext = nil, ca_file : String? = nil) : Result
        jar = cookies || @cookies
        context = resolve_tls(tls, ca_file)
        attempt = 0
        loop do
          attempt += 1
          begin
            result = follow(url, method, headers, to, etag, last_modified, cached,
              payload, content_type, jar, context)
            result.attempts = attempt
            if retryable_status?(result.status) && attempt <= @retries
              pause(retry_after(result.headers) || backoff(attempt))
              next
            end
            return finish(url, result, to, cacheable: method == "GET")
          rescue ex : IO::Error | NETWORK_ERRORS
            raise NetworkError.new("#{method} #{url} failed after #{attempt} attempt(s): #{ex.message}", cause: ex) if attempt > @retries
            pause(backoff(attempt))
          end
        end
      end

      private def follow(url : String, initial_method : String, headers : HTTP::Headers?,
                         to : String?, etag : String?, last_modified : String?, cached : Entry?,
                         initial_payload : HTTP::Client::BodyType, initial_content_type : String?,
                         cookies : HTTP::Cookies?, tls : HTTP::Client::TLSContext) : Result
        origin = URI.parse(url)
        current = origin
        visited = [] of String
        method = initial_method
        payload = initial_payload
        content_type = initial_content_type
        loop do
          unless {"http", "https"}.includes?(current.scheme)
            raise Error.new("#{method} #{url}: unsupported URL #{current}")
          end
          same_origin = current.scheme == origin.scheme && current.host == origin.host && current.port == origin.port
          result = request_once(current, method, headers, same_origin, to, etag, last_modified,
            cached, payload, content_type, cookies, tls)
          if REDIRECTS.includes?(result.status) && (location = result.headers["Location"]?)
            if visited.size >= @max_redirects
              raise TooManyRedirects.new("#{method} #{url}: more than #{@max_redirects} redirect(s)")
            end
            current = current.resolve(location)
            visited << current.to_s
            if redirected_to_get?(result.status, method)
              method = "GET"
              payload = nil
              content_type = nil
            end
            next
          end
          result.redirects = visited
          result.method = method
          return result
        end
      end

      private def redirected_to_get?(status : Int32, method : String) : Bool
        return false if method == "GET" || method == "HEAD"
        status == 303 || ((status == 301 || status == 302) && method == "POST")
      end

      private def request_once(uri : URI, method : String, headers : HTTP::Headers?, credentials : Bool,
                               to : String?, etag : String?, last_modified : String?, cached : Entry?,
                               payload : HTTP::Client::BodyType, content_type : String?,
                               cookies : HTTP::Cookies?, tls : HTTP::Client::TLSContext) : Result
        req_headers = @headers.dup
        headers.try &.each { |key, values| req_headers[key] = values }
        if content_type && !req_headers.has_key?("Content-Type")
          req_headers["Content-Type"] = content_type
        end
        unless credentials
          req_headers.delete("Authorization")
          req_headers.delete("Cookie")
        end
        if credentials && cookies && !cookies.empty?
          cookies.add_request_headers(req_headers)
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
        if offset == 0
          req_headers["If-None-Match"] = etag if etag
          req_headers["If-Modified-Since"] = last_modified if last_modified
        end

        context = uri.scheme == "https" ? tls : nil
        client = HTTP::Client.new(uri, context)
        client.connect_timeout = @connect_timeout
        client.read_timeout = @read_timeout
        client.compress = false if to
        result = begin
          client.exec(method, uri.request_target, req_headers, payload) do |response|
            cookies.try(&.fill_from_server_headers(response.headers)) if credentials
            handle(uri, method, response, to, part, offset, cached, etag, last_modified)
          end
        ensure
          client.close
        end
        if result.status == 416 && part && offset > 0
          discard_part(part)
          return request_once(uri, method, headers, credentials, to, etag, last_modified, cached,
            payload, content_type, cookies, tls)
        end
        result
      end

      private def handle(uri : URI, method : String, response : HTTP::Client::Response, to : String?,
                         part : String?, offset : Int64, cached : Entry?, etag : String?,
                         last_modified : String?) : Result
        status = response.status_code
        now = Time.utc
        if status == 304
          return not_modified(uri, response, to, cached, etag, last_modified, now)
        end
        if method == "HEAD"
          return Result.new(uri.to_s, status, response.headers, nil, nil, nil, 0_i64, now)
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
                               cached : Entry?, requested_etag : String?,
                               requested_last_modified : String?, now : Time) : Result
        etag = cached.try(&.etag) || requested_etag
        last_modified = cached.try(&.last_modified) || requested_last_modified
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
          buffer = uninitialized UInt8[STREAM_CHUNK]
          while (count = body.read(buffer.to_slice)) > 0
            chunk = buffer.to_slice[0, count]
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
        buffer = uninitialized UInt8[STREAM_CHUNK]
        while (count = io.read(buffer.to_slice)) > 0
          digest.update(buffer.to_slice[0, count])
        end
      end

      private def digest_hex(io : IO) : String
        digest = Digest::SHA256.new
        copy_digest(io, digest)
        digest.hexfinal
      end

      private def prepare_body(form : Hash(String, String) | NamedTuple | URI::Params | String | IO | Nil,
                               body : HTTP::Client::BodyType) : {HTTP::Client::BodyType, String?}
        if form
          raise ArgumentError.new("form and body cannot both be given") if body
          encoded = case form
                    when String
                      form
                    when IO
                      form.gets_to_end
                    when URI::Params
                      form.to_s
                    else
                      URI::Params.encode(form)
                    end
          {encoded, FORM_TYPE}
        else
          payload = body.is_a?(IO) ? body.gets_to_end : body
          {payload, nil}
        end
      end

      private def resolve_tls(tls : HTTP::Client::TLSContext, ca_file : String?) : HTTP::Client::TLSContext
        return tls if tls
        return build_tls(ca_file) if ca_file
        return @tls if @tls
        build_tls(@ca_file)
      end

      private def build_tls(ca_file : String?) : HTTP::Client::TLSContext
        return nil unless ca_file
        {% if flag?(:without_openssl) %}
          raise Error.new("TLS is not available in this build")
        {% else %}
          context = OpenSSL::SSL::Context::Client.new
          context.ca_certificates = ca_file
          context.add_x509_verify_flags(OpenSSL::SSL::X509VerifyFlags::PARTIAL_CHAIN)
          context
        {% end %}
      end

      private def file_url?(url : String) : Bool
        file = begin
          URI.parse(url).scheme.try(&.downcase) == "file"
        rescue URI::Error
          false
        end
        if file && !@allow_file_urls
          raise Error.new("#{url}: file:// URLs need allow_file_urls: true")
        end
        file
      end

      private def file_path(url : String) : String
        uri = URI.parse(url)
        host = uri.host
        unless host.nil? || host.empty? || host == "localhost"
          raise Error.new("GET #{url}: unsupported URL #{uri}")
        end
        path = URI.decode(uri.path)
        raise Error.new("GET #{url}: unsupported URL #{uri}") if path.empty?
        path
      rescue ex : URI::Error
        raise Error.new("GET #{url}: #{ex.message}", cause: ex)
      end

      private def file_fetch(url : String, to : String?) : Result
        path = file_path(url)
        now = Time.utc
        begin
          if to
            part = "#{to}.part"
            digest = Digest::SHA256.new
            total = 0_i64
            begin
              File.open(path, "rb") do |source|
                File.open(part, "wb") do |dest|
                  total = copy_stream(source, dest, digest, url, 0_i64)
                end
              end
              File.rename(part, to)
            rescue ex
              discard_part(part)
              raise ex
            end
            File.delete?(validator_path(part))
            Result.new(url, 200, HTTP::Headers.new, nil, to, digest.hexfinal, total, now,
              content_length: total)
          else
            digest = Digest::SHA256.new
            io = IO::Memory.new
            total = File.open(path, "rb") do |source|
              copy_stream(source, io, digest, url, 0_i64)
            end
            Result.new(url, 200, HTTP::Headers.new, io.to_s, nil, digest.hexfinal, total, now,
              content_length: total)
          end
        rescue ex : TooLarge
          raise ex
        rescue ex : File::Error | IO::Error
          raise Error.new("GET #{url}: #{ex.message}", cause: ex)
        end
      end

      private def file_head(url : String) : Result
        path = file_path(url)
        size = begin
          File.size(path).to_i64
        rescue ex : File::Error
          raise Error.new("HEAD #{url}: #{ex.message}", cause: ex)
        end
        result = Result.new(url, 200, HTTP::Headers.new, nil, nil, nil, 0_i64, Time.utc, content_length: size)
        result.method = "HEAD"
        result
      end

      private def copy_stream(source : IO, sink : IO, digest : Digest::SHA256, url : String,
                              offset : Int64) : Int64
        total = offset
        buffer = uninitialized UInt8[STREAM_CHUNK]
        while (count = source.read(buffer.to_slice)) > 0
          chunk = buffer.to_slice[0, count]
          total += count
          if (max = @max_bytes) && total > max
            raise TooLarge.new("GET #{url}: body is larger than #{max} bytes")
          end
          digest.update(chunk)
          sink.write(chunk)
        end
        sink.flush
        total
      end
    end
  end
end
