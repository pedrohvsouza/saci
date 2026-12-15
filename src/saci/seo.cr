require "html"
require "json"
require "./controller"
require "./secure_headers"
require "./csp_nonce"

module Saci
  # Head tags for search engines and link previews.
  #
  # ```
  # # controller action
  # seo.title = "Gerador de CPF"
  # seo.description = "Gera CPFs válidos para testes."
  # seo.image = "/og/cpf.png"
  # seo.json_ld({"@context" => "https://schema.org", "@type" => "WebApplication", "name" => "Gerador de CPF"})
  #
  # # layout <head>
  # <%= seo_tags %>
  # ```
  #
  # `seo_tags` writes the title, description, canonical URL, `hreflang`
  # alternates (taken from `Router#locales` when the app uses it), Open
  # Graph and Twitter card tags, and each JSON-LD block with the CSP nonce.
  module SEO
    class_property base_url : String? = nil
    class_property site_name : String? = nil
    class_property title_separator : String = " | "
    class_property auto_canonical : Bool = true
    class_property open_graph : Bool = true
    class_property twitter_card : Bool = true

    class Head
      property title : String? = nil
      property description : String? = nil
      property canonical : String? = nil
      property robots : String? = nil
      property image : String? = nil
      property type : String = "website"
      property? full_title : Bool = false
      getter alternates = [] of {String, String}
      getter extra_meta = [] of {String, String, String}
      getter json_ld_blocks = [] of String

      def alternate(hreflang : String, href : String) : Nil
        @alternates << {hreflang, href}
      end

      def og(**properties) : Nil
        properties.each { |key, value| @extra_meta << {"property", "og:#{key}", value.to_s} }
      end

      def twitter(**properties) : Nil
        properties.each { |key, value| @extra_meta << {"name", "twitter:#{key}", value.to_s} }
      end

      def meta(name : String, content : String) : Nil
        @extra_meta << {"name", name, content}
      end

      def json_ld(data) : Nil
        @json_ld_blocks << data.to_json
      end

      def page_title : String?
        site = SEO.site_name
        own = @title
        return site unless own
        return own if full_title? || site.nil? || own == site
        "#{own}#{SEO.title_separator}#{site}"
      end

      def defines?(attribute : String, key : String) : Bool
        @extra_meta.any? { |(attr, name, _)| attr == attribute && name == key }
      end
    end

    # `<script type="application/ld+json">` whose content cannot close the
    # element or break out of it (`<`, `>`, `&` and U+2028/2029 escaped).
    def self.json_ld_tag(json : String, nonce : String? = nil) : String
      safe = json.gsub('<', "\\u003c").gsub('>', "\\u003e").gsub('&', "\\u0026").gsub('\u2028', "\\u2028").gsub('\u2029', "\\u2029")
      nonce_attr = nonce ? %( nonce="#{HTML.escape(nonce)}") : ""
      %(<script type="application/ld+json"#{nonce_attr}>#{safe}</script>)
    end

    def self.og_locale(hreflang : String) : String
      language, _, region = hreflang.partition('-')
      region.empty? ? language : "#{language}_#{region.upcase}"
    end
  end

  class Controller
    def seo : SEO::Head
      @__seo ||= SEO::Head.new
    end

    def json_ld(data) : String
      SEO.json_ld_tag(data.to_json, SecureHeaders.policy_nonce(response))
    end

    # Locales the current page exists in (from `Router#locales`).
    def available_locales : Array(String)
      Routes.current_router.try(&.available_locales_for(request.path)) || [] of String
    end

    # The current page in *locale* (path and query).
    def locale_path(locale : String | Symbol) : String
      router = Routes.current_router || raise ArgumentError.new("No router")
      router.localized_path(request.resource, locale)
    end

    def seo_url(path : String) : String
      return path if path.matches?(/\A[a-zA-Z][a-zA-Z0-9+\-.]*:\/\//)
      if base = SEO.base_url
        "#{base.rchop('/')}#{path.starts_with?('/') ? path : "/#{path}"}"
      else
        full_url_for(path)
      end
    end

    def seo_tags : String
      head = seo
      String.build do |io|
        if title = head.page_title
          io << "<title>" << HTML.escape(title) << "</title>\n"
        end
        if description = head.description
          io << %(<meta name="description" content="#{HTML.escape(description)}">\n)
        end
        if robots = head.robots
          io << %(<meta name="robots" content="#{HTML.escape(robots)}">\n)
        end
        canonical = head.canonical.try { |url| seo_url(url) } || (SEO.auto_canonical ? seo_url(request.path) : nil)
        io << %(<link rel="canonical" href="#{HTML.escape(canonical)}">\n) if canonical
        alternates = head.alternates.empty? ? localized_alternates : head.alternates.map { |(lang, href)| {lang, seo_url(href)} }
        alternates.each do |(lang, href)|
          io << %(<link rel="alternate" hreflang="#{HTML.escape(lang)}" href="#{HTML.escape(href)}">\n)
        end
        write_social_tags(io, head, canonical) if SEO.open_graph || SEO.twitter_card
        head.extra_meta.each do |(attr, name, content)|
          io << %(<meta #{attr}="#{HTML.escape(name)}" content="#{HTML.escape(content)}">\n)
        end
        nonce = SecureHeaders.policy_nonce(response)
        head.json_ld_blocks.each { |json| io << SEO.json_ld_tag(json, nonce) << '\n' }
      end
    end

    private def localized_alternates : Array({String, String})
      router = Routes.current_router
      config = router.try(&.locale_config)
      return [] of {String, String} unless router && config
      locales = router.available_locales_for(request.path)
      return [] of {String, String} if locales.empty?
      result = locales.map { |locale| {config.hreflang_for(locale), seo_url(router.localized_path(request.path, locale))} }
      default = locales.includes?(config.default) ? config.default : locales.first
      home = router.localized_path("/", default)
      default_path = router.localized_path(request.path, default)
      x_default = default_path == home && router.find("GET", "/") ? "/" : default_path
      result << {"x-default", seo_url(x_default)}
      result
    end

    private def write_social_tags(io : IO, head : SEO::Head, canonical : String?) : Nil
      title = head.title || SEO.site_name
      image = head.image.try { |url| seo_url(url) }
      if SEO.open_graph
        tags = [] of {String, String}
        tags << {"og:type", head.type}
        tags << {"og:title", title} if title
        tags << {"og:description", head.description.not_nil!} if head.description
        tags << {"og:url", canonical} if canonical
        tags << {"og:image", image} if image
        tags << {"og:site_name", SEO.site_name.not_nil!} if SEO.site_name
        if config = Routes.current_router.try(&.locale_config)
          tags << {"og:locale", SEO.og_locale(config.hreflang_for(I18n.locale))} if config.locales.includes?(I18n.locale)
        end
        tags.each do |(name, content)|
          next if head.defines?("property", name)
          io << %(<meta property="#{name}" content="#{HTML.escape(content)}">\n)
        end
      end
      if SEO.twitter_card && !head.defines?("name", "twitter:card")
        io << %(<meta name="twitter:card" content="#{image ? "summary_large_image" : "summary"}">\n)
      end
    end
  end
end
