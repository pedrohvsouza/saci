require "http"

module Saci
  # Single byte-range requests (RFC 9110 §14) for file responses: used by
  # the static file server and `Controller#send_file`.
  #
  # Supported forms: `bytes=a-b`, `bytes=a-` and `bytes=-n`. A satisfiable
  # range answers `206 Partial Content` with `Content-Range`; a range past
  # the end answers `416` with `Content-Range: bytes */size`. Requests with
  # several ranges, malformed headers or other units get the whole file
  # (`200`), which the RFC allows. `If-Range` is honored: a strong `ETag`
  # match or an exact `Last-Modified` date keeps the range, anything else
  # sends the whole file. `HEAD` gets the headers `GET` would get.
  module HTTPRange
    record Span, first : Int64, last : Int64 do
      def size : Int64
        last - first + 1
      end
    end

    record Plan, status : Int32, offset : Int64, length : Int64

    MAX_RANGES = 100

    # Satisfiable spans of *header* for a body of *size* bytes. nil means
    # the header is ignored (malformed or another unit); an empty array
    # means nothing is satisfiable (`416`).
    def self.parse(header : String, size : Int64) : Array(Span)?
      unit, eq, specs = header.strip.partition('=')
      return nil if eq.empty? || unit.strip.downcase != "bytes"
      parts = specs.split(',').map(&.strip).reject(&.empty?)
      return nil if parts.empty? || parts.size > MAX_RANGES
      spans = [] of Span
      parts.each do |part|
        first_s, dash, last_s = part.partition('-')
        return nil if dash.empty?
        first_s, last_s = first_s.strip, last_s.strip
        if first_s.empty?
          suffix = digits(last_s)
          return nil unless suffix
          next if suffix == 0 || size == 0
          spans << Span.new({size - suffix, 0_i64}.max, size - 1)
        else
          first = digits(first_s)
          return nil unless first
          if last_s.empty?
            last = size - 1
          else
            last = digits(last_s)
            return nil unless last
            return nil if last < first
          end
          next if first >= size
          spans << Span.new(first, {last, size - 1}.min)
        end
      end
      spans
    end

    private def self.digits(value : String) : Int64?
      return nil if value.empty? || !value.each_char.all?(&.ascii_number?)
      value.to_i64?
    end

    # True when `If-Range` is absent or still matches the representation.
    # Entity tags use the strong comparison; dates must equal
    # `Last-Modified` to the second.
    def self.if_range_matches?(request : HTTP::Request, etag : String?, last_modified : Time?) : Bool
      value = request.headers["If-Range"]?
      return true unless value
      value = value.strip
      if value.starts_with?('"') || value.starts_with?("W/")
        return false if value.starts_with?("W/")
        return false unless tag = etag
        return !tag.starts_with?("W/") && tag == value
      end
      return false unless modified = last_modified
      return false unless time = HTTP.parse_time(value)
      time.to_unix == modified.to_unix
    end

    # Decides what to send for a body of *size* bytes.
    def self.plan(request : HTTP::Request, size : Int64, etag : String? = nil, last_modified : Time? = nil) : Plan
      full = Plan.new(200, 0_i64, size)
      return full unless request.method.in?("GET", "HEAD")
      return full unless header = request.headers["Range"]?
      return full unless if_range_matches?(request, etag, last_modified)
      spans = parse(header, size)
      return full unless spans
      return Plan.new(416, 0_i64, 0_i64) if spans.empty?
      return full unless spans.size == 1
      span = spans.first
      Plan.new(206, span.first, span.size)
    end

    # Sets status, `Accept-Ranges`, `Content-Length` and, for partial or
    # unsatisfiable answers, `Content-Range`.
    def self.apply(response : HTTP::Server::Response, plan : Plan, size : Int64) : Nil
      response.status_code = plan.status
      response.headers["Accept-Ranges"] = "bytes"
      case plan.status
      when 206
        response.headers["Content-Range"] = "bytes #{plan.offset}-#{plan.offset + plan.length - 1}/#{size}"
      when 416
        response.headers["Content-Range"] = "bytes */#{size}"
      end
      response.content_length = plan.length
    end

    # Plans, sets the headers and copies the selected bytes of *path*
    # (nothing for `HEAD` or `416`).
    def self.send_file(request : HTTP::Request, response : HTTP::Server::Response, path : String | Path, size : Int64, etag : String? = nil, last_modified : Time? = nil) : Plan
      plan = plan(request, size, etag, last_modified)
      apply(response, plan, size)
      if plan.status == 416
        response.headers.delete("Content-Type")
        return plan
      end
      return plan if request.method == "HEAD" || plan.length == 0
      File.open(path, "rb") do |file|
        file.read_buffering = false
        file.seek(plan.offset) if plan.offset > 0
        IO.copy(file, response, plan.length)
      end
      plan
    end

    # Strong validator for a file on disk (modification time and size).
    def self.file_etag(info : File::Info) : String
      time = info.modification_time
      %("#{time.to_unix.to_s(16)}#{time.nanosecond.to_s(16).rjust(8, '0')}-#{info.size.to_s(16)}")
    end
  end
end
