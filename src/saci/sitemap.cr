require "xml"
require "compress/gzip"
require "./router"

module Saci
  # XML sitemaps (sitemaps.org) with `hreflang` alternates, split into an
  # index past 50,000 URLs or 50 MB.
  #
  # ```
  # r.sitemap "/sitemap.xml" do |s|
  #   s.localized_routes # every page under r.locales
  #   Post.all.each { |post| s.url("/blog/#{post.slug}", lastmod: post.updated_at) }
  # end
  # ```
  #
  # The route also answers `/sitemap.xml.gz`; when the URLs need several
  # files, `/sitemap.xml` becomes an index of `/sitemap-1.xml`,
  # `/sitemap-2.xml`, ...
  class Sitemap
    MAX_URLS  = 50_000
    MAX_BYTES = 50 * 1024 * 1024

    URLSET_OPEN  = %(<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">\n)
    URLSET_CLOSE = "</urlset>\n"

    record Entry, loc : String, lastmod : Time?, changefreq : String?, priority : Float64?,
      alternates : Array({String, String})

    getter base_url : String
    getter entries = [] of Entry
    property router : Router? = nil

    def initialize(base_url : String, @router : Router? = nil, @max_urls : Int32 = MAX_URLS, @max_bytes : Int32 = MAX_BYTES)
      @base_url = base_url.rchop('/')
    end

    # Adds one URL. *loc* may be a path (joined to `base_url`).
    # `alternates` maps `hreflang` values to URLs or paths.
    def url(loc : String, lastmod : Time? = nil, changefreq : String | Symbol | Nil = nil, priority : Float64? = nil,
            alternates : Hash(String, String) | Array({String, String}) | Nil = nil) : Nil
      pairs = case alternates
              when Hash  then alternates.to_a
              when Array then alternates
              else            [] of {String, String}
              end
      @entries << Entry.new(absolute(loc), lastmod, changefreq.try(&.to_s), priority, pairs.map { |(lang, href)| {lang, absolute(href)} })
    end

    # One URL per locale for *path* (written without the locale prefix),
    # each listing every locale and `x-default` as alternates. Locales and
    # `hreflang` values come from the router's `locales` call unless given.
    def localized(path : String, locales : Array(String)? = nil, lastmod : Time? = nil,
                  changefreq : String | Symbol | Nil = nil, priority : Float64? = nil) : Nil
      config = @router.try(&.locale_config) || raise ArgumentError.new("Sitemap#localized needs a router with locales")
      list = locales || config.locales
      suffix = path == "/" ? "" : path
      alternates = list.map { |locale| {config.hreflang_for(locale), "/#{locale}#{suffix}"} }
      default = list.includes?(config.default) ? config.default : list.first
      alternates << {"x-default", suffix.empty? ? "/" : "/#{default}#{suffix}"}
      list.each do |locale|
        url("/#{locale}#{suffix}", lastmod: lastmod, changefreq: changefreq, priority: priority, alternates: alternates)
      end
    end

    # Every GET route declared under `Router#locales` that takes no other
    # parameter, in each locale it exists in.
    def localized_routes(except : Array(String) = [] of String, changefreq : String | Symbol | Nil = nil,
                         priority : Float64? = nil) : Nil
      router = @router || raise ArgumentError.new("Sitemap#localized_routes needs a router")
      config = router.locale_config || raise ArgumentError.new("Sitemap#localized_routes needs a router with locales")
      prefix = "/:#{config.param}"
      router.localized_routes.each do |(route, locales)|
        next unless route.param_names == [config.param]
        path = route.pattern.lchop(prefix)
        path = "/" if path.empty?
        next if except.includes?(path)
        localized(path, locales: locales, changefreq: changefreq, priority: priority)
      end
    end

    # The sitemap files: `{"sitemap.xml" => xml}` when everything fits in
    # one, otherwise the index under *index_name* plus `sitemap-N.xml`
    # parts (named after *index_name*).
    def files(index_name : String = "sitemap.xml") : Hash(String, String)
      parts = chunks.map { |chunk| urlset(chunk) }
      parts = [urlset([] of Entry)] if parts.empty?
      return {index_name => parts.first} if parts.size == 1
      stem = index_name.rchop(".xml")
      result = {} of String => String
      names = parts.map_with_index { |_, i| "#{stem}-#{i + 1}.xml" }
      result[index_name] = index(names)
      names.each_with_index { |name, i| result[name] = parts[i] }
      result
    end

    def to_xml : String
      files.first_value
    end

    def self.gzip(xml : String) : Bytes
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << xml }
      io.to_slice
    end

    private def chunks : Array(Array(Entry))
      result = [] of Array(Entry)
      current = [] of Entry
      size = URLSET_OPEN.bytesize + URLSET_CLOSE.bytesize
      @entries.each do |entry|
        bytes = entry_xml(entry).bytesize
        if !current.empty? && (current.size >= @max_urls || size + bytes > @max_bytes)
          result << current
          current = [] of Entry
          size = URLSET_OPEN.bytesize + URLSET_CLOSE.bytesize
        end
        current << entry
        size += bytes
      end
      result << current unless current.empty?
      result
    end

    private def urlset(entries : Array(Entry)) : String
      String.build do |io|
        io << URLSET_OPEN
        entries.each { |entry| io << entry_xml(entry) }
        io << URLSET_CLOSE
      end
    end

    private def index(names : Array(String)) : String
      String.build do |io|
        io << %(<?xml version="1.0" encoding="UTF-8"?>\n<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n)
        names.each { |name| io << "<sitemap><loc>" << escape("#{@base_url}/#{name}") << "</loc></sitemap>\n" }
        io << "</sitemapindex>\n"
      end
    end

    private def entry_xml(entry : Entry) : String
      String.build do |io|
        io << "<url><loc>" << escape(entry.loc) << "</loc>"
        entry.lastmod.try { |time| io << "<lastmod>" << time.to_utc.to_rfc3339 << "</lastmod>" }
        entry.changefreq.try { |freq| io << "<changefreq>" << escape(freq) << "</changefreq>" }
        entry.priority.try { |priority| io << "<priority>" << priority.clamp(0.0, 1.0).round(1) << "</priority>" }
        entry.alternates.each do |(lang, href)|
          io << %(<xhtml:link rel="alternate" hreflang=") << escape(lang) << %(" href=") << escape(href) << %("/>)
        end
        io << "</url>\n"
      end
    end

    private def escape(text : String) : String
      text.gsub({'&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;", '\'' => "&apos;"})
    end

    private def absolute(loc : String) : String
      return loc if loc.matches?(/\A[a-zA-Z][a-zA-Z0-9+\-.]*:\/\//)
      "#{@base_url}#{loc.starts_with?('/') ? loc : "/#{loc}"}"
    end
  end

  # Builds a `robots.txt` document with allow/disallow rules and sitemap
  # references. Normally created through `Router#robots`:
  #
  # ```
  # r.robots "/robots.txt", allow: ["/"], disallow: ["/admin"], sitemap: "/sitemap.xml"
  # ```
  class Robots
    getter user_agents : Array(String)
    getter allow_rules : Array(String)
    getter disallow_rules : Array(String)
    getter sitemaps : Array(String)
    property crawl_delay : Int32?

    def initialize(*, user_agent : String | Array(String) = "*",
                   allow : String | Array(String) | Nil = nil,
                   disallow : String | Array(String) | Nil = nil,
                   sitemap : String? = nil, sitemaps : Array(String)? = nil,
                   crawl_delay : Int32? = nil)
      @user_agents = user_agent.is_a?(Array(String)) ? user_agent.dup : [user_agent]
      @allow_rules = allow.is_a?(Array(String)) ? allow.dup : (allow ? [allow] : [] of String)
      @disallow_rules = disallow.is_a?(Array(String)) ? disallow.dup : (disallow ? [disallow] : [] of String)
      @sitemaps = sitemaps ? sitemaps.dup : [] of String
      @sitemaps << sitemap if sitemap
      @crawl_delay = crawl_delay
    end

    def allow(path : String) : Nil
      @allow_rules << path unless @allow_rules.includes?(path)
      nil
    end

    def disallow(path : String) : Nil
      @disallow_rules << path unless @disallow_rules.includes?(path)
      nil
    end

    def sitemap(url : String) : Nil
      @sitemaps << url unless @sitemaps.includes?(url)
      nil
    end

    # Renders the directives. *sitemap_urls* defaults to the sitemaps added
    # through `#sitemap` or the initializer.
    def render(sitemap_urls : Array(String)? = nil) : String
      urls = sitemap_urls || @sitemaps
      String.build do |io|
        @user_agents.each { |agent| io << "User-agent: " << agent << '\n' }
        if delay = @crawl_delay
          io << "Crawl-delay: " << delay << '\n'
        end
        @allow_rules.each { |path| io << "Allow: " << path << '\n' }
        @disallow_rules.each { |path| io << "Disallow: " << path << '\n' }
        urls.each { |url| io << "Sitemap: " << url << '\n' }
      end
    end

    def to_s(io : IO) : Nil
      io << render
    end

    def to_s : String
      render
    end
  end

  class Router
    @robots_sitemap_path : String? = nil
    @robots_sitemap_base_url : String? = nil

    # The path of the sitemap declared with `#sitemap`, when any (used as
    # the default `Sitemap:` line in `#robots`).
    def robots_sitemap_path : String?
      @robots_sitemap_path
    end

    # The base URL passed to `#sitemap`, when any.
    def robots_sitemap_base_url : String?
      @robots_sitemap_base_url
    end

    # Serves a sitemap built by the block at *path* (and *path*`.gz`); past
    # one file, *path* is the index and the parts are served next to it.
    # The base URL is `base_url`, `Saci::SEO.base_url`, or the request's
    # scheme and host. `expires_in` caches the built files in memory.
    def sitemap(path : String = "/sitemap.xml", base_url : String? = nil, expires_in : Time::Span? = nil,
                &block : Sitemap ->) : Nil
      @robots_sitemap_path = path
      @robots_sitemap_base_url = base_url
      dir, _, name = path.rpartition('/')
      stem = name.rchop(".xml")
      cache = {files: nil.as(Hash(String, String)?), at: nil.as(Time::Instant?), base: ""}
      mutex = Mutex.new
      router = self
      build = ->(ctx : HTTP::Server::Context) do
        base = base_url || SEO.base_url || RouteHelpers.full_url("/", ctx.request).rchop('/')
        mutex.synchronize do
          fresh = (ttl = expires_in) && (at = cache[:at]) && cache[:base] == base && Time.instant - at < ttl
          files = fresh ? cache[:files] : nil
          unless files
            sitemap = Sitemap.new(base, router)
            block.call(sitemap)
            files = sitemap.files(name)
            cache = {files: files, at: Time.instant, base: base}
          end
          files
        end
      end
      serve = ->(ctx : HTTP::Server::Context, file : String, gzip : Bool) do
        xml = build.call(ctx)[file]?
        if xml.nil?
          ctx.response.status_code = 404
          ctx.response.print("Not Found")
        elsif gzip
          ctx.response.headers["Cache-Control"] ||= "public, max-age=3600"
          ctx.response.content_type = "application/gzip"
          ctx.response.write(Sitemap.gzip(xml))
        else
          ctx.response.headers["Cache-Control"] ||= "public, max-age=3600"
          ctx.response.content_type = "application/xml; charset=utf-8"
          ctx.response.print(xml)
        end
      end
      get(path) { |ctx, _| serve.call(ctx, name, false) }
      get("#{path}.gz") { |ctx, _| serve.call(ctx, name, true) }
      get("#{dir}/#{stem}-:sitemap_part.xml", constraints: {"sitemap_part" => /[0-9]+/}) do |ctx, params|
        serve.call(ctx, "#{stem}-#{params["sitemap_part"]}.xml", false)
      end
    end

    # Serves `/robots.txt` (or *path*) with allow/disallow rules and a
    # `Sitemap:` line. `sitemap:` defaults to the route declared by
    # `#sitemap`, falling back to `/sitemap.xml`; relative sitemap paths are
    # made absolute with `base_url`, the sitemap's base URL,
    # `Saci::SEO.base_url` or the request's scheme and host.
    #
    # ```
    # r.robots "/robots.txt", allow: ["/"], disallow: ["/admin", "/private"]
    #
    # r.robots "/robots.txt" do |robots|
    #   robots.allow "/"
    #   robots.disallow "/admin"
    #   robots.sitemap "/sitemap.xml"
    # end
    # ```
    def robots(path : String = "/robots.txt", *, sitemap : String? = nil, sitemaps : Array(String)? = nil,
               allow : String | Array(String) | Nil = nil,
               disallow : String | Array(String) | Nil = nil,
               user_agent : String | Array(String) = "*",
               crawl_delay : Int32? = nil,
               base_url : String? = nil,
               as name_as : String | Symbol? = "robots") : Nil
      rules = Robots.new(
        user_agent: user_agent,
        allow: normalize_robots_rules(allow),
        disallow: normalize_robots_rules(disallow),
        sitemaps: sitemaps,
        crawl_delay: crawl_delay
      )
      rules.sitemap(sitemap) if sitemap
      register_robots_route(path, rules, base_url, name_as)
    end

    # Block form of `#robots` for adding rules incrementally.
    def robots(path : String = "/robots.txt", *, sitemap : String? = nil, sitemaps : Array(String)? = nil,
               allow : String | Array(String) | Nil = nil,
               disallow : String | Array(String) | Nil = nil,
               user_agent : String | Array(String) = "*",
               crawl_delay : Int32? = nil,
               base_url : String? = nil,
               as name_as : String | Symbol? = "robots",
               &block : Robots ->) : Nil
      rules = Robots.new(
        user_agent: user_agent,
        allow: normalize_robots_rules(allow),
        disallow: normalize_robots_rules(disallow),
        sitemaps: sitemaps,
        crawl_delay: crawl_delay
      )
      rules.sitemap(sitemap) if sitemap
      yield rules
      register_robots_route(path, rules, base_url, name_as)
    end

    private def register_robots_route(path : String, rules : Robots, base_url : String?, name_as : String | Symbol?) : Nil
      router = self
      get(path, as: name_as) do |ctx, _params|
        urls = rules.sitemaps
        if urls.empty?
          fallback = router.robots_sitemap_path || "/sitemap.xml"
          sitemap_base = base_url || router.robots_sitemap_base_url
          urls = [robots_absolute_url(fallback, sitemap_base, ctx.request)]
        else
          sitemap_base = base_url || router.robots_sitemap_base_url
          urls = urls.map { |url| robots_absolute_url(url, sitemap_base, ctx.request) }.uniq
        end
        ctx.response.headers["Cache-Control"] ||= "public, max-age=3600"
        ctx.response.content_type = "text/plain; charset=utf-8"
        ctx.response.print(rules.render(urls))
      end
    end

    private def normalize_robots_rules(value : String | Array(String) | Nil) : Array(String)
      case value
      when String        then [value]
      when Array(String) then value
      else                    [] of String
      end
    end

    private def robots_absolute_url(path : String, base_url : String?, request : HTTP::Request) : String
      return path if path.matches?(/\A[a-zA-Z][a-zA-Z0-9+\-.]*:\/\//)
      base = base_url || SEO.base_url || RouteHelpers.full_url("/", request).rchop('/')
      "#{base.rchop('/')}#{path.starts_with?('/') ? path : "/#{path}"}"
    end
  end
end
