require "html"
require "json"

module Saci
  # Exceptions raised by the dispatcher that map to HTTP statuses.
  class ParameterMissing < Exception
  end

  class RoutingError < Exception
  end

  class ActionNotFound < Exception
  end

  # Default exceptions app and the global error-reporter hook.
  #
  # Rails calls `config.exceptions_app` with a Rack env for unhandled
  # exceptions; Crystal's server hands middleware the request/response pair, so
  # Saci's app signature is:
  #
  # ```
  # Saci::Exceptions::App = Proc(HTTP::Server::Context, Int32, Exception?, Nil)
  # #                                                   status   exception
  # ```
  #
  # The default app renders HTML (`public/<status>.html` when the app has
  # one, else a built-in page) or text for 400/404/422/500. It is used
  # in production for responses that would otherwise be the framework's JSON
  # error body; in development the router's detailed page wins for local
  # requests. Assign a custom callable with:
  #
  # ```
  # Saci.configure do |config|
  #   config.exceptions_app = ->(context : HTTP::Server::Context, status : Int32, ex : Exception?) {
  #     context.response.status_code = status
  #     context.response.content_type = "text/plain"
  #     context.response.print("error #{status}")
  #   }
  # end
  # ```
  module Exceptions
    alias App = Proc(HTTP::Server::Context, Int32, Exception?, Nil)

    TITLES = {
      400 => "Bad Request",
      404 => "Not Found",
      422 => "Unprocessable Entity",
      500 => "Internal Server Error",
    }

    # The built-in production error page app. HTML is selected for browsers
    # (`Accept: text/html` or `*/*`); JSON/API clients get `text/plain`.
    def self.default_app : App
      App.new do |context, status, _exception|
        render_default(context, status)
      end
    end

    def self.render_default(context : HTTP::Server::Context, status : Int32) : Nil
      status = 500 unless TITLES.has_key?(status)
      response = context.response
      response.status_code = status
      response.headers.delete("Content-Encoding")
      response.headers.delete("Content-Length")
      response.headers.delete("ETag")
      response.headers.delete("Last-Modified")
      # The page replaces whatever the action rendered; the action's CSP
      # would block the error page's own inline styles.
      response.headers.delete("Content-Security-Policy")

      title = TITLES[status]
      if Middleware.wants_html?(context.request)
        response.content_type = "text/html; charset=utf-8"
        response.print(html_for(status, context.request))
      else
        response.content_type = "text/plain; charset=utf-8"
        response.print("#{status} #{title}\n")
      end
    end

    # The app's `public/<status>.html` (the generated error pages, under
    # `config.public_file_server.root`) when it exists, else the built-in
    # page.
    def self.html_for(status : Int32, request : HTTP::Request) : String
      if page = public_page(status)
        return page
      end
      html_page(status, TITLES[status]? || TITLES[500], request)
    end

    def self.public_page(status : Int32) : String?
      path = File.join(Saci.config.public_file_server.root, "#{status}.html")
      File.file?(path) ? File.read(path) : nil
    rescue File::Error
      nil
    end

    private def self.html_page(status : Int32, title : String, request : HTTP::Request) : String
      path = HTML.escape(request.path || "/")
      <<-HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>#{status} #{HTML.escape(title)}</title>
          <style>
            body { font-family: system-ui, -apple-system, sans-serif; margin: 4rem auto; max-width: 42rem; color: #222; }
            h1 { font-size: 2rem; margin-bottom: .25rem; }
            p { color: #555; }
            code { background: #f3f3f3; padding: .15rem .35rem; border-radius: 3px; }
          </style>
        </head>
        <body>
          <h1>#{status} #{HTML.escape(title)}</h1>
          <p>Saci could not complete <code>#{HTML.escape(request.method)} #{path}</code>.</p>
          <p>The server has been notified and will look into it.</p>
        </body>
        </html>
        HTML
    end

    # Request headers whose values are never shown on the development error
    # page (matched case-insensitively).
    REDACTED_HEADERS = [
      "authorization",
      "cookie",
      "x-api-key",
      "proxy-authorization",
    ]

    # :nodoc:
    record SourceExcerpt, path : String, line : Int32, start_line : Int32, lines : Array(String)

    # Renders the rich local-development HTML error page: status/exception
    # banner, source excerpt around the first application frame, clean and
    # full backtraces, and collapsible filtered request details. Every
    # dynamic value is HTML-escaped; production error pages are not affected.
    def self.dev_page(context : HTTP::Server::Context, exception : Exception, status : Int32 = 500) : String
      request = context.request
      path = request.path || "/"
      title = TITLES[status]? || HTTP::Status.new(status).description || "Error"
      raw_trace = exception.backtrace? || [] of String
      clean_trace = BacktraceCleaner.clean(raw_trace)
      source_html = render_source(source_excerpt(clean_trace))
      app_trace_html = render_trace(clean_trace, "No application frames.")
      full_trace_html = render_trace(raw_trace, "No backtrace available.")
      params = filtered_params(request)
      params_html = render_pairs(params.map { |key, value| {key, value} }, "No request parameters.")
      headers_html = render_pairs(safe_headers(request), "No request headers.")
      query_text = filtered_query(request.query)
      query_text = "-" if query_text.empty?
      metadata = [
        {"Method", request.method},
        {"Path", path},
        {"Query", query_text},
        {"Remote IP", remote_ip(context)},
        {"Environment", Saci.env},
        {"Saci version", Saci::VERSION},
      ] of {String, String}
      metadata_html = render_pairs(metadata, "No request metadata.")
      escaped_method = HTML.escape(request.method)
      escaped_path = HTML.escape(path)
      escaped_class = HTML.escape(exception.class.to_s)
      escaped_message = HTML.escape(exception.message.to_s)
      escaped_title = HTML.escape(title)
      <<-HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>#{status} #{escaped_title} — #{escaped_class}</title>
          <style>
            :root {
              color-scheme: light dark;
              --bg: #f6f8fa; --panel: #ffffff; --text: #1b1f24; --muted: #57606a;
              --border: #d0d7de; --accent: #b42318; --accent-bg: #fef3f2;
              --code-bg: #f1f4f8; --highlight: #fff3b0; --link: #0550ae;
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --bg: #0d1117; --panel: #161b22; --text: #e6edf3; --muted: #8b949e;
                --border: #30363d; --accent: #ff7b72; --accent-bg: #2d1517;
                --code-bg: #0b0f14; --highlight: #4a3f16; --link: #79c0ff;
              }
            }
            * { box-sizing: border-box; }
            body {
              margin: 0; padding: 2rem 1.25rem 4rem; background: var(--bg); color: var(--text);
              font: 14px/1.55 system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
            }
            main { max-width: 76rem; margin: 0 auto; }
            .banner {
              max-width: 76rem; margin: 0 auto 1.25rem; padding: 1.25rem 1.5rem;
              background: var(--panel); border: 1px solid var(--border);
              border-left: 5px solid var(--accent); border-radius: 8px;
            }
            .status { color: var(--accent); font-weight: 700; font-size: 1rem; letter-spacing: .02em; }
            .banner h1 { margin: .3rem 0 .5rem; font-size: 1.45rem; word-break: break-word; }
            .message {
              margin: .5rem 0 1rem; padding: .75rem; background: var(--accent-bg);
              border-radius: 6px; white-space: pre-wrap; word-break: break-word; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
            }
            .request-line { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; color: var(--muted); }
            .request-line .method { color: var(--text); font-weight: 700; }
            .panel {
              margin: 1rem 0; padding: 1rem 1.25rem; background: var(--panel);
              border: 1px solid var(--border); border-radius: 8px;
            }
            details.panel { padding: 0; }
            details.panel > summary {
              cursor: pointer; padding: .85rem 1.25rem; font-weight: 600; user-select: none;
            }
            details.panel > :not(summary) { margin-left: 1.25rem; margin-right: 1.25rem; }
            details.panel > :last-child { margin-bottom: 1rem; }
            h2 { font-size: 1rem; margin: .25rem 0 .75rem; }
            .source-path { margin: 0 0 .5rem; color: var(--muted); font-family: ui-monospace, monospace; font-size: .85rem; }
            pre, code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
            pre.code {
              margin: 0; padding: .75rem; overflow-x: auto; background: var(--code-bg);
              border: 1px solid var(--border); border-radius: 6px; font-size: 12.5px; line-height: 1.5;
            }
            pre.code .line { display: block; white-space: pre; }
            pre.code .error-line { background: var(--highlight); }
            pre.code .lineno { display: inline-block; min-width: 3.5rem; color: var(--muted); user-select: none; }
            ol.trace { margin: 0; padding-left: 1.6rem; }
            ol.trace li { margin: .3rem 0; word-break: break-word; }
            ol.trace code { font-size: 12.5px; }
            table.pairs { width: 100%; border-collapse: collapse; font-size: 13px; }
            table.pairs th, table.pairs td {
              text-align: left; vertical-align: top; padding: .4rem .5rem;
              border-top: 1px solid var(--border); word-break: break-word;
            }
            table.pairs th { width: 12rem; color: var(--muted); font-weight: 600; }
            table.pairs td code { white-space: pre-wrap; }
            .empty { color: var(--muted); }
            a { color: var(--link); }
          </style>
        </head>
        <body>
          <header class="banner">
            <div class="status">#{status} #{escaped_title}</div>
            <h1>#{escaped_class}</h1>
            <p class="message">#{escaped_message}</p>
            <div class="request-line">#{escaped_method} #{escaped_path}</div>
          </header>
          <main>
            #{source_html}
            <section class="panel">
              <h2>Application Trace</h2>
              #{app_trace_html}
            </section>
            <details class="panel">
              <summary>Full Trace</summary>
              #{full_trace_html}
            </details>
            <details class="panel">
              <summary>Filtered Params</summary>
              #{params_html}
            </details>
            <details class="panel">
              <summary>Request Headers</summary>
              #{headers_html}
            </details>
            <details class="panel">
              <summary>Request Metadata</summary>
              #{metadata_html}
            </details>
          </main>
        </body>
        </html>
        HTML
    end

    private def self.render_source(excerpt : SourceExcerpt?) : String
      return "" unless excerpt
      String.build do |io|
        io << %(<section class="panel source">\n)
        io << %(<h2>Source Code</h2>\n)
        io << %(<p class="source-path">#{HTML.escape(excerpt.path)}:#{excerpt.line}</p>\n)
        io << %(<pre class="code">)
        width = (excerpt.start_line + excerpt.lines.size - 1).to_s.size
        excerpt.lines.each_with_index do |line, index|
          number = excerpt.start_line + index
          cls = number == excerpt.line ? "line error-line" : "line"
          io << %(<span class="#{cls}"><span class="lineno">#{number.to_s.rjust(width)}</span> #{HTML.escape(line)}</span>\n)
        end
        io << "</pre>\n</section>\n"
      end
    end

    private def self.render_trace(frames : Array(String), empty_message : String) : String
      if frames.empty?
        return %(<p class="empty">#{HTML.escape(empty_message)}</p>\n)
      end
      String.build do |io|
        io << %(<ol class="trace">\n)
        frames.each do |frame|
          io << %(<li><code>#{HTML.escape(frame)}</code></li>\n)
        end
        io << "</ol>\n"
      end
    end

    private def self.render_pairs(pairs : Array({String, String}), empty_message : String) : String
      if pairs.empty?
        return %(<p class="empty">#{HTML.escape(empty_message)}</p>\n)
      end
      String.build do |io|
        io << %(<table class="pairs">\n<tbody>\n)
        pairs.each do |key, value|
          io << %(<tr><th>#{HTML.escape(key)}</th><td><code>#{HTML.escape(value)}</code></td></tr>\n)
        end
        io << "</tbody>\n</table>\n"
      end
    end

    private def self.source_excerpt(frames : Array(String)) : SourceExcerpt?
      frames.each do |frame|
        parsed = parse_frame(frame)
        next unless parsed
        path, line = parsed
        content = read_source(path)
        next unless content
        lines = content.split('\n')
        next if line < 1 || line > lines.size
        start_line = Math.max(1, line - 6)
        end_line = Math.min(lines.size, line + 6)
        excerpt_lines = [] of String
        (start_line..end_line).each { |number| excerpt_lines << lines[number - 1] }
        return SourceExcerpt.new(path, line, start_line, excerpt_lines)
      end
      nil
    end

    private def self.parse_frame(frame : String) : {String, Int32}?
      idx = frame.index(".cr:")
      return nil unless idx && idx > 0
      path = frame[0...(idx + 3)]
      pos = idx + 4
      num = 0
      digits = 0
      while pos < frame.bytesize
        b = frame.byte_at(pos)
        break unless 48_u8 <= b <= 57_u8
        num = num * 10 + (b - 48_u8)
        digits += 1
        pos += 1
      end
      return nil if digits == 0
      if pos < frame.bytesize && frame.byte_at(pos) == 58_u8 # ':'
        pos += 1
        col_digits = 0
        while pos < frame.bytesize && (48_u8 <= frame.byte_at(pos) <= 57_u8)
          col_digits += 1
          pos += 1
        end
        return nil if col_digits == 0
      end
      return nil unless pos == frame.bytesize || frame.byte_at(pos).unsafe_chr.ascii_whitespace?
      {path, num}
    end

    private def self.read_source(path : String) : String?
      File.read(path)
    rescue File::Error
      nil
    end

    private def self.filtered_params(request : HTTP::Request) : Hash(String, String)
      values = {} of String => String
      if query = request.query
        unless query.empty?
          begin
            HTTP::Params.parse(query).each { |key, value| values[key] = value }
          rescue
          end
        end
      end
      raw = begin
        request.raw_body
      rescue
        ""
      end
      unless raw.empty?
        content_type = (request.headers["Content-Type"]? || "").downcase
        if content_type.includes?("application/json")
          begin
            flatten_json(JSON.parse(raw), "", values)
          rescue JSON::ParseException
          end
        elsif content_type.includes?("application/x-www-form-urlencoded") ||
              (content_type.empty? && raw.includes?('=') && !raw.lstrip.starts_with?('{'))
          begin
            HTTP::Params.parse(raw).each { |key, value| values[key] = value }
          rescue
          end
        end
      end
      Saci.filter_params(values)
    end

    private def self.flatten_json(value : JSON::Any, prefix : String, values : Hash(String, String)) : Nil
      if hash = value.as_h?
        hash.each do |key, child|
          child_prefix = prefix.empty? ? key : "#{prefix}.#{key}"
          flatten_json(child, child_prefix, values)
        end
      elsif array = value.as_a?
        if array.empty?
          values[prefix] = "[]" unless prefix.empty?
        else
          array.each_with_index do |child, index|
            flatten_json(child, "#{prefix}[#{index}]", values)
          end
        end
      elsif !prefix.empty?
        values[prefix] = case scalar = value.raw
                         when String then scalar
                         when Nil    then "null"
                         else             scalar.to_s
                         end
      end
    end

    private def self.filtered_query(query : String?) : String
      return "" unless query && !query.empty?
      pairs = [] of {String, String}
      begin
        HTTP::Params.parse(query).each { |key, value| pairs << {key, value} }
      rescue
        return ""
      end
      return "" if pairs.empty?
      values = {} of String => String
      pairs.each { |key, value| values[key] = value }
      filtered = Saci.filter_params(values)
      String.build do |io|
        pairs.each_with_index do |pair, index|
          key = pair[0]
          io << '&' if index > 0
          io << key << '=' << (filtered[key]? || "[FILTERED]")
        end
      end
    end

    private def self.safe_headers(request : HTTP::Request) : Array({String, String})
      headers = [] of {String, String}
      request.headers.each do |name, values|
        value = REDACTED_HEADERS.includes?(name.downcase) ? "[FILTERED]" : values.join(", ")
        headers << {name, value}
      end
      headers
    end

    private def self.remote_ip(context : HTTP::Server::Context) : String
      case address = context.remote_address
      when Socket::IPAddress then address.address
      when Nil               then "-"
      else                        address.to_s
      end
    end
  end

  # Optional global error reporter.
  # The router calls this for unhandled server errors. Reporting failures are
  # swallowed so a broken reporter cannot break the response.
  @@error_reporter : Proc(Exception, Nil)? = nil
  @@error_reporter_mutex = Mutex.new

  def self.error_reporter : Proc(Exception, Nil)?
    @@error_reporter_mutex.synchronize { @@error_reporter }
  end

  def self.error_reporter=(reporter : Nil) : Nil
    @@error_reporter_mutex.synchronize { @@error_reporter = nil }
  end

  # Accepts callbacks whose last expression is not necessarily `Nil` (for
  # example `errors << ex`), wrapping them to keep the internal type simple.
  def self.error_reporter=(reporter : Proc(Exception, T)) : Nil forall T
    wrapped = Proc(Exception, Nil).new do |exception|
      reporter.call(exception)
      nil
    end
    @@error_reporter_mutex.synchronize { @@error_reporter = wrapped }
  end

  def self.report_error(exception : Exception) : Nil
    reporter = error_reporter
    return unless reporter
    reporter.call(exception)
  rescue
    # Error reporting must never mask the original failure.
  end
end
