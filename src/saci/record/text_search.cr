require "html"

module Saci
  module Record
    # Full-text search with one model-level API: PostgreSQL `tsvector` /
    # `tsquery` on PostgreSQL, an FTS5 index on SQLite.
    #
    # ```
    # # migration
    # add_search_index :bills, {title: "A", body: "B"}, config: "portuguese", unaccent: true
    #
    # class Bill < ApplicationRecord
    #   search_scope :search, against: {title: "A", body: "B"}, config: "portuguese",
    #     unaccent: true, prefix: true, column: :search_vector
    # end
    #
    # Bill.search("creche municipal").where(status: "open").limit(20)
    # bill.search_rank            # => 0.6079
    # Bill.search("creche", highlight: :body).first.try(&.search_highlight(:body))
    # ```
    #
    # On PostgreSQL the scope matches `vector @@ to_tsquery(config, ...)`,
    # where the vector is the stored `column:` when given and is otherwise
    # computed from `against:`; it selects `ts_rank` (or `ts_rank_cd`) as
    # `search_rank` and orders by it. `unaccent: true` uses the
    # `<config>_unaccent` text search configuration (created by
    # `add_search_index`, `t.tsvector ..., unaccent: true` or
    # `create_unaccent_search_config`), so stored vectors, queries and
    # highlights all ignore accents.
    #
    # On SQLite the scope joins the `<table>_fts` FTS5 index (created by
    # `add_search_index` or `create_fts_table` with the `against` columns,
    # in that order), ranks with `bm25` using the `against` weights and
    # highlights with `snippet`. `config:` and `column:` are ignored there;
    # accents are folded by the index tokenizer instead.
    #
    # The query string is user input: it is split into words, each word is
    # quoted (no operator syntax reaches the database), and the words are
    # combined with AND (`any_word: true` uses OR). `prefix: true` matches
    # word prefixes. A blank query matches nothing.
    module TextSearch
      WEIGHTS = {'A' => 1.0, 'B' => 0.4, 'C' => 0.2, 'D' => 0.1}

      HIGHLIGHT_START = "\u0002"
      HIGHLIGHT_STOP  = "\u0003"

      RANK_COLUMN = "search_rank"

      # Options of one `search_scope`.
      struct Options
        getter against : Array(Tuple(String, Char?))
        getter config : String
        getter unaccent : Bool
        getter prefix : Bool
        getter any_word : Bool
        getter column : String?
        getter ranked_by : Symbol
        getter normalization : Int32
        getter max_words : Int32
        getter min_words : Int32
        getter max_fragments : Int32
        getter fragment_delimiter : String

        def initialize(against, *, config : String | Symbol = "simple", @unaccent : Bool = false, @prefix : Bool = false, @any_word : Bool = false,
                       column : String | Symbol | Nil = nil, @ranked_by : Symbol = :rank, @normalization : Int32 = 0, highlight = nil)
          @against = TextSearch.normalize_against(against)
          @config = TextSearch.validate_config!(config.to_s)
          @column = column.try(&.to_s)
          unless @ranked_by.in?(:rank, :rank_cd)
            raise ArgumentError.new("search_scope ranked_by: expected :rank or :rank_cd, got #{@ranked_by.inspect}")
          end
          h = TextSearch.highlight_options(highlight)
          @max_words = h[:max_words]
          @min_words = h[:min_words]
          @max_fragments = h[:max_fragments]
          @fragment_delimiter = h[:fragment_delimiter]
        end

        # Text search configuration used in SQL: the `<config>_unaccent`
        # variant when `unaccent` is set.
        def search_config : String
          @unaccent ? TextSearch.unaccent_config_name(@config) : @config
        end
      end

      def self.normalize_against(against : Array) : Array(Tuple(String, Char?))
        list = against.map { |c| {c.to_s, nil.as(Char?)} }
        check_against!(list)
      end

      def self.normalize_against(against : Hash | NamedTuple) : Array(Tuple(String, Char?))
        list = [] of Tuple(String, Char?)
        against.each { |col, weight| list << {col.to_s, parse_weight(col.to_s, weight)} }
        check_against!(list)
      end

      def self.normalize_against(against : String | Symbol) : Array(Tuple(String, Char?))
        normalize_against([against])
      end

      private def self.check_against!(list : Array(Tuple(String, Char?))) : Array(Tuple(String, Char?))
        raise ArgumentError.new("full-text search needs at least one column in against:") if list.empty?
        list
      end

      private def self.parse_weight(column : String, weight) : Char?
        return nil if weight.nil?
        w = weight.to_s.upcase
        unless w.size == 1 && WEIGHTS.has_key?(w[0])
          raise ArgumentError.new("full-text search weight for #{column} must be \"A\", \"B\", \"C\" or \"D\" (got #{weight.inspect})")
        end
        w[0]
      end

      def self.validate_config!(config : String) : String
        name = config.downcase
        unless name.matches?(/\A[a-z_][a-z0-9_]*(\.[a-z_][a-z0-9_]*)?\z/)
          raise ArgumentError.new("Invalid text search configuration name #{config.inspect}")
        end
        name
      end

      def self.unaccent_config_name(config : String) : String
        "#{validate_config!(config).split('.').last}_unaccent"
      end

      def self.highlight_options(opts : Nil)
        {max_words: 35, min_words: 15, max_fragments: 0, fragment_delimiter: " ... "}
      end

      def self.highlight_options(opts : NamedTuple)
        d = highlight_options(nil)
        max_words = opts[:max_words]?.try(&.to_i32) || d[:max_words]
        min_words = opts[:min_words]?.try(&.to_i32) || Math.min(d[:min_words], max_words - 1)
        {
          max_words:          max_words,
          min_words:          min_words,
          max_fragments:      opts[:max_fragments]?.try(&.to_i32) || d[:max_fragments],
          fragment_delimiter: opts[:fragment_delimiter]?.try(&.to_s) || d[:fragment_delimiter],
        }
      end

      # `'portuguese'::regconfig`.
      def self.regconfig_sql(config : String) : String
        "'#{validate_config!(config)}'::regconfig"
      end

      # The tsvector expression of `against` columns: each column through
      # `to_tsvector(config, coalesce(col::text, ''))`, weighted with
      # `setweight` when a weight is given, joined with `||`. It is
      # immutable, so it can define a stored generated column. `table`
      # qualifies the columns.
      def self.vector_sql(against : Array(Tuple(String, Char?)), config : String, table : String? = nil) : String
        cfg = regconfig_sql(config)
        against.map do |(col, weight)|
          ref = table ? "#{Record.quote(table, :postgres)}.#{Record.quote(col, :postgres)}" : Record.quote(col, :postgres)
          vec = "to_tsvector(#{cfg}, coalesce(#{ref}::text, ''))"
          weight ? "setweight(#{vec}, '#{weight}')" : vec
        end.join(" || ")
      end

      # Words of a user query (quotes and control characters dropped).
      def self.terms(query : String) : Array(String)
        query.gsub(/[\x00-\x1f"]/, " ").split(/\s+/).reject(&.empty?)
      end

      # `to_tsquery` input: each word as a quoted lexeme (`'word'` or
      # `'word':*`), combined with `&` (or `|`).
      def self.pg_tsquery_text(terms : Array(String), prefix : Bool = false, any_word : Bool = false) : String
        terms.map do |t|
          lexeme = "'#{t.gsub("\\", "\\\\").gsub("'", "''")}'"
          prefix ? "#{lexeme}:*" : lexeme
        end.join(any_word ? " | " : " & ")
      end

      # FTS5 MATCH input: each word as a string (`"word"` or `"word"*`),
      # combined with AND (or OR).
      def self.fts5_query_text(terms : Array(String), prefix : Bool = false, any_word : Bool = false) : String
        terms.map do |t|
          phrase = "\"#{t.gsub('"', "\"\"")}\""
          prefix ? "#{phrase}*" : phrase
        end.join(any_word ? " OR " : " AND ")
      end

      # SQL string literal safe on both adapters (used where a bind
      # parameter cannot go: select list and ORDER BY).
      def self.literal(s : String, adapter : Adapter) : String
        clean = s.delete('\u0000')
        if adapter == :postgres
          "E'#{clean.gsub("\\", "\\\\").gsub("'", "''")}'"
        else
          "'#{clean.gsub("'", "''")}'"
        end
      end

      # Statements that create the `<config>_unaccent` text search
      # configuration (a copy of `config` whose word mappings run the
      # `unaccent` dictionary first) unless it exists, after enabling the
      # `unaccent` extension. PostgreSQL only.
      def self.unaccent_config_sql(config : String) : Array(String)
        base = validate_config!(config)
        name = unaccent_config_name(base)
        create = String.build do |io|
          io << "DO $saci$ DECLARE dicts text; unaccent_dict text; BEGIN "
          io << "IF NOT EXISTS (SELECT 1 FROM pg_ts_config c WHERE c.cfgname = '" << name << "' AND c.cfgnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())) THEN "
          io << "CREATE TEXT SEARCH CONFIGURATION " << Record.quote(name, :postgres) << " (COPY = " << base << "); "
          io << "SELECT string_agg(m.mapdict::regdictionary::text, ', ' ORDER BY m.mapseqno) INTO dicts FROM pg_ts_config_map m "
          io << "WHERE m.mapcfg = " << regconfig_sql(base) << " AND m.maptokentype = (SELECT t.tokid FROM pg_ts_config c, ts_token_type(c.cfgparser) t WHERE c.oid = " << regconfig_sql(base) << " AND t.alias = 'word'); "
          io << "SELECT quote_ident(n.nspname) || '.unaccent' INTO unaccent_dict FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'unaccent'; "
          io << "EXECUTE 'ALTER TEXT SEARCH CONFIGURATION " << Record.quote(name, :postgres).gsub("'", "''") << " ALTER MAPPING FOR hword, hword_part, word WITH ' || unaccent_dict || ', ' || coalesce(dicts, 'simple'); "
          io << "END IF; END $saci$"
        end
        ["CREATE EXTENSION IF NOT EXISTS unaccent", create]
      end

      def self.ensure_unaccent_config(db : DB::Database | DB::Connection, config : String) : Nil
        ad = Record.adapter_of(db)
        unless ad == :postgres
          raise ArgumentError.new("unaccent text search configurations are PostgreSQL-only (adapter: #{ad})")
        end
        unaccent_config_sql(config).each { |sql| Record.exec_compat(db, sql) }
      end

      # Builds the search scope onto `scope` (powers `search_scope`).
      def self.apply(scope : Query(T), klass, options : Options, query : String, highlight = nil) : Query(T) forall T
        ad = Record.adapter_of(klass.connection)
        unless ad.in?(:postgres, :sqlite)
          raise ArgumentError.new("search_scope supports PostgreSQL (tsvector) and SQLite (FTS5); got #{ad}")
        end
        highlight_cols = highlight_columns(highlight)
        against_cols = options.against.map(&.[0])
        highlight_cols.each do |c|
          unless against_cols.includes?(c)
            raise ArgumentError.new("search highlight: #{c.inspect} is not one of the searched columns #{against_cols.inspect}")
          end
        end
        words = terms(query)
        return scope.where("1 = 0") if words.empty?
        if ad == :postgres
          apply_postgres(scope, klass, options, words, highlight_cols)
        else
          apply_sqlite(scope, klass, options, words, highlight_cols)
        end
      end

      private def self.highlight_columns(highlight : Nil) : Array(String)
        [] of String
      end

      private def self.highlight_columns(highlight : Symbol | String) : Array(String)
        [highlight.to_s]
      end

      private def self.highlight_columns(highlight : Array) : Array(String)
        highlight.map(&.to_s)
      end

      private def self.apply_postgres(scope : Query(T), klass, options : Options, words : Array(String), highlight_cols : Array(String)) : Query(T) forall T
        table = klass.table_name
        cfg = regconfig_sql(options.search_config)
        vector = if col = options.column
                   "#{Record.quote(table, :postgres)}.#{Record.quote(col, :postgres)}"
                 else
                   "(#{vector_sql(options.against, options.search_config, table)})"
                 end
        text = pg_tsquery_text(words, options.prefix, options.any_word)
        tsquery = "to_tsquery(#{cfg}, #{literal(text, :postgres)})"
        fn = options.ranked_by == :rank_cd ? "ts_rank_cd" : "ts_rank"
        rank = "#{fn}(#{vector}, #{tsquery}, #{options.normalization})::float8"
        selects = ["#{rank} AS #{RANK_COLUMN}"]
        headline_opts = literal(headline_options(options), :postgres)
        highlight_cols.each do |c|
          source = "coalesce(#{Record.quote(table, :postgres)}.#{Record.quote(c, :postgres)}::text, '')"
          selects << "ts_headline(#{cfg}, #{source}, #{tsquery}, #{headline_opts}) AS #{Record.quote(highlight_column(c), :postgres)}"
        end
        scope.where("#{vector} @@ to_tsquery(#{cfg}, ?)", text)
          .__saci_select_append(selects)
          .order_raw("#{rank} DESC")
      end

      private def self.headline_options(options : Options) : String
        delimiter = options.fragment_delimiter.delete('"')
        "StartSel=#{HIGHLIGHT_START}, StopSel=#{HIGHLIGHT_STOP}, MaxWords=#{options.max_words}, MinWords=#{options.min_words}, " \
        "MaxFragments=#{options.max_fragments}, FragmentDelimiter=\"#{delimiter}\""
      end

      private def self.apply_sqlite(scope : Query(T), klass, options : Options, words : Array(String), highlight_cols : Array(String)) : Query(T) forall T
        table = klass.table_name
        qfts = Record.quote("#{table}_fts", :sqlite)
        qbase = Record.quote(table, :sqlite)
        qpk = Record.quote(klass.__saci_primary_key, :sqlite)
        weights = options.against.map { |(_, w)| WEIGHTS[w || 'A'] }
        bm25 = "bm25(#{qfts}, #{weights.join(", ")})"
        selects = ["(-#{bm25}) AS #{RANK_COLUMN}"]
        against_cols = options.against.map(&.[0])
        tokens = options.max_words.clamp(1, 64)
        ellipsis = literal(options.fragment_delimiter.strip, :sqlite)
        highlight_cols.each do |c|
          idx = against_cols.index!(c)
          selects << "snippet(#{qfts}, #{idx}, '#{HIGHLIGHT_START}', '#{HIGHLIGHT_STOP}', #{ellipsis}, #{tokens}) AS #{Record.quote(highlight_column(c), :sqlite)}"
        end
        scope
          .joins("INNER JOIN #{qfts} ON #{qfts}.rowid = #{qbase}.#{qpk}")
          .where("#{qfts} MATCH ?", fts5_query_text(words, options.prefix, options.any_word))
          .__saci_select_append(selects)
          .order_raw(bm25)
      end

      def self.highlight_column(column : String) : String
        "search_highlight_#{column}"
      end

      # Escapes the highlighted text for HTML and wraps the matches in
      # `start`/`stop`.
      def self.render_highlight(raw : String, start : String, stop : String) : String
        HTML.escape(raw).gsub(HIGHLIGHT_START, start).gsub(HIGHLIGHT_STOP, stop)
      end
    end

    class TableDefinition
      # PostgreSQL `tsvector` column. With `against:` it is a stored
      # generated column built from other columns (weights `"A"`..`"D"`
      # when `against` is a Hash/NamedTuple):
      #
      # ```
      # t.tsvector :search_vector, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true
      # t.index :search_vector, using: :gin
      # ```
      #
      # `unaccent: true` creates the `<config>_unaccent` configuration
      # (and the `unaccent` extension) before the table. Raises on
      # SQLite/MySQL; `add_search_index` is the portable helper.
      def tsvector(name : String | Symbol, against = nil, config : String | Symbol = "simple", unaccent : Bool = false, null : Bool = true)
        if against.nil?
          @columns << ColumnDef.new(name.to_s, :tsvector, null, nil, false)
        else
          cfg = TextSearch.validate_config!(config.to_s)
          @unaccent_configs << cfg if unaccent
          used = unaccent ? TextSearch.unaccent_config_name(cfg) : cfg
          @columns << ColumnDef.new(name.to_s, :tsvector, null, nil, false,
            generated_as: TextSearch.vector_sql(TextSearch.normalize_against(against), used), stored: true)
        end
      end
    end

    class Migration
      # Portable full-text index for `search_scope`. On PostgreSQL it adds
      # a stored generated `tsvector` column (`column:`, default
      # `search_vector`) built from `against` with its weights, plus a GIN
      # index; `unaccent: true` uses the `<config>_unaccent`
      # configuration (created when missing). On SQLite it creates the
      # external-content FTS5 index `<table>_fts` over the `against`
      # columns (tokenizer `unicode61 remove_diacritics 2` when
      # `unaccent: true`, or `tokenize:`). Reversible.
      #
      # ```
      # add_search_index :bills, {title: "A", body: "B"}, config: "portuguese", unaccent: true
      # ```
      def add_search_index(table : String | Symbol, against, config : String | Symbol = "simple", unaccent : Bool = false,
                           column : String | Symbol = :search_vector, tokenize : String? = nil) : Nil
        cols = TextSearch.normalize_against(against)
        ad = Record.adapter_of(@db)
        case ad
        when :postgres
          cfg = TextSearch.validate_config!(config.to_s)
          TextSearch.ensure_unaccent_config(@db, cfg) if unaccent && !@inverting
          used = unaccent ? TextSearch.unaccent_config_name(cfg) : cfg
          add_column(table, column, :tsvector, generated_as: TextSearch.vector_sql(cols, used), stored: true)
          add_index(table, column, using: :gin)
        when :sqlite
          create_fts_table(table, cols.map(&.[0]), tokenize: tokenize || (unaccent ? "unicode61 remove_diacritics 2" : nil), external_content: true)
        else
          raise ArgumentError.new("add_search_index supports PostgreSQL and SQLite (adapter: #{ad})")
        end
      end

      # Drops what `add_search_index` created. Irreversible inside `change`.
      def remove_search_index(table : String | Symbol, column : String | Symbol = :search_vector) : Nil
        if @inverting
          raise IrreversibleMigration.new("Cannot auto-invert remove_search_index #{table}; define up/down instead of change.")
        end
        ad = Record.adapter_of(@db)
        case ad
        when :postgres
          Record.exec_compat(@db, Migration.drop_index_sql(ad, table, Migration.index_name(table, [column.to_s]), if_exists: true))
          remove_column(table, column, if_exists: true)
        when :sqlite
          drop_fts_table(table)
        else
          raise ArgumentError.new("remove_search_index supports PostgreSQL and SQLite (adapter: #{ad})")
        end
      end

      # Creates the `<config>_unaccent` text search configuration (and the
      # `unaccent` extension) when missing. PostgreSQL only; a no-op
      # elsewhere and on rollback.
      def create_unaccent_search_config(config : String | Symbol) : Nil
        return if @inverting || Record.adapter_of(@db) != :postgres
        TextSearch.ensure_unaccent_config(@db, config.to_s)
      end
    end

    class Query(T)
      # Appends select-list entries, keeping the default column list.
      def __saci_select_append(frags : Array(String)) : Query(T)
        base = @select_cols.try(&.dup) || @klass.__saci_column_names.map { |(n, _)| qualified(n) }
        spawn(select_cols: base + frags)
      end
    end

    class Base
      # Declares a full-text search scope (see `Saci::Record::TextSearch`):
      #
      # ```
      # search_scope :search, against: {title: "A", body: "B"}, config: "portuguese",
      #   unaccent: true, prefix: true, column: :search_vector, ranked_by: :rank_cd,
      #   highlight: {max_words: 20, min_words: 5}
      # ```
      #
      # Defines `Model.search(query, highlight: nil)` and the chainable
      # `Query#search`. `highlight:` names searched columns whose
      # highlighted excerpt is selected too (`record.search_highlight(:body)`).
      macro search_scope(name, *, against, config = "simple", unaccent = false, prefix = false, any_word = false, column = nil, ranked_by = :rank, normalization = 0, highlight = nil)
        {% sname = name.id %}
        {% for m in ::Saci::Record::Query.methods %}
          {% if m.name == sname && !m.annotation(::Saci::Record::ScopeForwarder) %}
            {% raise "search_scope :#{sname} would shadow Saci::Record::Query##{sname}; pick another name" %}
          {% end %}
        {% end %}

        def self.__saci_search_options_{{sname}} : ::Saci::Record::TextSearch::Options
          ::Saci::Record::TextSearch::Options.new({{against}}, config: {{config}}, unaccent: {{unaccent}}, prefix: {{prefix}},
            any_word: {{any_word}}, column: {{column}}, ranked_by: {{ranked_by}}, normalization: {{normalization}}, highlight: {{highlight}})
        end

        def self.{{sname}}(query : String, *, highlight : Symbol | String | Array(Symbol) | Array(String) | Nil = nil) : ::Saci::Record::Query(self)
          __saci_scope_{{sname}}(all, query, highlight: highlight)
        end

        def self.__saci_scope_{{sname}}(__saci_q : ::Saci::Record::Query(self), query : String, *, highlight : Symbol | String | Array(Symbol) | Array(String) | Nil = nil) : ::Saci::Record::Query(self)
          ::Saci::Record::TextSearch.apply(__saci_q, self, __saci_search_options_{{sname}}, query, highlight)
        end

        class ::Saci::Record::Query(T)
          @[::Saci::Record::ScopeForwarder]
          def {{sname}}(*args, **opts) : ::Saci::Record::Query(T)
            T.__saci_scope_{{sname}}(self, *args, **opts)
          end
        end
      end

      # Relevance of a record loaded through a `search_scope` (higher is
      # better), nil otherwise.
      def search_rank : Float64?
        case v = read_attribute(TextSearch::RANK_COLUMN)
        when Float64 then v
        when Number  then v.to_f64
        when String  then v.to_f64?
        else              nil
        end
      end

      # Highlighted excerpt of `column` (requested with `highlight:` on the
      # search scope), HTML-escaped, matches wrapped in `start`/`stop`.
      def search_highlight(column : Symbol | String, start : String = "<mark>", stop : String = "</mark>") : String?
        raw = read_attribute(TextSearch.highlight_column(column.to_s))
        raw.is_a?(String) ? TextSearch.render_highlight(raw, start, stop) : nil
      end
    end
  end
end
