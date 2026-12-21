require "html"
require "uri"
require "./i18n"

module Saci
  # Kaminari/pagy-like pagination over `Saci::Record::Query`.
  #
  # ```
  # page = Saci::Pagination.paginate(
  #   Post.where(published: true).order(created_at: :desc),
  #   page: params.int("page", 1) || 1, # non-numeric query values fall back
  #   per_page: 25                      # to the default via `params.int`
  # )
  # page.records     # => Array(Post) for the current page
  # page.total_count # => Int64 across all pages
  # render html: Saci::Pagination.paginate_nav(page, "/posts")
  # ```
  #
  # `paginate` accepts `Int` only — non-numeric input is the caller's job
  # (`params.int("page", 1) || 1` returns the fallback for missing or
  # non-numeric values). Out-of-range pages clamp to the last page;
  # `per_page` clamps to `1..max_per_page` (default `MAX_PER_PAGE`, 100;
  # values below 1 fall back to `DEFAULT_PER_PAGE`).
  #
  # Exactly two queries run per call: one `COUNT(*)` (filters/joins apply,
  # `ORDER`/`LIMIT`/`OFFSET` do not — same as `Query#count`) and one page
  # fetch. Filters and ordering on the given query are preserved.
  module Pagination
    MAX_PER_PAGE     = 100
    DEFAULT_PER_PAGE =  25

    class Page(T)
      getter records : Array(T)
      getter total_count : Int64
      getter total_pages : Int32
      getter current_page : Int32
      getter per_page : Int32
      getter next_page : Int32?
      getter prev_page : Int32?

      def initialize(
        @records : Array(T),
        @total_count : Int64,
        @total_pages : Int32,
        @current_page : Int32,
        @per_page : Int32,
        @next_page : Int32?,
        @prev_page : Int32?,
      )
      end
    end

    def self.paginate(query : Record::Query(T), page : Int = 1, per_page : Int = DEFAULT_PER_PAGE, max_per_page : Int = MAX_PER_PAGE) : Page(T) forall T
      pp = sanitize_per_page(per_page, max_per_page)
      total = query.count
      total_pages = total <= 0 ? 0_i32 : ((total + pp - 1) // pp).to_i32
      current = sanitize_page(page, total_pages)
      records = query.limit(pp).offset((current - 1) * pp).to_a
      next_page = current < total_pages ? (current + 1) : nil
      prev_page = total_pages > 0 && current > 1 ? (current - 1) : nil
      Page(T).new(records, total, total_pages, current, pp, next_page, prev_page)
    end

    # Paginates a raw SQL `SELECT` with positional *args* (same bind values
    # as `Record.select_all`). The total comes from a wrapped `COUNT(*)`, so
    # grouped and aggregate queries work; the page slice is the original
    # statement plus `LIMIT`/`OFFSET`. Rows are returned as
    # `Hash(String, Record::Value)` by default; pass `as:` to read typed
    # tuples or named tuples like `Record.select_rows`.
    #
    # ```
    # page = Saci::Pagination.paginate_sql(
    #   "SELECT year, COUNT(*) AS total FROM posts GROUP BY year ORDER BY year",
    #   [] of Saci::Record::Value,
    #   page: 2, per: 20
    # )
    # page.records # => [{"year" => 2025_i64, "total" => 12_i64}, ...]
    # ```
    def self.paginate_sql(sql : String, args : Array = [] of Record::Value, *, page : Int = 1, per : Int = DEFAULT_PER_PAGE,
                          max_per : Int = MAX_PER_PAGE, db : DB::Database | DB::Connection = Record.connection) : Page(Hash(String, Record::Value))
      paginate_sql_with(sql, args, page: page, per: per, max_per: max_per, db: db) do |page_sql|
        Record.select_all(page_sql, args, db: db)
      end
    end

    # Typed-rows form of `paginate_sql` (see `Record.select_rows`).
    def self.paginate_sql(sql : String, args : Array = [] of Record::Value, *, as types : Tuple, page : Int = 1, per : Int = DEFAULT_PER_PAGE,
                          max_per : Int = MAX_PER_PAGE, db : DB::Database | DB::Connection = Record.connection)
      paginate_sql_with(sql, args, page: page, per: per, max_per: max_per, db: db) do |page_sql|
        Record.select_rows(page_sql, args, as: types, db: db)
      end
    end

    # Named-tuple form of `paginate_sql` (see `Record.select_rows`).
    def self.paginate_sql(sql : String, args : Array = [] of Record::Value, *, as types : NamedTuple, page : Int = 1, per : Int = DEFAULT_PER_PAGE,
                          max_per : Int = MAX_PER_PAGE, db : DB::Database | DB::Connection = Record.connection)
      paginate_sql_with(sql, args, page: page, per: per, max_per: max_per, db: db) do |page_sql|
        Record.select_rows(page_sql, args, as: types, db: db)
      end
    end

    private def self.paginate_sql_with(sql : String, args : Array, *, page : Int, per : Int, max_per : Int,
                                       db : DB::Database | DB::Connection, &fetch : String -> Array(T)) : Page(T) forall T
      pp = sanitize_per_page(per, max_per)
      base = sql.strip
      while base.ends_with?(';')
        base = base[0...-1].strip
      end
      total_value = Record.select_value("SELECT COUNT(*) FROM (#{base}) AS saci_pagination_count", args, db: db)
      total = Record.to_i64(total_value) || 0_i64
      total_pages = total <= 0 ? 0_i32 : ((total + pp - 1) // pp).to_i32
      current = sanitize_page(page, total_pages)
      records = fetch.call("#{base} LIMIT #{pp} OFFSET #{(current - 1) * pp}")
      next_page = current < total_pages ? (current + 1) : nil
      prev_page = total_pages > 0 && current > 1 ? (current - 1) : nil
      Page(T).new(records, total, total_pages, current, pp, next_page, prev_page)
    end

    # Builds a page URL for *request*, preserving its path and all query
    # parameters except an existing `page`, which is replaced with *page*.
    #
    # ```
    # request = HTTP::Request.new("GET", "/posts?year=2026&q=x")
    # Saci::Pagination.page_url(request, 2) # => "/posts?year=2026&q=x&page=2"
    # ```
    def self.page_url(request : HTTP::Request, page : Int) : String
      path = request.path || "/"
      pairs = [] of String
      if query = request.query
        query.split('&').each do |part|
          next if part.empty?
          raw_key = part.partition('=')[0]
          key = raw_key.includes?('%') || raw_key.includes?('+') ? URI.decode_www_form(raw_key) : raw_key
          next if key == "page"
          pairs << part
        end
      end
      pairs << "page=#{page}"
      "#{path}?#{pairs.join("&")}"
    end

    # Context convenience overload for `page_url`.
    def self.page_url(context : HTTP::Server::Context, page : Int) : String
      page_url(context.request, page)
    end

    # Windowed page navigation (`/base`, `/base/page/N`, ...), mirroring
    # `Saci::Views.page_numbers` semantics: first/last plus a `window`
    # around the current page, `…` gaps, `rel="prev"`/`rel="next"` links,
    # and the current page marked with `aria-current="page"`.
    # `base_path` honors `:page` / `%{page}` placeholders and `?`-style
    # query strings, exactly like `page_numbers`. Returns `""` when there
    # is one page or less (empty result sets render nothing).
    #
    # Link texts go through `Saci::I18n` (see `Pagination.label`):
    #
    # ```yaml
    # pt-BR:
    #   saci:
    #     pagination:
    #       prev: "← Anterior"
    #       next: "Próxima →"
    #       gap: "…"
    #       label: "Páginas"   # optional aria-label for the <nav>
    # ```
    def self.paginate_nav(page : Page(T), base_path : String, window : Int32 = 2) : String forall T
      total = page.total_pages
      return "" if total <= 1
      current = page.current_page.clamp(1, total)
      pages = [] of Int32?
      (1..total).each do |p|
        if p == 1 || p == total || (p - current).abs <= window
          pages << p
        elsif pages.last != nil
          pages << nil
        end
      end
      String.build do |io|
        io << nav_open_tag
        if current > 1
          io << %(<a href="#{HTML.escape(nav_url(base_path, current - 1))}" rel="prev">#{label(:prev)}</a>)
        end
        pages.each do |p|
          if p.nil?
            io << %(<span class="gap">#{label(:gap)}</span>)
          elsif p == current
            io << %(<span class="current" aria-current="page">#{p}</span>)
          else
            io << %(<a href="#{HTML.escape(nav_url(base_path, p))}">#{p}</a>)
          end
        end
        if current < total
          io << %(<a href="#{HTML.escape(nav_url(base_path, current + 1))}" rel="next">#{label(:next)}</a>)
        end
        io << "</nav>"
      end
    end

    LABEL_DEFAULTS = {prev: "« Prev", next: "Next »", gap: "…"}

    # HTML-escaped link text for `:prev`, `:next` or `:gap`, from
    # `saci.pagination.<name>` in the current locale (English defaults).
    # Shared by `paginate_nav` and `Saci::Views.page_numbers`.
    def self.label(name : Symbol) : String
      default = case name
                when :prev then LABEL_DEFAULTS[:prev]
                when :next then LABEL_DEFAULTS[:next]
                else            LABEL_DEFAULTS[:gap]
                end
      HTML.escape(Saci::I18n.t("saci.pagination.#{name}", default: default))
    end

    # `<nav class="pagination">`, with an `aria-label` when
    # `saci.pagination.label` is translated.
    def self.nav_open_tag : String
      if Saci::I18n.exists?("saci.pagination.label")
        %(<nav class="pagination" aria-label="#{HTML.escape(Saci::I18n.t("saci.pagination.label"))}">)
      else
        %(<nav class="pagination">)
      end
    end

    private def self.sanitize_per_page(per_page : Int, max_per_page : Int) : Int32
      value = per_page < 1 ? DEFAULT_PER_PAGE.to_i64 : per_page.to_i64
      limit = max_per_page < 1 ? MAX_PER_PAGE.to_i64 : max_per_page.to_i64
      limit = Int32::MAX.to_i64 if limit > Int32::MAX
      return limit.to_i32 if value > limit
      value.to_i32
    end

    private def self.sanitize_page(page : Int, total_pages : Int32) : Int32
      return 1_i32 if total_pages <= 0
      return 1_i32 if page < 1
      return total_pages if page > total_pages
      page.to_i32
    end

    # Same URL conventions as `Saci::Views.page_numbers`: `:page` /
    # `%{page}` placeholders, `?page=N` when a query string is present,
    # otherwise `base` for page 1 and `base/page/N` for the rest.
    private def self.nav_url(base : String, page : Int32) : String
      if base.includes?(":page")
        base.sub(":page", page.to_s)
      elsif base.includes?("%{page}")
        base.gsub("%{page}", page.to_s)
      elsif base.includes?("?")
        "#{base}&page=#{page}"
      elsif page == 1
        base
      else
        stripped = base.ends_with?("/") ? base[0...-1] : base
        "#{stripped}/page/#{page}"
      end
    end
  end
end
