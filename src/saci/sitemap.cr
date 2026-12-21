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
      parts = chunks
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

    # Renders each entry once while splitting into complete urlset XML
    # documents (past @max_urls or @max_bytes).
    private def chunks : Array(String)
      result = [] of String
      io = IO::Memory.new
      io << URLSET_OPEN
      count = 0
      size = (URLSET_OPEN.bytesize + URLSET_CLOSE.bytesize).to_i64
      @entries.each do |entry|
        xml = entry_xml(entry)
        bytes = xml.bytesize
        if count > 0 && (count >= @max_urls || size + bytes > @max_bytes)
          io << URLSET_CLOSE
          result << io.to_s
          io = IO::Memory.new
          io << URLSET_OPEN
          count = 0
          size = (URLSET_OPEN.bytesize + URLSET_CLOSE.bytesize).to_i64
        end
        io << xml
        count += 1
        size += bytes
      end
      if count > 0
        io << URLSET_CLOSE
        result << io.to_s
      end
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

  # Builds a `robots.txt` body: per-user-agent groups and `Sitemap:` lines
  # resolved against *base_url* like `Sitemap#url`.
  #
  # ```
  # robots = Saci::RobotsTxt.new("https://tools.example")
  # robots.disallow("/admin")
  # robots.to_s # => "User-agent: *\nAllow: /\nDisallow: /admin\nSitemap: https://tools.example/sitemap.xml\n"
  # ```
  #
  # Without an explicit `user_agent`, rules go under `User-agent: *` with
  # `Allow: /`. The constructor's default sitemap (`"/sitemap.xml"`) is
  # replaced by the first explicit `#sitemap` call; pass `sitemap: nil` to
  # omit it.
  class RobotsTxt
    class Group
      getter agents : Array(String)
      getter directives = [] of Tuple(String, String)

      def initialize(@agents : Array(String) = [] of String)
      end

      def empty_rules? : Bool
        @directives.empty?
      end
    end

    getter base_url : String?
    getter sitemaps = [] of String

    @groups = [] of Group
    @current : Group? = nil
    @default_sitemaps = false

    def initialize(base_url : String? = nil, sitemap : String | Array(String) | Nil = "/sitemap.xml")
      @base_url = base_url.try { |url| url.rchop('/') }
      if sitemap.is_a?(String)
        @sitemaps << absolute(sitemap)
        @default_sitemaps = true
      elsif sitemap
        sitemap.each { |loc| @sitemaps << absolute(loc) }
        @default_sitemaps = true unless @sitemaps.empty?
      end
    end

    # Starts a group for *names*. Consecutive calls before any rule apply
    # to the same group; after a rule they start a new group.
    def user_agent(*names : String) : RobotsTxt
      raise ArgumentError.new("user_agent needs at least one name") if names.empty?
      group = @current
      if group.nil? || !group.empty_rules?
        group = Group.new
        @groups << group
        @current = group
      end
      names.each do |name|
        group.agents << name unless group.agents.includes?(name)
      end
      self
    end

    # Starts a group and yields this builder to configure it.
    def user_agent(name : String, & : RobotsTxt ->) : RobotsTxt
      user_agent(name)
      yield self
      self
    end

    def allow(path : String) : RobotsTxt
      add_directive("Allow", path)
    end

    def disallow(path : String) : RobotsTxt
      add_directive("Disallow", path)
    end

    def crawl_delay(seconds : Int | Float | String) : RobotsTxt
      add_directive("Crawl-delay", seconds.to_s)
    end

    # Adds one or more `Sitemap:` locations (relative paths join *base_url*).
    # The first call replaces the constructor's default sitemap.
    def sitemap(*locs : String) : RobotsTxt
      if @default_sitemaps
        @sitemaps.clear
        @default_sitemaps = false
      end
      locs.each do |loc|
        resolved = absolute(loc)
        @sitemaps << resolved unless @sitemaps.includes?(resolved)
      end
      self
    end

    def sitemap(locs : Array(String)) : RobotsTxt
      locs.each { |loc| sitemap(loc) }
      self
    end

    # `sitemap(nil)` clears every `Sitemap:` line.
    def sitemap(_loc : Nil) : RobotsTxt
      @sitemaps.clear
      @default_sitemaps = false
      self
    end

    def to_s(io : IO) : Nil
      if @groups.empty?
        io << "User-agent: *\n"
        io << "Allow: /\n"
      else
        @groups.each_with_index do |group, index|
          io << '\n' if index > 0
          group.agents.each { |agent| io << "User-agent: " << agent << '\n' }
          group.directives.each do |(kind, value)|
            io << kind << ": " << value << '\n'
          end
        end
      end
      @sitemaps.each { |loc| io << "Sitemap: " << loc << '\n' }
    end

    private def current_group : Group
      if group = @current
        group
      else
        group = Group.new(["*"])
        group.directives << {"Allow", "/"}
        @groups << group
        @current = group
        group
      end
    end

    private def add_directive(kind : String, value : String) : RobotsTxt
      group = current_group
      if kind == "Crawl-delay"
        if index = group.directives.index { |(name, _)| name == kind }
          group.directives[index] = {kind, value}
        else
          group.directives << {kind, value}
        end
      else
        pair = {kind, value}
        group.directives << pair unless group.directives.includes?(pair)
      end
      self
    end

    private def absolute(loc : String) : String
      return loc if loc.matches?(/\A[a-zA-Z][a-zA-Z0-9+\-.]*:\/\//)
      base = @base_url
      return loc if base.nil? || base.empty?
      "#{base}#{loc.starts_with?('/') ? loc : "/#{loc}"}"
    end
  end

  class Router
    # Serves a sitemap built by the block at *path* (and *path*`.gz`); past
    # one file, *path* is the index and the parts are served next to it.
    # The base URL is `base_url`, `Saci::SEO.base_url`, or the request's
    # scheme and host. `expires_in` caches the built files in memory.
    def sitemap(path : String = "/sitemap.xml", base_url : String? = nil, expires_in : Time::Span? = nil,
                &block : Sitemap ->) : Nil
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

    # Serves a `robots.txt` pointing at the sitemap (default
    # `"/sitemap.xml"`; `nil` omits the line) with `User-agent: *` rules
    # from *allow* / *disallow*. The base URL is `base_url`,
    # `Saci::SEO.base_url`, or the request's scheme and host.
    def robots_txt(path : String = "/robots.txt", sitemap : String | Array(String) | Nil = "/sitemap.xml",
                   allow : Array(String) = ["/"], disallow : Array(String) = [] of String,
                   base_url : String? = nil, cache_control : String = "public, max-age=3600") : Nil
      get(path) do |ctx, _|
        base = base_url || SEO.base_url || RouteHelpers.full_url("/", ctx.request).rchop('/')
        robots = RobotsTxt.new(base, sitemap: sitemap)
        robots.user_agent("*")
        allow.each { |loc| robots.allow(loc) }
        disallow.each { |loc| robots.disallow(loc) }
        serve_robots_txt(ctx, robots.to_s, cache_control)
      end
    end

    # Block form for multiple user-agent groups or custom directives:
    # `r.robots_txt("/robots.txt", base_url: "https://example.com") { |r| ... }`.
    def robots_txt(path : String = "/robots.txt", base_url : String? = nil,
                   cache_control : String = "public, max-age=3600",
                   sitemap : String | Array(String) | Nil = "/sitemap.xml",
                   &block : RobotsTxt ->) : Nil
      get(path) do |ctx, _|
        base = base_url || SEO.base_url || RouteHelpers.full_url("/", ctx.request).rchop('/')
        robots = RobotsTxt.new(base, sitemap: sitemap)
        block.call(robots)
        serve_robots_txt(ctx, robots.to_s, cache_control)
      end
    end

    private def serve_robots_txt(ctx : HTTP::Server::Context, body : String, cache_control : String) : Nil
      ctx.response.headers["Cache-Control"] = cache_control
      ctx.response.content_type = "text/plain; charset=utf-8"
      ctx.response.print(body)
    end
  end
end
