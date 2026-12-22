require "./permissions_policy"
require "./csp_nonce"
require "./csp_check"
require "./vite"

module Saci
  # Secure response headers, applied to every controller response unless
  # already set (so actions can override). Configure globally:
  #
  # ```
  # Saci::SecureHeaders.configure do |headers|
  #   headers["Content-Security-Policy"] = "default-src 'self'"
  #   headers.delete("X-Frame-Options")
  # end
  #
  # # replace the whole default set (Rails default_headers):
  # Saci::SecureHeaders.default_headers = {
  #   "Content-Security-Policy" => "default-src 'self'",
  # }
  # ```
  #
  # Extras: `permissions_policy`, `csp_nonce` interpolation (`'nonce'`
  # placeholder in a CSP value), conditional HSTS (when `Saci.force_ssl` or
  # `SecureHeaders.hsts = true`), and `regexp_timeout` (see below).
  #
  # The default CSP is `default-src 'self'`: inline `<style>`/`<script>`,
  # `style="..."` attributes and every external origin (Google Fonts, CDNs)
  # are blocked until the policy allows them. Generated apps spell the
  # policy out in `config/initializers/content_security_policy.cr`, and in
  # development each HTML response is checked against its policy, with a
  # log warning for markup the browser would block (`csp_check.cr`).
  module SecureHeaders
    DEFAULTS = {
      "X-Frame-Options"                   => "SAMEORIGIN",
      "X-Content-Type-Options"            => "nosniff",
      "X-Download-Options"                => "noopen",
      "X-Permitted-Cross-Domain-Policies" => "none",
      "Referrer-Policy"                   => "strict-origin-when-cross-origin",
      "Cross-Origin-Opener-Policy"        => "same-origin",
      "Cross-Origin-Resource-Policy"      => "same-site",
      "Content-Security-Policy"           => "default-src 'self'",
    }

    HSTS_HEADER = "Strict-Transport-Security"

    @@headers : Hash(String, String) = DEFAULTS.dup
    @@snapshot : Hash(String, String) = DEFAULTS.dup
    @@mutex = Mutex.new

    # nil = automatic (follows `Saci.force_ssl`); true/false force it.
    @@hsts : Bool? = nil
    @@hsts_max_age : Int32 = 31_536_000
    @@hsts_include_subdomains : Bool = true
    @@hsts_preload : Bool = false

    # Crystal's stdlib `Regexp` has no timeout/re2-style execution budget
    # (as of Crystal 1.22), so this setting is a documented no-op: it is
    # stored for configuration parity and future enforcement, but the
    # framework cannot interrupt a catastrophic backtrack. Keep user-supplied
    # patterns out of hot paths / bound input sizes instead.
    @@regexp_timeout : Time::Span? = nil

    def self.configure(& : Hash(String, String) ->) : Nil
      @@mutex.synchronize do
        begin
          yield @@headers
        ensure
          @@snapshot = @@headers.dup
        end
      end
    end

    def self.headers : Hash(String, String)
      @@mutex.synchronize { @@headers.dup }
    end

    def self.headers=(value : Hash(String, String)) : Nil
      @@mutex.synchronize do
        @@headers = value.dup
        @@snapshot = @@headers.dup
      end
    end

    # Rails `config.action_dispatch.default_headers` equivalent.
    def self.default_headers : Hash(String, String)
      headers
    end

    def self.default_headers=(value : Hash(String, String)) : Nil
      self.headers = value
    end

    # Restores every framework default (headers, permissions policy, HSTS
    # and nonce settings) — spec isolation.
    def self.reset! : Nil
      @@mutex.synchronize do
        @@headers = DEFAULTS.dup
        @@snapshot = @@headers.dup
        @@hsts = nil
        @@hsts_max_age = 31_536_000
        @@hsts_include_subdomains = true
        @@hsts_preload = false
        @@regexp_timeout = nil
        @@permissions_policy = {} of String => Array(String)
        @@permissions_snapshot = @@permissions_policy
      end
    end

    # Applies defaults (and the configured permissions policy / HSTS) to a
    # response. Values already present are never overwritten, so actions and
    # filters keep the final word.
    def self.apply!(response : HTTP::Server::Response) : Nil
      # `HTTP::Server` reuses one Response per keep-alive connection; clear
      # the previous request's nonce so each request gets a fresh one.
      response.saci_csp_nonce = nil
      snapshot = @@mutex.synchronize { @@snapshot }
      snapshot.each do |name, value|
        next if response.headers.has_key?(name)
        response.headers[name] = if name == CSP_HEADER
                                   interpolate_csp_nonce(value, response)
                                 else
                                   value
                                 end
      end
      apply_permissions_policy(response)
      apply_hsts(response)
      apply_vite_dev_csp!(response)
    end

    # Allows the Vite dev server's origin in the response's CSP (and its
    # matching ws:// origin in connect-src) in development. No-op when no
    # dev server is configured or `Saci::Vite.csp_auto` is false.
    def self.apply_vite_dev_csp!(response : HTTP::Server::Response) : Nil
      server = Vite.dev_server
      return if server.nil?
      return unless Vite.csp_enabled?
      origin = Vite.dev_origin(server)
      return if origin.nil?
      ws_origin = Vite.dev_ws_origin(origin) || origin
      {CSP_HEADER, CSP_REPORT_ONLY_HEADER}.each do |name|
        next unless policy = response.headers[name]?
        updated = allow_vite_origin(policy, origin, ws_origin)
        response.headers[name] = updated if updated != policy
      end
    end

    # Rewrites *policy* to add *origin* to script-src/style-src/connect-src
    # and *ws_origin* to connect-src. style-src is only created when already
    # present; otherwise default-src carries the origin for the style
    # fallback. Existing directive order and sources are preserved.
    private def self.allow_vite_origin(policy : String, origin : String, ws_origin : String) : String
      directives = [] of Tuple(String, Array(String))
      policy.split(';').each do |part|
        tokens = part.strip.split(/\s+/).reject(&.empty?)
        next if tokens.empty?
        name = tokens.shift
        directives << {name, tokens}
      end
      return policy if directives.empty?

      index = {} of String => Int32
      directives.each_with_index do |(name, _), i|
        key = name.downcase
        index[key] = i unless index.has_key?(key)
      end
      default_index = index["default-src"]?

      if i = index["script-src"]?
        append_csp_source(directives[i][1], origin)
      elsif di = default_index
        sources = without_none(directives[di][1])
        append_csp_source(sources, origin)
        directives << {"script-src", sources}
      end

      if i = index["style-src"]?
        append_csp_source(directives[i][1], origin)
      elsif di = default_index
        append_csp_source(directives[di][1], origin)
      end

      if i = index["connect-src"]?
        append_csp_source(directives[i][1], origin)
        append_csp_source(directives[i][1], ws_origin)
      elsif di = default_index
        sources = without_none(directives[di][1])
        append_csp_source(sources, origin)
        append_csp_source(sources, ws_origin)
        directives << {"connect-src", sources}
      end

      String.build do |io|
        directives.each_with_index do |(name, sources), i|
          io << "; " if i > 0
          io << name
          unless sources.empty?
            io << ' '
            sources.each_with_index do |source, j|
              io << ' ' if j > 0
              io << source
            end
          end
        end
      end
    end

    private def self.without_none(sources : Array(String)) : Array(String)
      sources.reject { |s| s.downcase == "'none'" }
    end

    private def self.append_csp_source(sources : Array(String), source : String) : Nil
      return if sources.any? { |s| s == source || s == "#{source}/" }
      sources.reject! { |s| s.downcase == "'none'" }
      sources << source
    end

    def self.set_csp_header(response : HTTP::Server::Response, policy : String) : Nil
      previous_def
      apply_vite_dev_csp!(response)
    end

    def self.hsts : Bool?
      @@mutex.synchronize { @@hsts }
    end

    def self.hsts=(value : Bool?) : Nil
      @@mutex.synchronize { @@hsts = value }
    end

    def self.hsts_max_age : Int32
      @@mutex.synchronize { @@hsts_max_age }
    end

    def self.hsts_max_age=(seconds : Int32) : Nil
      raise ArgumentError.new("hsts_max_age must be positive") if seconds < 1
      @@mutex.synchronize { @@hsts_max_age = seconds }
    end

    def self.hsts_include_subdomains=(value : Bool) : Nil
      @@mutex.synchronize { @@hsts_include_subdomains = value }
    end

    def self.hsts_preload=(value : Bool) : Nil
      @@mutex.synchronize { @@hsts_preload = value }
    end

    # HSTS is only meaningful over HTTPS; without a request in `apply!` the
    # signal is `Saci.force_ssl` (or an explicit `hsts = true` for apps
    # behind a TLS-terminating proxy). Browsers ignore the header on plain
    # HTTP responses.
    def self.hsts_enabled? : Bool
      explicit = hsts
      explicit.nil? ? Saci.force_ssl : explicit
    end

    def self.apply_hsts(response : HTTP::Server::Response) : Nil
      return unless hsts_enabled?
      return if response.headers.has_key?(HSTS_HEADER)
      value = String.build do |io|
        io << "max-age=" << hsts_max_age
        io << "; includeSubDomains" if @@mutex.synchronize { @@hsts_include_subdomains }
        io << "; preload" if @@mutex.synchronize { @@hsts_preload }
      end
      response.headers[HSTS_HEADER] = value
    end

    def self.regexp_timeout : Time::Span?
      @@mutex.synchronize { @@regexp_timeout }
    end

    # Accepted for Rails parity (`Regexp.timeout`). Crystal cannot enforce a
    # regexp execution timeout, so this is a documented no-op — see the
    # comment on the class variable.
    def self.regexp_timeout=(value : Time::Span?) : Nil
      @@mutex.synchronize { @@regexp_timeout = value }
    end

    # Always false on Crystal 1.22 (stdlib cannot interrupt `Regexp`).
    def self.regexp_timeout_enforced? : Bool
      false
    end

    def self.cookies_same_site_protection : Symbol?
      Cookies.same_site_protection
    end

    def self.cookies_same_site_protection=(value : Symbol?) : Nil
      Cookies.same_site_protection = value
    end

    def self.cookies_rotations : Array(String)
      Cookies.rotations
    end

    def self.cookies_rotations=(values : Array(String)) : Nil
      Cookies.rotations = values
    end
  end

  # Per-action CSP escape hatch (F2 track — `Controller` reopened here so
  # `controller.cr` itself stays untouched).
  #
  # ```
  # class EmbedsController < Saci::Controller
  #   skip_csp only: [:show] # no CSP header on #show, default elsewhere
  # end
  #
  # class LegacyController < Saci::Controller
  #   csp false # no CSP header on any action
  # end
  #
  # class StrictController < Saci::Controller
  #   csp "default-src 'none'" # custom policy for every action
  # end
  # ```
  #
  # A policy containing the `'nonce'` placeholder (or `{{nonce}}`) gets a
  # per-request nonce interpolated by `SecureHeaders.apply!` / `csp`:
  #
  # ```
  # csp "script-src 'self' 'nonce'; object-src 'none'"
  # ```
  #
  # Headers are applied before filters run, so these are `before_action`s
  # that delete/overwrite the already-set header (still mutable until the
  # response closes). Setting `Content-Security-Policy` directly in an
  # action keeps working (`apply!` never overwrites).
  class Controller
    private def __saci_skip_csp_header : Nil
      response.headers.delete(SecureHeaders::CSP_HEADER)
    end

    private def __saci_set_csp_header(value : String) : Nil
      SecureHeaders.set_csp_header(response, value)
    end

    # Apply the dev server's CSP allowance after every action override
    # (including direct response header assignments and after_actions).
    def run_after_filters(action_name : Symbol) : Nil
      previous_def
      SecureHeaders.apply_vite_dev_csp!(response)
    end

    macro skip_csp(only = nil, except = nil)
      before_action :__saci_skip_csp_header, only: {{only}}, except: {{except}}
    end

    macro csp(policy)
      {% if policy.stringify == "false" %}
        before_action :__saci_skip_csp_header
      {% else %}
        private def __saci_csp_override_for_{{@type.name.stringify.gsub(/::/, "_").id}} : Nil
          __saci_set_csp_header({{policy}})
        end
        before_action :__saci_csp_override_for_{{@type.name.stringify.gsub(/::/, "_").id}}
      {% end %}
    end
  end
end
