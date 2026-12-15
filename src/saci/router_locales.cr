require "./i18n"

module Saci
  class Router
    # Locale-prefixed routing set up by `Router#locales`.
    struct LocaleConfig
      getter locales : Array(String)
      getter default : String
      getter param : String
      getter cookie : String
      getter hreflang : Hash(String, String)

      def initialize(@locales, @default, @param, @cookie, @hreflang)
      end

      # The `hreflang` value for *locale* (`pt` => `pt-BR` when mapped).
      def hreflang_for(locale : String) : String
        @hreflang[locale]? || locale
      end

      # The best allowed locale for a request: the cookie, then
      # `Accept-Language`, then the default.
      def negotiate(request : HTTP::Request) : String
        if (cookie = request.cookies[@cookie]?) && @locales.includes?(cookie.value)
          return cookie.value
        end
        from_accept_language(request.headers["Accept-Language"]?) || @default
      end

      def from_accept_language(header : String?) : String?
        return nil if header.nil? || header.empty?
        ranked = header.split(',').compact_map do |part|
          tag, _, q = part.strip.partition(";q=")
          tag = tag.strip.downcase
          next if tag.empty?
          {tag, q.empty? ? 1.0 : (q.to_f? || 0.0)}
        end
        ranked.sort_by! { |(_, quality)| -quality }
        ranked.each do |(tag, quality)|
          next if quality <= 0
          if found = @locales.find { |locale| locale.downcase == tag || hreflang_for(locale).downcase == tag }
            return found
          end
          base = tag.split('-').first
          if found = @locales.find { |locale| locale.downcase == base || locale.split('-').first.downcase == base }
            return found
          end
        end
        nil
      end
    end

    getter locale_config : LocaleConfig? = nil
    @locale_stack = [] of Array(String)
    @route_locales = {} of String => Array(String)

    # Routes under a `/:locale` prefix restricted to *locales*. Each request
    # runs with `I18n.locale` set from the prefix, `path_for` fills
    # `:locale` from the current locale, and `/` redirects to the
    # negotiated locale (the `locale` cookie, then `Accept-Language`, then
    # *default*) unless `redirect_root: false`.
    #
    # ```
    # r.locales(:pt, :en, default: :pt, hreflang: {"pt" => "pt-BR"}) do |l|
    #   l.get "/", HomeController, :index, as: :home       # /pt, /en
    #   l.get "/password-generator", ToolsController, :password
    #   l.only_locales(:pt) do |pt|
    #     pt.get "/cpf-generator", ToolsController, :cpf   # /pt only
    #   end
    # end
    # ```
    def locales(*locales : String | Symbol, default : String | Symbol, param : String = "locale",
                cookie : String = "locale", hreflang : Hash(String, String) = {} of String => String,
                redirect_root : Bool = true, &block : self ->) : Nil
      list = locales.to_a.map(&.to_s)
      raise ArgumentError.new("locales needs at least one locale") if list.empty?
      fallback = default.to_s
      raise ArgumentError.new("default locale #{fallback.inspect} is not in #{list.inspect}") unless list.includes?(fallback)
      config = LocaleConfig.new(list, fallback, param, cookie, hreflang)
      @locale_config = config
      if redirect_root
        add("GET", "/") do |ctx, _|
          locale = config.negotiate(ctx.request)
          query = ctx.request.query.try { |q| "?#{q}" } || ""
          ctx.response.status_code = 302
          ctx.response.headers["Vary"] = "Accept-Language, Cookie"
          ctx.response.headers["Location"] = apply_script_name("/#{locale}#{query}")
        end
      end
      @locale_stack << list
      begin
        scope(":#{param}", constraints: {param => locale_constraint(list)}, &block)
      ensure
        @locale_stack.pop
      end
    end

    # Narrows the routes inside the block to *locales* (a subset of the
    # enclosing `locales` call); other locales answer 404 for them.
    def only_locales(*locales : String | Symbol, &block : self ->) : Nil
      config = @locale_config
      outer = @locale_stack.last?
      raise ArgumentError.new("only_locales must be called inside a locales block") unless config && outer
      list = locales.to_a.map(&.to_s)
      unknown = list - outer
      raise ArgumentError.new("only_locales: #{unknown.inspect} not in #{outer.inspect}") unless unknown.empty?
      @locale_stack << list
      begin
        constraints({config.param => locale_constraint(list)}, &block)
      ensure
        @locale_stack.pop
      end
    end

    # Locales a localized route pattern is available in (nil for routes
    # outside `locales`).
    def locales_for_pattern(pattern : String) : Array(String)?
      @route_locales[pattern]?
    end

    # Locales the page at *path* exists in, from the GET route it matches.
    # Empty for paths outside `locales`.
    def available_locales_for(path : String) : Array(String)
      found = find("GET", path)
      return [] of String unless found
      @route_locales[found[0].pattern]? || [] of String
    end

    # *path* with its locale prefix replaced by *locale* (query kept).
    def localized_path(path : String, locale : String | Symbol) : String
      config = @locale_config || raise ArgumentError.new("No locales configured on this router")
      base, sep, query = path.partition('?')
      segments = base.split('/')
      if segments.size > 1 && config.locales.includes?(segments[1])
        segments[1] = locale.to_s
        rebuilt = segments.join('/')
      else
        rebuilt = "/#{locale}#{base == "/" ? "" : base}"
      end
      sep.empty? ? rebuilt : "#{rebuilt}?#{query}"
    end

    # Localized GET routes without other parameters, with their locales
    # (sitemaps list these).
    def localized_routes : Array({Route, Array(String)})
      @routes.compact_map do |route|
        next unless route.http_method == "GET"
        locales = @route_locales[route.pattern]?
        next unless locales
        {route, locales}
      end
    end

    private def locale_constraint(list : Array(String)) : Regex
      Regex.new(list.map { |locale| Regex.escape(locale) }.join("|"))
    end

    private def localize_route(full : String, handler : HTTP::Server::Context, Params ->) : HTTP::Server::Context, Params ->
      locales = @locale_stack.last?
      return handler unless locales
      @route_locales[full] = locales
      param = @locale_config.not_nil!.param
      ->(ctx : HTTP::Server::Context, params : Params) do
        if locale = params[param]?
          I18n.with_locale(locale) { handler.call(ctx, params) }
        else
          handler.call(ctx, params)
        end
        nil
      end
    end

    private def fill_locale_param(required : Array(String), values : Hash(String, String)) : Nil
      config = @locale_config
      return unless config && required.includes?(config.param) && !values.has_key?(config.param)
      current = I18n.locale
      values[config.param] = config.locales.includes?(current) ? current : config.default
    end
  end
end
