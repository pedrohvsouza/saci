require "uri"

module Saci
  # Development-time check for markup the response's own
  # Content-Security-Policy will block. Browsers only report CSP violations
  # in their console, so a page with an inline `<style>`, a `style="..."`
  # attribute or a Google Fonts stylesheet renders without any server-side
  # sign that something is off. Each problem is logged once per path:
  #
  # ```text
  # CSP: GET / has an inline <style> without a nonce, blocked by style-src 'self'. ...
  # ```
  #
  # On by default in development only; `Saci::SecureHeaders.csp_warnings = true/false`
  # forces it. The scan is heuristic (regular expressions over the HTML
  # body), so it may miss markup built at runtime by JavaScript.
  module SecureHeaders
    @@csp_warnings : Bool? = nil
    @@csp_warned = Set(String).new
    @@csp_warned_mutex = Mutex.new
    CSP_WARNED_LIMIT = 1000

    # nil = automatic (development only).
    def self.csp_warnings? : Bool
      value = @@csp_warnings
      value.nil? ? Saci.development? : value
    end

    def self.csp_warnings=(value : Bool?) : Nil
      @@csp_warnings = value
    end

    # Forgets which warnings were already logged (spec isolation).
    def self.reset_csp_warnings! : Nil
      @@csp_warned_mutex.synchronize { @@csp_warned.clear }
    end

    # Logs (once per path and problem) what *policy* would block in *html*.
    @[NoInline]
    def self.warn_csp_violations(request : HTTP::Request, response : HTTP::Server::Response, html : String) : Nil
      return unless csp_warnings?
      policy = response.headers[CSP_HEADER]?
      return if policy.nil? || policy.strip.empty?
      label = "#{request.method} #{request.path}"
      csp_violations(policy, html, request.headers["Host"]?).each do |problem|
        key = "#{label}|#{problem}"
        fresh = @@csp_warned_mutex.synchronize do
          next false if @@csp_warned.includes?(key)
          @@csp_warned.clear if @@csp_warned.size >= CSP_WARNED_LIMIT
          @@csp_warned << key
          true
        end
        Saci.logger.warn { "CSP: #{label} #{problem}" } if fresh
      end
    rescue
      # A heuristic warning must never break a response.
    end

    # Problems *policy* causes for *html*, as human-readable sentences.
    # `host` (the request's `Host`) lets absolute same-origin URLs count as
    # `'self'`.
    def self.csp_violations(policy : String, html : String, host : String? = nil) : Array(String)
      directives = parse_csp(policy)
      problems = [] of String
      # Script bodies are code, not markup: "<script" or "style=" inside
      # inline JavaScript (comments, strings) must not count as tags.
      html = strip_script_bodies(html)

      if sources = csp_directive(directives, "style-src-elem", "style-src", "default-src")
        csp_scan_tag(html, "style") do |attrs|
          next if csp_inline_allowed?(sources, csp_attribute(attrs, "nonce"))
          problems << "has an inline <style> without a nonce, blocked by #{csp_describe(directives, "style-src-elem", "style-src", "default-src")}. " \
                      "Move it to a stylesheet, or add 'nonce' to style-src and nonce=\"<%= csp_nonce %>\" to the tag."
          break
        end
        csp_scan_tag(html, "link") do |attrs|
          next unless (csp_attribute(attrs, "rel") || "").downcase.split.includes?("stylesheet")
          next unless href = csp_attribute(attrs, "href")
          next unless url = csp_external_url(href, host)
          next if csp_url_allowed?(sources, url)
          problems << "loads the stylesheet #{href} from #{csp_origin(url)}, blocked by #{csp_describe(directives, "style-src-elem", "style-src", "default-src")}. " \
                      "Add #{csp_origin(url)} to style-src."
          if url.host.try(&.downcase) == "fonts.googleapis.com"
            fonts = csp_directive(directives, "font-src", "default-src")
            gstatic = URI.parse("https://fonts.gstatic.com/")
            if fonts && !csp_url_allowed?(fonts, gstatic)
              problems << "uses Google Fonts; the font files come from https://fonts.gstatic.com, which #{csp_describe(directives, "font-src", "default-src")} blocks. " \
                          "Add https://fonts.gstatic.com to font-src."
            end
          end
        end
      end

      if sources = csp_directive(directives, "style-src-attr", "style-src", "default-src")
        if csp_has_style_attribute?(html) && !csp_inline_allowed?(sources, nil)
          problems << "has style=\"...\" attributes, which #{csp_describe(directives, "style-src-attr", "style-src", "default-src")} blocks (nonces do not cover attributes). " \
                      "Move the rules into a stylesheet (CSS classes or custom properties set there)."
        end
      end

      if sources = csp_directive(directives, "script-src-elem", "script-src", "default-src")
        reported_inline = false
        csp_scan_tag(html, "script") do |attrs|
          if src = csp_attribute(attrs, "src")
            next unless url = csp_external_url(src, host)
            next if csp_url_allowed?(sources, url)
            problems << "loads the script #{src} from #{csp_origin(url)}, blocked by #{csp_describe(directives, "script-src-elem", "script-src", "default-src")}. " \
                        "Add #{csp_origin(url)} to script-src."
          else
            next if reported_inline
            type = (csp_attribute(attrs, "type") || "").downcase
            # Data blocks (JSON, import maps are scripts though) never execute.
            next if type == "application/json" || type == "application/ld+json" || type == "text/template"
            next if csp_inline_allowed?(sources, csp_attribute(attrs, "nonce"))
            reported_inline = true
            problems << "has an inline <script> without a nonce, blocked by #{csp_describe(directives, "script-src-elem", "script-src", "default-src")}. " \
                        "Move it to a file, or add 'nonce' to script-src and nonce=\"<%= csp_nonce %>\" to the tag."
          end
        end
      end

      if sources = csp_directive(directives, "script-src-attr", "script-src", "default-src")
        if csp_has_handler_attribute?(html) && !csp_inline_allowed?(sources, nil)
          problems << "has inline event handlers (onclick=...), which #{csp_describe(directives, "script-src-attr", "script-src", "default-src")} blocks. " \
                      "Attach the handlers from a script file instead."
        end
      end

      if sources = csp_directive(directives, "img-src", "default-src")
        csp_scan_tag(html, "img") do |attrs|
          next unless src = csp_attribute(attrs, "src")
          next unless url = csp_external_url(src, host)
          next if csp_url_allowed?(sources, url)
          problems << "loads the image #{src} from #{csp_origin(url)}, blocked by #{csp_describe(directives, "img-src", "default-src")}. " \
                      "Add #{csp_origin(url)} to img-src."
        end
      end

      problems.uniq
    end

    # *html* with the content of every `<script>` element removed (tags
    # kept), so the scans above only see real markup.
    def self.strip_script_bodies(html : String) : String
      bytes = html.to_slice
      size = bytes.size
      first_open = csp_find_open_tag(bytes, size, 0, "script")
      return html unless first_open
      String.build(size) do |io|
        pos = 0
        open_range = first_open
        while open_range
          _tag_start, open_end = open_range
          io.write(bytes[pos, open_end - pos])
          close_range = csp_find_script_close(bytes, size, open_end)
          unless close_range
            pos = size
            break
          end
          close_start, close_end = close_range
          io.write(bytes[close_start, close_end - close_start])
          pos = close_end
          open_range = csp_find_open_tag(bytes, size, pos, "script")
        end
        io.write(bytes[pos, size - pos]) if pos < size
      end
    end

    # `"default-src 'self'; style-src 'self' https:"` -> directive => sources.
    def self.parse_csp(policy : String) : Hash(String, Array(String))
      directives = {} of String => Array(String)
      policy.split(';').each do |part|
        tokens = part.split
        next if tokens.empty?
        name = tokens.shift.downcase
        directives[name] = tokens unless directives.has_key?(name)
      end
      directives
    end

    private def self.csp_directive(directives : Hash(String, Array(String)), *names : String) : Array(String)?
      names.each { |name| return directives[name] if directives.has_key?(name) }
      nil
    end

    private def self.csp_describe(directives : Hash(String, Array(String)), *names : String) : String
      names.each do |name|
        if sources = directives[name]?
          return sources.empty? ? name : "#{name} #{sources.join(' ')}"
        end
      end
      names.last
    end

    # Inline content runs only with `'unsafe-inline'` and no nonce/hash
    # source (their presence disables `'unsafe-inline'`), or with a nonce
    # that matches the element's.
    private def self.csp_inline_allowed?(sources : Array(String), nonce : String?) : Bool
      lowered = sources.map(&.downcase)
      if nonce && !nonce.empty?
        return true if sources.includes?("'nonce-#{nonce}'")
      end
      has_nonce_or_hash = lowered.any? { |s| s.starts_with?("'nonce-") || s.starts_with?("'sha256-") || s.starts_with?("'sha384-") || s.starts_with?("'sha512-") }
      lowered.includes?("'unsafe-inline'") && !has_nonce_or_hash
    end

    private def self.csp_url_allowed?(sources : Array(String), url : URI) : Bool
      scheme = (url.scheme || "https").downcase
      host = (url.host || "").downcase
      sources.any? do |raw|
        source = raw.downcase
        case source
        when "*"
          {"http", "https", "ws", "wss"}.includes?(scheme)
        when "'none'", "'self'", "'unsafe-inline'", "'unsafe-eval'", "'strict-dynamic'", "'unsafe-hashes'", "'report-sample'", "'wasm-unsafe-eval'"
          false
        else
          if source.ends_with?(':') && !source.includes?('/')
            source.rchop == scheme || (source == "http:" && scheme == "https")
          elsif source.starts_with?('\'')
            false
          else
            csp_host_source_matches?(source, scheme, host)
          end
        end
      end
    end

    private def self.csp_host_source_matches?(source : String, scheme : String, host : String) : Bool
      rest = source
      if idx = rest.index("://")
        source_scheme = rest[0, idx]
        rest = rest[(idx + 3)..]
        return false unless source_scheme == scheme || (source_scheme == "http" && scheme == "https")
      end
      source_host = rest.split('/', 2).first.split(':', 2).first
      return false if source_host.empty?
      if source_host.starts_with?("*.")
        host.ends_with?(source_host[1..])
      else
        host == source_host
      end
    end

    # Absolute URL for *value* when it points at another origin; nil for
    # relative and same-origin URLs (both covered by `'self'`).
    private def self.csp_external_url(value : String, host : String?) : URI?
      candidate = value.strip
      candidate = "https:#{candidate}" if candidate.starts_with?("//")
      return nil unless candidate.starts_with?("http://") || candidate.starts_with?("https://")
      url = URI.parse(candidate)
      url_host = url.host
      return nil if url_host.nil?
      if request_host = host
        return nil if request_host.downcase == url_host.downcase || request_host.downcase.split(':').first == url_host.downcase
      end
      url
    rescue URI::Error
      nil
    end

    private def self.csp_origin(url : URI) : String
      "#{url.scheme}://#{url.host}#{url.port ? ":#{url.port}" : ""}"
    end

    private def self.csp_ascii_ws?(b : UInt8) : Bool
      b == 32_u8 || b == 9_u8 || b == 10_u8 || b == 13_u8 || b == 12_u8 || b == 11_u8
    end

    private def self.csp_ascii_word?(b : UInt8) : Bool
      (65_u8 <= b <= 90_u8) || (97_u8 <= b <= 122_u8) || (48_u8 <= b <= 57_u8) || b == 95_u8
    end

    private def self.csp_ascii_letter?(b : UInt8) : Bool
      (65_u8 <= b <= 90_u8) || (97_u8 <= b <= 122_u8)
    end

    private def self.csp_ascii_lower(b : UInt8) : UInt8
      (65_u8 <= b <= 90_u8) ? (b + 32_u8) : b
    end

    private def self.csp_match_ci?(bytes : Bytes, size : Int32, pos : Int32, lower_lit : String) : Bool
      lit = lower_lit.to_slice
      return false if pos + lit.size > size
      i = 0
      while i < lit.size
        return false unless csp_ascii_lower(bytes[pos + i]) == lit[i]
        i += 1
      end
      true
    end

    private def self.csp_find_open_tag(bytes : Bytes, size : Int32, start : Int32, tag_lower : String) : {Int32, Int32}?
      i = start
      tlen = tag_lower.bytesize
      while i < size
        if bytes[i] == 60_u8 && csp_match_ci?(bytes, size, i + 1, tag_lower) # '<'
          after = i + 1 + tlen
          if after < size && !csp_ascii_word?(bytes[after])
            gt = after
            while gt < size && bytes[gt] != 62_u8 # '>'
              gt += 1
            end
            return {i, gt + 1} if gt < size
            return nil
          end
        end
        i += 1
      end
      nil
    end

    private def self.csp_find_script_close(bytes : Bytes, size : Int32, start : Int32) : {Int32, Int32}?
      i = start
      while i + 8 < size
        if bytes[i] == 60_u8 && bytes[i + 1] == 47_u8 && csp_match_ci?(bytes, size, i + 2, "script")
          j = i + 8
          while j < size && csp_ascii_ws?(bytes[j])
            j += 1
          end
          return {i, j + 1} if j < size && bytes[j] == 62_u8
        end
        i += 1
      end
      nil
    end

    private def self.csp_scan_tag(html : String, tag_lower : String, & : String ->) : Nil
      bytes = html.to_slice
      size = bytes.size
      tlen = tag_lower.bytesize
      pos = 0
      while range = csp_find_open_tag(bytes, size, pos, tag_lower)
        tag_start, tag_end = range
        attrs_start = tag_start + 1 + tlen
        attrs_len = (tag_end - 1) - attrs_start
        yield String.new(bytes[attrs_start, attrs_len])
        pos = tag_end
      end
    end

    private def self.csp_scan_element_attrs(html : String, & : Bytes, Int32, Int32 -> Bool) : Bool
      bytes = html.to_slice
      size = bytes.size
      i = 0
      while i < size
        if bytes[i] == 60_u8 && i + 1 < size && csp_ascii_letter?(bytes[i + 1])
          j = i + 2
          while j < size && (csp_ascii_letter?(bytes[j]) || (48_u8 <= bytes[j] <= 57_u8) || bytes[j] == 45_u8)
            j += 1
          end
          if j < size && !csp_ascii_word?(bytes[j])
            gt = j
            while gt < size && bytes[gt] != 62_u8
              gt += 1
            end
            if gt < size
              return true if yield bytes, j, gt
              i = gt + 1
              next
            end
          end
        end
        i += 1
      end
      false
    end

    private def self.csp_has_style_attribute?(html : String) : Bool
      csp_scan_element_attrs(html) do |bytes, from, to|
        i = from
        matched = false
        while i < to
          if csp_ascii_ws?(bytes[i]) && csp_match_ci?(bytes, to, i + 1, "style")
            j = i + 6
            while j < to && csp_ascii_ws?(bytes[j])
              j += 1
            end
            if j < to && bytes[j] == 61_u8 # '='
              matched = true
              break
            end
          end
          i += 1
        end
        matched
      end
    end

    private def self.csp_has_handler_attribute?(html : String) : Bool
      csp_scan_element_attrs(html) do |bytes, from, to|
        i = from
        matched = false
        while i < to
          if csp_ascii_ws?(bytes[i]) && csp_match_ci?(bytes, to, i + 1, "on")
            j = i + 3
            letters = 0
            while j < to && csp_ascii_letter?(bytes[j])
              letters += 1
              j += 1
            end
            if letters > 0
              while j < to && csp_ascii_ws?(bytes[j])
                j += 1
              end
              if j < to && bytes[j] == 61_u8 # '='
                matched = true
                break
              end
            end
          end
          i += 1
        end
        matched
      end
    end

    private def self.csp_attribute(attrs : String, name : String) : String?
      bytes = attrs.to_slice
      size = bytes.size
      nlen = name.bytesize
      i = 0
      while i < size
        if (i == 0 || csp_ascii_ws?(bytes[i - 1])) && csp_match_ci?(bytes, size, i, name)
          j = i + nlen
          while j < size && csp_ascii_ws?(bytes[j])
            j += 1
          end
          if j < size && bytes[j] == 61_u8 # '='
            j += 1
            while j < size && csp_ascii_ws?(bytes[j])
              j += 1
            end
            return nil if j >= size
            q = bytes[j]
            if q == 34_u8 || q == 39_u8 # '"' or '\''
              start = j + 1
              k = start
              while k < size && bytes[k] != q
                k += 1
              end
              return String.new(bytes[start, k - start]) if k < size
            else
              start = j
              k = start
              while k < size && !csp_ascii_ws?(bytes[k]) && bytes[k] != 62_u8
                k += 1
              end
              return String.new(bytes[start, k - start]) if k > start
            end
          end
        end
        i += 1
      end
      nil
    end
  end
end
