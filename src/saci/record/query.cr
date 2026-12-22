class Fiber
  @__saci_record_lookup_args : Array(Saci::Record::Value)? = nil

  @[AlwaysInline]
  def __saci_record_lookup_args : Array(Saci::Record::Value)?
    @__saci_record_lookup_args
  end

  @[AlwaysInline]
  def __saci_record_lookup_args=(value : Array(Saci::Record::Value)?) : Array(Saci::Record::Value)?
    @__saci_record_lookup_args = value
  end
end

module Saci
  module Record
    # Raised by `sole` / `find_sole_by` when a scope contains more than one
    # record (Rails: `ActiveRecord::SoleRecordExceeded`). A missing record
    # raises `RecordNotFound` instead.
    class SoleRecordExceeded < Exception
    end

    # Marks the `Query` methods that the `scope` macro generates, so a
    # second model declaring a scope with the same name may redefine them
    # while a scope that would shadow a real `Query` method is rejected.
    annotation ScopeForwarder
    end

    # Association-proxy wiring for `Query`, allocated only when a query is
    # bound to an owner (association readers/build/create or HABTM).
    class QueryWiring
      property owner : Saci::Record::Base? = nil
      property owner_fk : String? = nil
      property owner_assoc : String? = nil
      property inverse_owner : Saci::Record::Base? = nil
      property inverse_fk : String? = nil
      property through_rows : Array(Saci::Record::Base)? = nil
      property through_fk : String? = nil
      property through_source_on_join : Bool = false
      property lazy_owner : Saci::Record::Base? = nil
      property lazy_assoc : String? = nil
      property habtm_owner : Saci::Record::Base? = nil
      property habtm_table : String? = nil
      property habtm_fk : String? = nil
      property habtm_afk : String? = nil
    end

    # Rarely-used query options kept off the hot `Query` object so plain
    # relations allocate a smaller instance. Allocated only when one of these
    # options is set.
    class QueryExtras
      EMPTY_STRINGS = [] of String
      EMPTY_VALUES  = [] of Value
      EMPTY_NESTED  = {} of String => Array(String)

      property from_clause : String?
      property lock_clause : String?
      property annotations : Array(String)
      property references : Array(String)
      property eager_loads : Array(String)
      property strict_loading_flag : Symbol?
      property having : Array(String)
      property having_params : Array(Value)
      property group_cols : Array(String)
      property nested_includes : Hash(String, Array(String))
      property joins : Array(String)
      property select_cols : Array(String)?

      def initialize(@from_clause : String? = nil, @lock_clause : String? = nil,
                     @annotations : Array(String) = EMPTY_STRINGS,
                     @references : Array(String) = EMPTY_STRINGS,
                     @eager_loads : Array(String) = EMPTY_STRINGS,
                     @strict_loading_flag : Symbol? = nil,
                     @having : Array(String) = EMPTY_STRINGS,
                     @having_params : Array(Value) = EMPTY_VALUES,
                     @group_cols : Array(String) = EMPTY_STRINGS,
                     @nested_includes : Hash(String, Array(String)) = EMPTY_NESTED,
                     @joins : Array(String) = EMPTY_STRINGS,
                     @select_cols : Array(String)? = nil)
      end
    end

    # Bounded, thread-safe per-model cache of rendered SQL text keyed by
    # query shape. Once `MAX_ENTRIES` distinct shapes are stored, new shapes
    # are rendered without being cached.
    class SqlCache
      MAX_ENTRIES = 256

      # Structural query-shape key: compares the shape fields directly so
      # cache lookups do not allocate a key string on every query.
      struct ShapeKey
        getter kind : Char
        getter adapter : Char
        getter flags : UInt8
        getter limit : Int32?
        getter offset : Int32?
        getter limit_override : Int32?
        getter conditions : Array(String)
        getter order : Array(String)
        getter joins : Array(String)
        getter group_cols : Array(String)
        getter having : Array(String)
        getter annotations : Array(String)
        getter select_cols : Array(String)?
        getter columns : Array(String)?
        getter extra_columns : Array(String)?
        getter from_clause : String?
        getter lock_clause : String?
        getter column : String?

        def initialize(@kind : Char, @adapter : Char, @flags : UInt8,
                       @limit : Int32?, @offset : Int32?, @limit_override : Int32?,
                       @conditions : Array(String), @order : Array(String),
                       @joins : Array(String), @group_cols : Array(String),
                       @having : Array(String), @annotations : Array(String),
                       @select_cols : Array(String)?, @columns : Array(String)?,
                       @extra_columns : Array(String)?, @from_clause : String?,
                       @lock_clause : String?, @column : String? = nil)
        end

        def ==(other : ShapeKey) : Bool
          @kind == other.kind && @adapter == other.adapter && @flags == other.flags &&
            @limit == other.limit && @offset == other.offset &&
            @limit_override == other.limit_override &&
            @conditions == other.conditions && @order == other.order &&
            @joins == other.joins && @group_cols == other.group_cols &&
            @having == other.having && @annotations == other.annotations &&
            @select_cols == other.select_cols && @columns == other.columns &&
            @extra_columns == other.extra_columns && @from_clause == other.from_clause &&
            @lock_clause == other.lock_clause && @column == other.column
        end

        def ==(other) : Bool
          other.is_a?(ShapeKey) && self == other
        end

        def hash(hasher)
          hasher = @kind.hash(hasher)
          hasher = @adapter.hash(hasher)
          hasher = @flags.hash(hasher)
          hasher = @limit.hash(hasher)
          hasher = @offset.hash(hasher)
          hasher = @limit_override.hash(hasher)
          hasher = @conditions.hash(hasher)
          hasher = @order.hash(hasher)
          hasher = @joins.hash(hasher)
          hasher = @group_cols.hash(hasher)
          hasher = @having.hash(hasher)
          hasher = @annotations.hash(hasher)
          hasher = @select_cols.hash(hasher)
          hasher = @columns.hash(hasher)
          hasher = @extra_columns.hash(hasher)
          hasher = @from_clause.hash(hasher)
          hasher = @lock_clause.hash(hasher)
          @column.hash(hasher)
        end
      end

      # Structural write-SQL key: kind + adapter + a 128-column bitmask of
      # written columns (per-model cache, so table/pk/lock are implicit).
      struct WriteKey
        getter kind : Char
        getter adapter : Char
        getter mask_lo : UInt64
        getter mask_hi : UInt64

        def initialize(@kind : Char, @adapter : Char, @mask_lo : UInt64, @mask_hi : UInt64)
        end

        def ==(other : WriteKey) : Bool
          @kind == other.kind && @adapter == other.adapter &&
            @mask_lo == other.mask_lo && @mask_hi == other.mask_hi
        end

        def ==(other) : Bool
          other.is_a?(WriteKey) && self == other
        end

        def hash(hasher)
          hasher = @kind.hash(hasher)
          hasher = @adapter.hash(hasher)
          hasher = @mask_lo.hash(hasher)
          @mask_hi.hash(hasher)
        end
      end

      @entries = Atomic(Hash(String, String)).new({} of String => String)
      @shapes = Atomic(Hash(ShapeKey, String)).new({} of ShapeKey => String)
      @writes = Atomic(Hash(WriteKey, String)).new({} of WriteKey => String)
      @mutex = Mutex.new

      def fetch(key : String) : String?
        @entries.get(:acquire)[key]?
      end

      def store(key : String, value : String) : Nil
        @mutex.synchronize do
          current = @entries.get(:relaxed)
          return if current.has_key?(key) || total_size >= MAX_ENTRIES
          updated = current.dup
          updated[key] = value
          @entries.set(updated, :release)
        end
      end

      def fetch_shape(key : ShapeKey) : String?
        @shapes.get(:acquire)[key]?
      end

      def store_shape(key : ShapeKey, value : String) : Nil
        @mutex.synchronize do
          current = @shapes.get(:relaxed)
          return if current.has_key?(key) || total_size >= MAX_ENTRIES
          updated = current.dup
          updated[key] = value
          @shapes.set(updated, :release)
        end
      end

      def fetch_write(key : WriteKey) : String?
        @writes.get(:acquire)[key]?
      end

      def store_write(key : WriteKey, value : String) : Nil
        @mutex.synchronize do
          current = @writes.get(:relaxed)
          return if current.has_key?(key) || total_size >= MAX_ENTRIES
          updated = current.dup
          updated[key] = value
          @writes.set(updated, :release)
        end
      end

      private def total_size : Int32
        @entries.get(:relaxed).size + @shapes.get(:relaxed).size + @writes.get(:relaxed).size
      end

      def clear : Nil
        @mutex.synchronize do
          @entries.set({} of String => String, :release)
          @shapes.set({} of ShapeKey => String, :release)
          @writes.set({} of WriteKey => String, :release)
        end
      end

      def size : Int32
        @entries.get(:acquire).size + @shapes.get(:acquire).size + @writes.get(:acquire).size
      end
    end

    def self.adapter_cache_code(ad : Adapter) : Char
      case ad
      when :sqlite   then 's'
      when :postgres then 'p'
      when :mysql    then 'm'
      else                'x'
      end
    end

    # Chainable, Rails-relation-like query builder.
    #
    # ```
    # Post.where(published: true).where("views > ?", 10)
    #   .order(created_at: :desc).limit(5).offset(10).to_a
    # ```
    class Query(T)
      include Enumerable(T)

      EMPTY_STRINGS = [] of String
      EMPTY_VALUES  = [] of Value
      EMPTY_NESTED  = {} of String => Array(String)

      # New scope flags (`none`, `having`, `from`, `lock`, ...) are optional
      # trailing parameters so existing positional `Query(T).new` calls keep
      # working. Every chain method goes through `spawn`.
      def initialize(@klass : T.class, @conditions : Array(String) = EMPTY_STRINGS, @params : Array(Value) = EMPTY_VALUES, @order : Array(String) = EMPTY_STRINGS, @limit : Int32? = nil, @offset : Int32? = nil, select_cols : Array(String)? = nil, @distinct_flag : Bool = false, joins : Array(String) = EMPTY_STRINGS, group_cols : Array(String) = EMPTY_STRINGS, @includes : Array(String) = EMPTY_STRINGS, nested_includes : Hash(String, Array(String)) = EMPTY_NESTED, @records : Array(T)? = nil, @none_flag : Bool = false, having : Array(String) = EMPTY_STRINGS, from_clause : String? = nil, annotations : Array(String) = EMPTY_STRINGS, @readonly_flag : Bool = false, lock_clause : String? = nil, references : Array(String) = EMPTY_STRINGS, having_params : Array(Value) = EMPTY_VALUES)
        if from_clause.nil? && lock_clause.nil? && annotations.empty? && references.empty? && having.empty? && having_params.empty? && group_cols.empty? && joins.empty? && nested_includes.empty? && select_cols.nil?
          @__saci_extras = nil
        else
          @__saci_extras = QueryExtras.new(from_clause, lock_clause, annotations, references, EMPTY_STRINGS, nil, having, having_params, group_cols, nested_includes, joins, select_cols)
        end
      end

      @__saci_extras : QueryExtras? = nil

      @[AlwaysInline]
      protected def extras_from_clause : String?
        e = @__saci_extras
        e ? e.from_clause : nil
      end

      @[AlwaysInline]
      protected def extras_lock_clause : String?
        e = @__saci_extras
        e ? e.lock_clause : nil
      end

      @[AlwaysInline]
      protected def extras_annotations : Array(String)
        e = @__saci_extras
        e ? e.annotations : EMPTY_STRINGS
      end

      @[AlwaysInline]
      protected def extras_references : Array(String)
        e = @__saci_extras
        e ? e.references : EMPTY_STRINGS
      end

      @[AlwaysInline]
      protected def extras_having : Array(String)
        e = @__saci_extras
        e ? e.having : EMPTY_STRINGS
      end

      @[AlwaysInline]
      protected def extras_having_params : Array(Value)
        e = @__saci_extras
        e ? e.having_params : EMPTY_VALUES
      end

      @[AlwaysInline]
      protected def extras_group_cols : Array(String)
        e = @__saci_extras
        e ? e.group_cols : EMPTY_STRINGS
      end

      @[AlwaysInline]
      protected def extras_nested_includes : Hash(String, Array(String))
        e = @__saci_extras
        e ? e.nested_includes : EMPTY_NESTED
      end

      @[AlwaysInline]
      protected def extras_joins : Array(String)
        e = @__saci_extras
        e ? e.joins : EMPTY_STRINGS
      end

      @[AlwaysInline]
      protected def extras_select_cols : Array(String)?
        e = @__saci_extras
        e ? e.select_cols : nil
      end

      @[AlwaysInline]
      private def ensure_extras : QueryExtras
        @__saci_extras ||= QueryExtras.new(nil, nil, EMPTY_STRINGS, EMPTY_STRINGS, EMPTY_STRINGS, nil)
      end

      # :nodoc:
      def __saci_find_sql(ad : Adapter) : String
        build_select_sql(ad, limit_override: 1)
      end

      # Evaluates a `scope` body with this query as the default receiver
      # (`where(...)` inside the lambda means `self.where(...)`).
      def __saci_within_scope(&)
        with self yield
      end

      # Owner piping for association scopes (`author.posts.build(...)`,
      # `author.posts.create(...)`, autosave registration — G240) and HABTM
      # collection proxies (G33). Allocated only for such queries.
      @__saci_wiring : QueryWiring? = nil

      private def wiring : QueryWiring
        @__saci_wiring ||= QueryWiring.new
      end

      # Adapter of the model's database (resolved per call so
      # `connected_to` switches and transactions behave).
      private def adapter : Adapter
        Record.adapter_of(@klass.connection)
      end

      # `"table"."col"` — base-table references stay unambiguous under `joins`.
      private def qualified(col : String | Symbol, ad : Adapter = adapter) : String
        name = col.is_a?(String) ? col : col.to_s
        table = @klass.table_name
        q = ad == :mysql ? '`' : '"'
        if !table.includes?('.') && !table.includes?(q) && !name.includes?('.') && !name.includes?(q)
          return ad == :mysql ? %(`#{table}`.`#{name}`) : %("#{table}"."#{name}")
        end
        cap = Record.quoted_identifier_size(table, ad) + 1 + Record.quoted_identifier_size(name, ad)
        String.build(cap) do |io|
          Record.quote_into(io, table, ad)
          io << '.'
          Record.quote_into(io, name, ad)
        end
      end

      private def append_string(values : Array(String), value : String) : Array(String)
        result = Array(String).new(values.size + 1)
        result.concat(values)
        result << value
        result
      end

      private def condition_sql(name : String, suffix : String, ad : Adapter) : String
        q = ad == :mysql ? '`' : '"'
        if !name.includes?('.') && !name.includes?(q)
          return ad == :mysql ? %(`#{name}`#{suffix}) : %("#{name}"#{suffix})
        end
        String.build do |io|
          Record.quote_into(io, name, ad)
          io << suffix
        end
      end

      private def append_param(values : Array(Value), value : Value) : Array(Value)
        result = Array(Value).new(values.size + 1)
        result.concat(values)
        result << value
        result
      end

      # Clone with overrides — every chain method funnels through here so
      # `select`/`distinct`/`joins`/`group`/`includes` survive chaining.
      # Any scope change drops preloaded `@records` (fresh SQL scope).
      # False on `__saci_table_query` relations (uniqueness checks), which
      # span every STI class in the table and load all rows as `T`.
      @__saci_sti_dispatch = true
      @__saci_cache_unsafe = false

      def __saci_without_sti_dispatch : self
        @__saci_sti_dispatch = false
        self
      end

      # :nodoc:
      def __saci_cache_unsafe=(value : Bool) : Bool
        @__saci_cache_unsafe = value
      end

      # :nodoc:
      def __saci_cache_unsafe? : Bool
        @__saci_cache_unsafe
      end

      # :nodoc:
      def __saci_mark_cache_unsafe : self
        @__saci_cache_unsafe = true
        self
      end

      # Unchanged scopes are shared with the spawned query and must never be
      # mutated in place; chain methods always build new arrays/hashes.
      private def spawn(conditions : Array(String) = @conditions, params : Array(Value) = @params, order : Array(String) = @order, limit : Int32? = @limit, offset : Int32? = @offset, select_cols : Array(String)? = extras_select_cols, distinct_flag : Bool = @distinct_flag, joins : Array(String) = extras_joins, group_cols : Array(String) = extras_group_cols, includes : Array(String) = @includes, nested_includes : Hash(String, Array(String)) = extras_nested_includes, records : Array(T)? = nil, none_flag : Bool = @none_flag, having : Array(String) = extras_having, from_clause : String? = extras_from_clause, annotations : Array(String) = extras_annotations, readonly_flag : Bool = @readonly_flag, lock_clause : String? = extras_lock_clause, references : Array(String) = extras_references, having_params : Array(Value) = extras_having_params) : Query(T)
        query = Query(T).new(@klass, conditions, params, order, limit, offset, select_cols, distinct_flag, joins, group_cols, includes, nested_includes, records, none_flag, having, from_clause, annotations, readonly_flag, lock_clause, references, having_params)
        query.__saci_without_sti_dispatch unless @__saci_sti_dispatch
        if flag = __saci_strict_loading_flag
          query.__saci_strict_loading_flag = flag
        end
        eager = __saci_eager_loads
        query.__saci_eager_loads = eager unless eager.empty?
        query.__saci_cache_unsafe = @__saci_cache_unsafe
        query
      end

      # `where(title: "x", published: true)` — nil becomes `IS NULL`, a
      # `Range` becomes a bounded comparison (`>=`/`<=`, `<` for exclusive
      # ends; open ends emit a single bound), an `Array` becomes
      # `IN (?, ...)` (see `array_condition`). An `Array(String)` compared
      # against an `Array(String)` (string-array) column stays an equality.
      def where(**conds : Object) : Query(T)
        new_conds, new_params, unsafe = __saci_build_where(@conditions, @params, @__saci_cache_unsafe, conds)
        result = spawn(new_conds, new_params)
        result.__saci_cache_unsafe = unsafe
        result
      end

      # :nodoc:
      # Applies an initial hash condition to a freshly created bare Query,
      # avoiding the intermediate base Query allocation class finders would
      # otherwise spawn before chaining.
      def __saci_init_where(conds : NamedTuple) : self
        new_conds, new_params, unsafe = __saci_build_where(@conditions, @params, @__saci_cache_unsafe, conds)
        @conditions = new_conds
        @params = new_params
        @__saci_cache_unsafe = unsafe
        self
      end

      # :nodoc:
      def __saci_init_where_sql(sql : String) : self
        @conditions = append_string(@conditions, "(#{sql})")
        @__saci_cache_unsafe = true
        self
      end

      # :nodoc:
      def __saci_init_where_sql(sql : String, *args : Object) : self
        ad = adapter
        @conditions = append_string(@conditions, "(#{sql})")
        unless args.empty?
          new_params = Array(Value).new(@params.size + args.size)
          new_params.concat(@params)
          args.each { |a| new_params << Record.to_db(a, ad) }
          @params = new_params
        end
        @__saci_cache_unsafe = true
        self
      end

      # :nodoc:
      def __saci_init_where_sql(sql : String, args : Array(Value)) : self
        ad = adapter
        @conditions = append_string(@conditions, "(#{sql})")
        unless args.empty?
          new_params = Array(Value).new(@params.size + args.size)
          new_params.concat(@params)
          args.each { |a| new_params << Record.to_db(a, ad) }
          @params = new_params
        end
        @__saci_cache_unsafe = true
        self
      end

      # :nodoc:
      # Like `__saci_init_where_sql`, but takes an already-parenthesized
      # condition and adopts the caller-owned `args` array when no prior
      # binds exist (used by batch preloaders).
      def __saci_init_where_sql_owned(sql : String, args : Array(Value)) : self
        ad = adapter
        @conditions = append_string(@conditions, sql)
        unless args.empty?
          if @params.empty?
            args.each_with_index { |a, i| args[i] = Record.to_db(a, ad) }
            @params = args
          else
            new_params = Array(Value).new(@params.size + args.size)
            new_params.concat(@params)
            args.each { |a| new_params << Record.to_db(a, ad) }
            @params = new_params
          end
        end
        @__saci_cache_unsafe = true
        self
      end

      private def __saci_build_where(base_conditions : Array(String), base_params : Array(Value), base_unsafe : Bool, conds : NamedTuple) : {Array(String), Array(Value), Bool}
        ad = adapter
        new_conds = Array(String).new(base_conditions.size + conds.size)
        new_conds.concat(base_conditions)
        new_params = Array(Value).new(base_params.size + conds.size)
        new_params.concat(base_params)
        unsafe = base_unsafe
        conds.each do |key, value|
          name = key.to_s
          if value.is_a?(NamedTuple)
            unsafe = __saci_append_nested_where(name, value, ad, new_conds, new_params, unsafe)
            next
          end
          if blind_column = @klass.__saci_blind_index_column(name)
            unsafe = true if value.nil? || value.is_a?(Array)
            sql, binds = blind_index_condition(name, blind_column, value, ad, negate: false)
            new_conds << sql
            new_params.concat(binds)
            next
          end
          if value.nil?
            unsafe = true
            new_conds << condition_sql(name, " IS NULL", ad)
          elsif value.is_a?(Array) && !string_array_column?(name)
            unsafe = true
            sql, binds = array_condition(name, value, ad, negate: false)
            new_conds << sql
            new_params.concat(binds)
          elsif value.is_a?(Range)
            unsafe = true
            b = value.begin
            e = value.end
            if b.nil? && e.nil?
              # Unbounded — matches everything.
            elsif b.nil?
              new_conds << condition_sql(name, value.excludes_end? ? " < ?" : " <= ?", ad)
              new_params << Record.to_db(e, ad)
            elsif e.nil?
              new_conds << condition_sql(name, " >= ?", ad)
              new_params << Record.to_db(b, ad)
            else
              new_conds << condition_sql(name, " >= ?", ad)
              new_params << Record.to_db(b, ad)
              new_conds << condition_sql(name, value.excludes_end? ? " < ?" : " <= ?", ad)
              new_params << Record.to_db(e, ad)
            end
          else
            new_conds << condition_sql(name, " = ?", ad)
            new_params << Record.to_db(@klass.__saci_query_value(name, value, adapter: ad), ad)
          end
        end
        {new_conds, new_params, unsafe}
      end

      private def __saci_append_nested_where(prefix : String, conds : NamedTuple, ad : Adapter,
                                             out_conds : Array(String), out_params : Array(Value), unsafe : Bool) : Bool
        conds.each do |key, value|
          name = "#{prefix}.#{key}"
          if value.is_a?(NamedTuple)
            unsafe = __saci_append_nested_where(name, value, ad, out_conds, out_params, unsafe)
          elsif value.nil?
            unsafe = true
            out_conds << condition_sql(name, " IS NULL", ad)
          elsif value.is_a?(Array)
            unsafe = true
            sql, binds = array_condition(name, value, ad, negate: false)
            out_conds << sql
            out_params.concat(binds)
          elsif value.is_a?(Range)
            unsafe = true
            b = value.begin
            e = value.end
            if b.nil? && e.nil?
              # Unbounded — matches everything.
            elsif b.nil?
              out_conds << condition_sql(name, value.excludes_end? ? " < ?" : " <= ?", ad)
              out_params << Record.to_db(@klass.__saci_query_value(name, e, adapter: ad), ad)
            elsif e.nil?
              out_conds << condition_sql(name, " >= ?", ad)
              out_params << Record.to_db(@klass.__saci_query_value(name, b, adapter: ad), ad)
            else
              out_conds << condition_sql(name, " >= ?", ad)
              out_params << Record.to_db(@klass.__saci_query_value(name, b, adapter: ad), ad)
              out_conds << condition_sql(name, value.excludes_end? ? " < ?" : " <= ?", ad)
              out_params << Record.to_db(@klass.__saci_query_value(name, e, adapter: ad), ad)
            end
          else
            out_conds << condition_sql(name, " = ?", ad)
            out_params << Record.to_db(@klass.__saci_query_value(name, value, adapter: ad), ad)
          end
        end
        unsafe
      end

      # `where("views > ?", 10)`
      def where(sql : String, *args : Object) : Query(T)
        ad = adapter
        new_conds = append_string(@conditions, "(#{sql})")
        new_params = Array(Value).new(@params.size + args.size)
        new_params.concat(@params)
        args.each { |a| new_params << Record.to_db(a, ad) }
        spawn(new_conds, new_params).__saci_mark_cache_unsafe
      end

      # `where` with an explicit bind array (dynamic-length `IN (...)` lists,
      # which splats cannot express — splats require tuples).
      def where(sql : String, args : Array(Value)) : Query(T)
        ad = adapter
        new_conds = append_string(@conditions, "(#{sql})")
        new_params = Array(Value).new(@params.size + args.size)
        new_params.concat(@params)
        args.each { |a| new_params << Record.to_db(a, ad) }
        spawn(new_conds, new_params).__saci_mark_cache_unsafe
      end

      # `where("published IS NOT NULL")` — raw condition without binds.
      def where(sql : String) : Query(T)
        spawn(conditions: append_string(@conditions, "(#{sql})")).__saci_mark_cache_unsafe
      end

      # :nodoc:
      def __saci_where_eq(column : String, value : Value) : Query(T)
        ad = adapter
        q = ad == :mysql ? '`' : '"'
        condition = if !column.includes?('.') && !column.includes?(q)
                      ad == :mysql ? "(`#{column}` = ?)" : "(\"#{column}\" = ?)"
                    else
                      "(#{condition_sql(column, " = ?", ad)})"
                    end
        spawn(
          conditions: append_string(@conditions, condition),
          params: append_param(@params, value),
        )
      end

      # `where.not(title: "x")` — hash negation (`nil` becomes `IS NOT NULL`,
      # an `Array` becomes `NOT IN (?, ...)`; see `array_condition`).
      def not(**conds : Object) : Query(T)
        ad = adapter
        new_conds = Array(String).new(@conditions.size + conds.size)
        new_conds.concat(@conditions)
        new_params = Array(Value).new(@params.size + conds.size)
        new_params.concat(@params)
        unsafe = @__saci_cache_unsafe
        conds.each do |key, value|
          name = key.to_s
          if blind_column = @klass.__saci_blind_index_column(name)
            unsafe = true if value.nil? || value.is_a?(Array)
            sql, binds = blind_index_condition(name, blind_column, value, ad, negate: true)
            new_conds << sql
            new_params.concat(binds)
            next
          end
          if value.nil?
            unsafe = true
            new_conds << condition_sql(name, " IS NOT NULL", ad)
          elsif value.is_a?(Array) && !string_array_column?(name)
            unsafe = true
            sql, binds = array_condition(name, value, ad, negate: true)
            new_conds << sql
            new_params.concat(binds)
          elsif value.is_a?(Range)
            raise ArgumentError.new("where.not does not support Range values (#{key}); use explicit SQL")
          else
            new_conds << condition_sql(name, " != ?", ad)
            new_params << Record.to_db(@klass.__saci_query_value(name, value, adapter: ad), ad)
          end
        end
        result = spawn(new_conds, new_params)
        result.__saci_cache_unsafe = unsafe
        result
      end

      # Hash-condition SQL for an `Array` value (Rails semantics):
      #
      # - `[1, 2]`      → `col IN (?, ?)` (negated: `col NOT IN (?, ?)`)
      # - `[]`          → `1 = 0` (negated: `1 = 1`)
      # - `[nil, 1]`    → `(col IS NULL OR col IN (?))`
      #   (negated: `(col IS NOT NULL AND col NOT IN (?))`)
      # - `[nil]`       → `col IS NULL` (negated: `col IS NOT NULL`)
      #
      # Each element is converted like a scalar `where` value (`to_db`,
      # deterministic encryption). Lists are bound as-is with one `?` per
      # element — no chunking, so very large arrays are subject to the
      # adapter's bind-parameter limit.
      # Hash condition on a `blind_index` attribute: compares the index
      # column with the value's index under every key version.
      private def blind_index_condition(name : String, column : String, value, ad : Adapter, negate : Bool) : {String, Array(Value)}
        values = case value
                 when Nil    then [nil] of String?
                 when String then [value.as(String?)]
                 when Array  then value.map { |v| v.nil? ? nil : v.to_s.as(String?) }
                 else
                   raise ArgumentError.new("#{name} is a blind index: compare it with a String, an Array of Strings or nil (got #{value.class})")
                 end
        digests = [] of String?
        values.each do |v|
          found = v.nil? ? nil : @klass.__saci_blind_index_lookup(name, v)
          if found.nil? || found.empty?
            digests << nil
          else
            found.each { |digest| digests << digest }
          end
        end
        array_condition(column, digests, ad, negate: negate, raw: true)
      end

      private def array_condition(name : String, values : Array, ad : Adapter, negate : Bool, raw : Bool = false) : {String, Array(Value)}
        has_nil = false
        binds = Array(Value).new(values.size)
        values.each do |v|
          if v.nil?
            has_nil = true
          else
            binds << Record.to_db(raw ? v : @klass.__saci_query_value(name, v, adapter: ad), ad)
          end
        end
        if binds.empty?
          sql = has_nil ? condition_sql(name, negate ? " IS NOT NULL" : " IS NULL", ad) : (negate ? "1 = 1" : "1 = 0")
          return {sql, binds}
        end
        in_sql = String.build do |io|
          Record.quote_into(io, name, ad)
          io << (negate ? " NOT IN (" : " IN (")
          i = 0
          while i < binds.size
            io << ", " if i > 0
            io << '?'
            i += 1
          end
          io << ')'
        end
        sql = if has_nil
                String.build do |io|
                  io << '('
                  Record.quote_into(io, name, ad)
                  io << (negate ? " IS NOT NULL AND " : " IS NULL OR ") << in_sql << ')'
                end
              else
                in_sql
              end
        {sql, binds}
      end

      # True when *key* names an `Array(String)` (string-array) column, whose
      # hash conditions compare the whole array instead of building `IN`.
      private def string_array_column?(name : String) : Bool
        @klass.__saci_column_names.any? { |(n, t)| n == name && t == "Array(String)" }
      end

      # `Post.where(a: 1).or(Post.where(b: 2))` — ORs another query's
      # conditions (and binds) into this one. Scoping (`select`, `joins`,
      # `order`, ...) comes from the receiver.
      def or(other : Query(T)) : Query(T)
        left = @conditions.empty? ? "1 = 1" : @conditions.map { |c| "(#{c})" }.join(" AND ")
        right = other.@conditions.empty? ? "1 = 1" : other.@conditions.map { |c| "(#{c})" }.join(" AND ")
        result = spawn(conditions: ["((#{left}) OR (#{right}))"], params: @params + other.@params)
        result.__saci_cache_unsafe = @__saci_cache_unsafe || other.__saci_cache_unsafe?
        result
      end

      # `Post.where(a: 1).and(Post.where(b: 2))` — ANDs another relation's
      # conditions into the receiver (Rails requires structurally
      # compatible relations; Saci keeps the receiver's other scopes).
      def and(other : Query(T)) : Query(T)
        result = spawn(conditions: @conditions + other.@conditions, params: @params + other.@params)
        result.__saci_cache_unsafe = @__saci_cache_unsafe || other.__saci_cache_unsafe?
        result
      end

      # `merge(other)` — folds another relation's scope into this one.
      #
      # Merge rules (Rails-inspired): WHERE/HAVING/JOIN conditions and
      # annotations accumulate; the *other* relation wins for `order`,
      # `limit`, `offset`, `select`, `from`, `lock` and `distinct` when it
      # actually sets them. Includes are unioned. `none` is sticky.
      def merge(other : Query(T)) : Query(T)
        merged_includes = (@includes + other.@includes).uniq
        merged_nested = extras_nested_includes.dup
        other.extras_nested_includes.each do |k, v|
          merged_nested[k] = ((merged_nested[k]? || [] of String) + v).uniq
        end
        result = spawn(
          conditions: @conditions + other.@conditions,
          params: @params + other.@params,
          order: other.@order.empty? ? @order : other.@order,
          limit: other.@limit.nil? ? @limit : other.@limit,
          offset: other.@offset.nil? ? @offset : other.@offset,
          select_cols: other.extras_select_cols.nil? ? extras_select_cols : other.extras_select_cols,
          distinct_flag: @distinct_flag || other.@distinct_flag,
          joins: extras_joins + other.extras_joins,
          group_cols: other.extras_group_cols.empty? ? extras_group_cols : other.extras_group_cols,
          includes: merged_includes,
          nested_includes: merged_nested,
          none_flag: @none_flag || other.@none_flag,
          having: extras_having + other.extras_having,
          from_clause: other.extras_from_clause.nil? ? extras_from_clause : other.extras_from_clause,
          annotations: extras_annotations + other.extras_annotations,
          lock_clause: other.extras_lock_clause.nil? ? extras_lock_clause : other.extras_lock_clause,
          references: (extras_references + other.extras_references).uniq,
          having_params: extras_having_params + other.extras_having_params,
        )
        result.__saci_cache_unsafe = @__saci_cache_unsafe || other.__saci_cache_unsafe?
        result
      end

      # `rewhere(published: true)` — replaces every existing WHERE clause.
      def rewhere(**conds : Object) : Query(T)
        spawn(conditions: EMPTY_STRINGS, params: EMPTY_VALUES).where(**conds)
      end

      def rewhere(conds : NamedTuple) : Query(T)
        rewhere(**conds)
      end

      # `unscope(:order, :limit, :where, ...)` — removes the named parts.
      # Supported: `:where`, `:order`, `:limit`, `:offset`, `:select`,
      # `:group`, `:joins`, `:includes`, `:having`, `:from`, `:lock`,
      # `:annotate`, `:distinct`.
      def unscope(*parts : Symbol) : Query(T)
        conditions = @conditions
        params = @params
        order = @order
        lim = @limit
        off = @offset
        select_cols = extras_select_cols
        group_cols = extras_group_cols
        joins = extras_joins
        includes = @includes
        nested = extras_nested_includes
        distinct_flag = @distinct_flag
        having = extras_having
        having_params = extras_having_params
        from_clause = extras_from_clause
        lock_clause = extras_lock_clause
        annotations = extras_annotations
        parts.each do |part|
          case part
          when :where    then conditions = EMPTY_STRINGS; params = EMPTY_VALUES
          when :order    then order = EMPTY_STRINGS
          when :limit    then lim = nil
          when :offset   then off = nil
          when :select   then select_cols = nil
          when :group    then group_cols = EMPTY_STRINGS
          when :joins    then joins = EMPTY_STRINGS
          when :includes then includes = EMPTY_STRINGS; nested = EMPTY_NESTED
          when :having   then having = EMPTY_STRINGS; having_params = EMPTY_VALUES
          when :from     then from_clause = nil
          when :lock     then lock_clause = nil
          when :annotate then annotations = EMPTY_STRINGS
          when :distinct then distinct_flag = false
          else
            raise ArgumentError.new("unscope: unsupported part #{part.inspect} (supported: :where, :order, :limit, :offset, :select, :group, :joins, :includes, :having, :from, :lock, :annotate, :distinct)")
          end
        end
        spawn(conditions: conditions, params: params, order: order, limit: lim, offset: off,
          select_cols: select_cols, distinct_flag: distinct_flag, joins: joins,
          group_cols: group_cols, includes: includes, nested_includes: nested,
          having: having, from_clause: from_clause, annotations: annotations,
          lock_clause: lock_clause, having_params: having_params)
      end

      # `none` — a relation that never touches the database and always
      # yields no records (`to_a`, `count`, `exists?`, `pluck`,
      # `update_all` and `delete_all` short-circuit).
      def none : Query(T)
        spawn(none_flag: true)
      end

      # Negates every WHERE condition (`NOT (cond1 AND cond2)`). Binds are
      # preserved in order. An unscoped relation is returned unchanged.
      def invert_where : Query(T)
        return spawn if @conditions.empty?
        joined = @conditions.size == 1 ? @conditions.first : @conditions.map { |c| "(#{c})" }.join(" AND ")
        spawn(conditions: ["NOT (#{joined})"])
      end

      # `select(:title)` / `select(:id, :title)` / `select("COUNT(*) AS n")`.
      # Symbols load partial models (unselected attributes stay nil);
      # raw-SQL expressions are readable via `read_attribute` / `#[]`.
      def select : Query(T)
        raise ArgumentError.new("select requires at least one column")
      end

      def select(*cols : String | Symbol) : Query(T)
        raise ArgumentError.new("select requires at least one column") if cols.empty?
        frags = cols.to_a.map { |c| c.is_a?(Symbol) ? qualified(c.to_s) : c.to_s }
        result = spawn(select_cols: frags)
        result.__saci_cache_unsafe = true if cols.any? { |c| c.is_a?(String) }
        result
      end

      # `distinct` — `SELECT DISTINCT ...`.
      def distinct : Query(T)
        spawn(distinct_flag: true)
      end

      # `group(:tag_id)` — returns a `GroupedQuery` with Rails-style
      # `count` / `sum` / `average` / `minimum` / `maximum` hashes.
      def group : GroupedQuery(T)
        raise ArgumentError.new("group requires at least one column")
      end

      def group(*cols : String | Symbol) : GroupedQuery(T)
        raise ArgumentError.new("group requires at least one column") if cols.empty?
        quoted = cols.to_a.map { |c| c.is_a?(Symbol) ? qualified(c.to_s) : c.to_s }
        q = spawn(group_cols: quoted)
        q.__saci_cache_unsafe = true if cols.any? { |c| c.is_a?(String) }
        GroupedQuery(T).new(q)
      end

      # `joins("INNER JOIN stories ON stories.id = comments.story_id")` —
      # raw SQL appended after FROM (accumulates across calls).
      def joins(sql : String) : Query(T)
        spawn(joins: extras_joins + [sql]).__saci_mark_cache_unsafe
      end

      # `joins(:story)` — symbol form resolving the association's foreign
      # key (`belongs_to` → `target.pk = base.fk`, `has_many`/`has_one` →
      # `target.fk = base.pk`, polymorphic `as:` adds the type condition).
      # Unknown or unjoinable associations raise `ArgumentError`.
      def joins(*names : Symbol) : Query(T)
        frags = names.to_a.map do |n|
          frag = @klass.__saci_join_sql(n.to_s)
          if frag.nil?
            raise ArgumentError.new("Unknown association '#{n}' for joins on #{@klass.name}")
          end
          frag
        end
        spawn(joins: extras_joins + frags)
      end

      # `includes(:user, :posts)` — preloads `belongs_to` / `has_many` /
      # `has_one` / through / HABTM associations in batched extra queries
      # (kills N+1; through chains use one query per level). Unknown
      # association names raise immediately.
      # Nested form `includes(story: :user)` preloads two levels:
      # top-level assocs first, then the nested assoc on each preloaded
      # record (grouped by concrete class, so polymorphic parents work).
      def includes : Query(T)
        self
      end

      def includes(*names : Symbol) : Query(T)
        names.each do |n|
          unless @klass.__saci_assoc_kinds.has_key?(n.to_s)
            raise ArgumentError.new("Unknown association '#{n}' for includes on #{@klass.name}")
          end
        end
        spawn(includes: @includes + names.to_a.map(&.to_s))
      end

      def includes(**nested) : Query(T)
        merged = extras_nested_includes.dup
        nested.each do |parent, children|
          pkey = parent.to_s
          unless @klass.__saci_assoc_kinds.has_key?(pkey)
            raise ArgumentError.new("Unknown association '#{pkey}' for includes on #{@klass.name}")
          end
          list = case children
                 when Symbol then [children.to_s]
                 when String then [children.to_s]
                 when Array  then children.to_a.map(&.to_s)
                 when Tuple  then children.to_a.map(&.to_s)
                 else
                   raise ArgumentError.new("includes(#{pkey}: ...) expects a Symbol or Array of Symbols (got #{children.inspect})")
                 end
          merged[pkey] = (merged[pkey]? || [] of String) + list
        end
        spawn(nested_includes: merged)
      end

      # `preload` is an alias of `includes` for now — Saci always preloads
      # associations in separate queries (there is no join-based preloader).
      def preload(*names : Symbol) : Query(T)
        includes(*names)
      end

      def preload(**nested) : Query(T)
        includes(**nested)
      end

      def preload : Query(T)
        self
      end

      @[AlwaysInline]
      protected def __saci_eager_loads : Array(String)
        e = @__saci_extras
        e ? e.eager_loads : EMPTY_STRINGS
      end

      # :nodoc:
      def __saci_eager_loads=(value : Array(String)) : Array(String)
        ensure_extras.eager_loads = value
      end

      # `eager_load(:user)` — joins the association with `LEFT OUTER JOIN`
      # (like Rails, so rows without a target stay in the result with nil or
      # an empty collection cached) and loads it from the same query: one
      # SELECT for the records and their `belongs_to`, `has_one` and
      # `has_many` targets, with records repeated by a `has_many` join merged.
      # It falls back to a separate preload query (as `includes`) for
      # `through:` and polymorphic `belongs_to` associations (no join is
      # added), targets with a default scope or single-table inheritance, a
      # target table already in the query, custom `select`/`group`/`distinct`,
      # and a `has_many` combined with `limit`/`offset`; joinable fallbacks
      # still use `LEFT OUTER JOIN` so rows without a target are kept.
      # Nested form `eager_load(comments: :author)` eager-loads the parent
      # association and preloads the nested one.
      def eager_load(*names, **nested) : Query(T)
        existing = __saci_eager_loads
        frags = [] of String
        eager_names = [] of String
        joined = Set(String).new
        names.each do |n|
          unless n.is_a?(Symbol)
            raise ArgumentError.new("eager_load expects association names as Symbols (got #{n.inspect})")
          end
          name = n.to_s
          unless @klass.__saci_assoc_kinds.has_key?(name)
            raise ArgumentError.new("Unknown association '#{n}' for eager_load on #{@klass.name}")
          end
          eager_names << name
          unless existing.includes?(name) || joined.includes?(name)
            if frag = __saci_eager_join_fragment(name)
              frags << frag
            end
          end
          joined << name
        end
        merged_nested = extras_nested_includes
        unless nested.empty?
          merged = merged_nested.dup
          nested.each do |parent, children|
            pkey = parent.to_s
            unless @klass.__saci_assoc_kinds.has_key?(pkey)
              raise ArgumentError.new("Unknown association '#{pkey}' for eager_load on #{@klass.name}")
            end
            eager_names << pkey
            unless existing.includes?(pkey) || joined.includes?(pkey)
              if frag = __saci_eager_join_fragment(pkey)
                frags << frag
              end
            end
            joined << pkey
            list = case children
                   when Symbol then [children.to_s]
                   when String then [children.to_s]
                   when Array  then children.to_a.map(&.to_s)
                   when Tuple  then children.to_a.map(&.to_s)
                   else
                     raise ArgumentError.new("eager_load(#{pkey}: ...) expects a Symbol or Array of Symbols (got #{children.inspect})")
                   end
            merged[pkey] = (merged[pkey]? || [] of String) + list
          end
          merged_nested = merged
        end
        query = spawn(joins: extras_joins + frags, nested_includes: merged_nested)
        query.__saci_eager_loads = (existing + eager_names).uniq
        query
      end

      private def __saci_eager_join_fragment(name : String) : String?
        meta = @klass.__saci_assoc_meta(name)
        return nil if meta && (meta.kind == :belongs_to_polymorphic || meta.kind == :through)
        frag = begin
          @klass.__saci_join_sql(name)
        rescue ArgumentError
          nil
        end
        return nil if frag.nil?
        frag.gsub("INNER JOIN", "LEFT OUTER JOIN")
      end

      # `left_joins(:user)` / `left_outer_joins(:user)` — association joins
      # with `LEFT OUTER JOIN` so rows without a matching association stay
      # in the result set.
      def left_joins(*names : Symbol) : Query(T)
        frags = names.to_a.map do |n|
          frag = @klass.__saci_join_sql(n.to_s)
          if frag.nil?
            raise ArgumentError.new("Unknown association '#{n}' for left_joins on #{@klass.name}")
          end
          frag.sub(/^INNER JOIN/, "LEFT OUTER JOIN")
        end
        spawn(joins: extras_joins + frags)
      end

      def left_outer_joins(*names : Symbol) : Query(T)
        left_joins(*names)
      end

      # `without(:comments)` — drops eager-loaded associations from the
      # relation (top-level and nested parents). Does not affect `joins`.
      def without(*names : Symbol) : Query(T)
        drop = names.to_a.map(&.to_s)
        includes = @includes.reject { |n| drop.includes?(n) }
        nested = extras_nested_includes.reject { |k, _| drop.includes?(k) }
        query = spawn(includes: includes, nested_includes: nested)
        query.__saci_eager_loads = __saci_eager_loads.reject { |n| drop.includes?(n) }
        query
      end

      # `references(:user)` — Rails uses this to force joined tables into
      # eager loading. Saci SQL joins are explicit strings, so this is a
      # documented no-op marker retained for API compatibility.
      def references(*names : Symbol) : Query(T)
        spawn(references: (extras_references + names.to_a.map(&.to_s)).uniq)
      end

      # `reselect(:title)` — replaces the SELECT list; `reselect` with no
      # arguments restores the default model columns.
      def reselect : Query(T)
        spawn(select_cols: nil)
      end

      def reselect(*cols : String | Symbol) : Query(T)
        return reselect if cols.empty?
        frags = cols.to_a.map { |c| c.is_a?(Symbol) ? qualified(c.to_s) : c.to_s }
        result = spawn(select_cols: frags)
        result.__saci_cache_unsafe = true if cols.any? { |c| c.is_a?(String) }
        result
      end

      # `regroup(:tag_id)` — replaces the GROUP BY list on a relation (use
      # `group(...)` when grouped aggregates are wanted).
      def regroup(*cols : String | Symbol) : Query(T)
        quoted = cols.to_a.map { |c| c.is_a?(Symbol) ? qualified(c.to_s) : c.to_s }
        result = spawn(group_cols: quoted)
        result.__saci_cache_unsafe = true if cols.any? { |c| c.is_a?(String) }
        result
      end

      # `annotate("load published posts")` — prefixes emitted SQL with
      # `/* ... */` comments (visible in logs / EXPLAIN output).
      def annotate(*comments : String | Symbol) : Query(T)
        spawn(annotations: extras_annotations + comments.to_a.map { |c| c.to_s })
      end

      # `readonly` — records loaded by this query are read-only: saving,
      # updating, touching or destroying them raises `ReadOnlyRecord`.
      @[AlwaysInline]
      protected def __saci_strict_loading_flag : Symbol?
        e = @__saci_extras
        e ? e.strict_loading_flag : nil
      end

      # :nodoc:
      def __saci_strict_loading_flag=(value : Symbol?) : Symbol?
        if value.nil?
          if e = @__saci_extras
            e.strict_loading_flag = nil
          end
        else
          ensure_extras.strict_loading_flag = value
        end
        value
      end

      # Loaded records (and the associations preloaded with them) raise
      # `StrictLoadingViolationError` when an association would load lazily.
      # `mode: :n_plus_one_only` only raises for records loaded together
      # with others (see `Base#strict_loading!`).
      def strict_loading(value : Bool = true, mode : Symbol = :all) : Query(T)
        Record.check_strict_loading_mode!(mode)
        query = spawn
        query.__saci_strict_loading_flag = value ? mode : nil
        query
      end

      # The records this association query loads inherit `owner`'s strict
      # loading mode.
      def __saci_inherit_strict_loading(owner : Saci::Record::Base) : Query(T)
        if __saci_strict_loading_flag.nil?
          if mode = owner.strict_loading_mode
            self.__saci_strict_loading_flag = mode
          end
        end
        self
      end

      def readonly(value : Bool = true) : Query(T)
        spawn(readonly_flag: value)
      end

      # `lock` — on PostgreSQL appends `FOR UPDATE` (or the given raw
      # clause, e.g. `"FOR SHARE"`) to SELECTs. SQLite has no row locks and
      # MySQL is left as a documented no-op in this implementation.
      def lock(clause : String = "FOR UPDATE") : Query(T)
        spawn(lock_clause: clause).__saci_mark_cache_unsafe
      end

      # `from("posts PARTITION (...)")` / `from("(SELECT ...) AS posts")` —
      # replaces the FROM source for SELECT/COUNT/pluck/EXPLAIN. UPDATE and
      # DELETE always target the model's real table.
      def from(source : String) : Query(T)
        spawn(from_clause: source).__saci_mark_cache_unsafe
      end

      # `having("COUNT(*) > ?", 1)` — raw condition with binds, appended to
      # GROUP BY. Binds are tracked separately from WHERE binds so chaining
      # `where` after `having` keeps placeholder order correct.
      def having(sql : String, *args : Object) : Query(T)
        ad = adapter
        new_params = Array(Value).new(extras_having_params.size + args.size)
        new_params.concat(extras_having_params)
        args.each { |a| new_params << Record.to_db(a, ad) }
        spawn(having: append_string(extras_having, "(#{sql})"), having_params: new_params).__saci_mark_cache_unsafe
      end

      def having(sql : String) : Query(T)
        spawn(having: extras_having + ["(#{sql})"]).__saci_mark_cache_unsafe
      end

      def having(sql : String, args : Array(Value)) : Query(T)
        ad = adapter
        new_params = Array(Value).new(extras_having_params.size + args.size)
        new_params.concat(extras_having_params)
        args.each { |a| new_params << Record.to_db(a, ad) }
        spawn(having: append_string(extras_having, "(#{sql})"), having_params: new_params).__saci_mark_cache_unsafe
      end

      # `having(count: 2)` — hash form (`NULL` becomes `IS NULL`, an `Array`
      # becomes `IN (?, ...)`).
      def having(**conds : Object) : Query(T)
        ad = adapter
        new_conds = Array(String).new(extras_having.size + conds.size)
        new_conds.concat(extras_having)
        new_params = Array(Value).new(extras_having_params.size + conds.size)
        new_params.concat(extras_having_params)
        unsafe = @__saci_cache_unsafe
        conds.each do |key, value|
          name = key.to_s
          if value.nil?
            unsafe = true
            new_conds << condition_sql(name, " IS NULL", ad)
          elsif value.is_a?(Array)
            unsafe = true
            sql, binds = array_condition(name, value, ad, negate: false)
            new_conds << sql
            new_params.concat(binds)
          else
            new_conds << condition_sql(name, " = ?", ad)
            new_params << Record.to_db(value, ad)
          end
        end
        result = spawn(having: new_conds, having_params: new_params)
        result.__saci_cache_unsafe = unsafe
        result
      end

      # `optimizer_hints("INDEX(posts idx_posts_title)")` — documented
      # no-op: hints are accepted for Rails API compatibility but never
      # emitted (Saci does not parse optimizer hints per adapter).
      def optimizer_hints(*hints : String) : Query(T)
        self
      end

      # `associated(:user)` — only rows whose association exists. Implemented
      # as `joins(name)` + `distinct`, so `belongs_to`/`has_one`/`has_many`
      # work whenever `joins(name)` does (has_many :through raises, as with
      # `joins`).
      def associated(name : Symbol) : Query(T)
        joins(name).distinct
      end

      # `missing(:bio)` — rows where the column is NULL.
      def missing(col : String | Symbol) : Query(T)
        spawn(conditions: append_string(@conditions, "#{qualified(col)} IS NULL"))
      end

      # `excluding(record)` / `excluding(records)` — drops the given
      # records by primary key. Empty input returns the scope unchanged.
      def excluding(*records : T) : Query(T)
        excluding(records.to_a)
      end

      def excluding(records : Array(T)) : Query(T)
        return spawn if records.empty?
        ad = adapter
        pk = @klass.__saci_primary_key
        ids = records.map { |r| r.__saci_get_attr(pk) }.reject(&.nil?)
        return spawn if ids.empty?
        if ids.size == 1
          spawn(conditions: append_string(@conditions, "#{qualified(pk)} != ?"),
            params: append_param(@params, Record.to_db(ids.first, ad)))
        else
          ph = Array(String).new(ids.size, "?").join(", ")
          new_params = Array(Value).new(@params.size + ids.size)
          new_params.concat(@params)
          ids.each { |v| new_params << Record.to_db(v, ad) }
          spawn(conditions: append_string(@conditions, "#{qualified(pk)} NOT IN (#{ph})"), params: new_params)
        end
      end

      # `in_order_of(:status, ["draft", "live", "archived"])` — orders by
      # the position of the column value in the given list (values not in
      # the list come last). The CASE expression is prepended to any
      # existing order. Values are rendered as escaped SQL literals so no
      # bind-order issues arise with later `where` calls.
      def in_order_of(col : String | Symbol, values : Array) : Query(T)
        return spawn if values.empty?
        ad = adapter
        branches = [] of String
        values.each_with_index do |v, i|
          branches << "WHEN #{sql_literal(v, ad)} THEN #{i + 1}"
        end
        expr = "CASE #{qualified(col)} #{branches.join(" ")} ELSE #{values.size + 1} END"
        spawn(order: [expr] + @order).__saci_mark_cache_unsafe
      end

      # Renders a value as an inline SQL literal (used by `in_order_of`,
      # where binds inside ORDER BY would interleave badly with later WHERE
      # binds). Strings single-quote-escape; everything else is numeric.
      private def sql_literal(v : Object, ad : Adapter) : String
        case v
        when Nil    then "NULL"
        when Bool   then ad == :sqlite ? (v ? "1" : "0") : (v ? "TRUE" : "FALSE")
        when Time   then "'#{v.to_rfc3339.gsub("'", "''")}'"
        when String then "'#{v.gsub("'", "''")}'"
        when Number then v.to_s
        else             "'#{v.to_s.gsub("'", "''")}'"
        end
      end

      private def order_direction(dir : Object) : String
        case dir
        when :desc, :DESC then "DESC"
        when :asc, :ASC   then "ASC"
        else                   dir.to_s.upcase == "DESC" ? "DESC" : "ASC"
        end
      end

      def order(field : Symbol | String, dir : Symbol = :asc) : Query(T)
        ad = adapter
        name = field.is_a?(String) ? field : field.to_s
        table = @klass.table_name
        q = ad == :mysql ? '`' : '"'
        direction = order_direction(dir)
        frag = if !table.includes?('.') && !table.includes?(q) && !name.includes?('.') && !name.includes?(q)
                 ad == :mysql ? %(`#{table}`.`#{name}` #{direction}) : %("#{table}"."#{name}" #{direction})
               else
                 "#{qualified(field)} #{direction}"
               end
        spawn(order: append_string(@order, frag))
      end

      # `order(created_at: :desc, title: :asc)`
      def order(**opts : Object) : Query(T)
        ad = adapter
        tbl = Record.quote(@klass.table_name, ad)
        frags = opts.map do |field, dir|
          "#{tbl}.#{Record.quote(field, ad)} #{order_direction(dir)}"
        end
        spawn(order: @order + frags)
      end

      # Raw SQL ordering, e.g. `order_raw("RANDOM()")`.
      def order_raw(sql : String) : Query(T)
        spawn(order: append_string(@order, sql)).__saci_mark_cache_unsafe
      end

      def limit(n : Int) : Query(T)
        spawn(limit: n.to_i32)
      end

      def offset(n : Int) : Query(T)
        spawn(offset: n.to_i32)
      end

      def to_a : Array(T)
        __saci_to_a
      end

      protected def __saci_to_a(limit_override : Int32? = nil) : Array(T)
        if @none_flag
          return [] of T
        end
        if r = @records
          return r.dup
        end
        wiring = limit_override.nil? ? @__saci_wiring : nil
        if w = wiring
          if (lazy_owner = w.lazy_owner) && (lazy_assoc = w.lazy_assoc)
            Record.notify_lazy_load(lazy_owner, lazy_assoc)
          end
        end
        if !__saci_eager_loads.empty? && (@limit || @offset || limit_override) &&
           __saci_eager_has_to_many? && __saci_eager_plan(limit_override).nil?
          unlimited = spawn(limit: nil, offset: nil)
          loaded = unlimited.__saci_to_a
          off = @offset || 0
          if off > 0
            loaded = off < loaded.size ? loaded[off..] : [] of T
          end
          lim = limit_override || @limit
          loaded = loaded.first(lim) if lim
          __saci_apply_query_wiring(loaded)
          return loaded
        end
        ad = adapter
        conn = @klass.connection
        sti_column = @__saci_sti_dispatch ? sti_dispatch_column : nil
        col_types : Hash(String, String)? = nil
        if sti_column
          # Subclasses may declare columns of their own: read those too.
          merged = {} of String => String
          @klass.__saci_column_names.each { |(n, t)| merged[n] = t }
          @klass.sti_names.each do |sti_name|
            next unless entry = Record.sti_class(sti_name)
            entry.columns.call.each { |(n, t)| merged[n] ||= t }
          end
          col_types = merged
        end
        capacity = limit_override || @limit
        results = capacity && capacity > 0 ? Array(T).new(capacity) : [] of T
        eager_plan = sti_column || __saci_eager_loads.empty? ? nil : __saci_eager_plan(limit_override)
        eager_rows = nil
        if plan = eager_plan
          eager_rows = __saci_load_eager(conn, ad, plan, results, limit_override)
        else
          if sti_column.nil? && extras_select_cols.nil?
            columns = @klass.__saci_column_names
            Record.query_compat(conn, select_sql(ad, limit_override: limit_override), query_args) do |rs|
              rs.each do
                results << load_model_row(rs, ad, columns)
              end
            end
          else
            Record.query_compat(conn, select_sql(ad, col_types.try(&.keys), limit_override: limit_override), query_args) do |rs|
              layout : Array(LoadColumn)? = nil
              rs.each do
                row_layout = layout ||= build_load_columns(rs, col_types)
                results << (sti_column ? load_sti_row(rs, ad, row_layout, sti_column) : load_plan_row(rs, ad, row_layout))
              end
            end
          end
          unless __saci_eager_loads.empty?
            if extras_select_cols.nil? || __saci_select_includes_pk?
              pk = @klass.__saci_primary_key
              results.uniq! { |r| r.__saci_get_attr(pk) }
            end
          end
        end
        results.each(&.readonly!) if @readonly_flag
        lazy_mode = wiring.try(&.lazy_owner).try(&.strict_loading_mode)
        Record.apply_strict_loading(results, __saci_strict_loading_flag || lazy_mode)
        Record.notify_records_loaded(@klass, results)
        __saci_apply_query_wiring(results)
        if (plan = eager_plan) && (rows = eager_rows)
          __saci_finish_eager(plan, rows, results)
        end
        includes = if eager_plan
                     @includes
                   else
                     eager_loads = __saci_eager_loads
                     if eager_loads.empty?
                       @includes.size <= 1 ? @includes : @includes.uniq
                     elsif @includes.empty?
                       eager_loads
                     else
                       (@includes + eager_loads).uniq
                     end
                   end
        unless (includes.empty? && extras_nested_includes.empty?) || results.empty?
          preloaded = [] of Saci::Record::Base
          results.each { |r| preloaded << r }
          includes.each { |name| __saci_preload(@klass, preloaded, name) }
          # Top-level parents for nested preloads (dedupe flat + nested).
          extras_nested_includes.each_key do |parent|
            unless includes.includes?(parent) || (eager_plan && __saci_eager_loads.includes?(parent))
              __saci_preload(@klass, preloaded, parent)
            end
          end
          # Second level: collect preloaded children grouped by class.
          extras_nested_includes.each do |parent, children|
            kids = [] of Saci::Record::Base
            preloaded.each do |rec|
              cached = rec.__saci_assoc_cache[parent]?
              case cached
              when Array(Saci::Record::Base)
                cached.each { |k| kids << k }
              when Saci::Record::Base
                kids << cached
              end
            end
            next if kids.empty?
            grouped = kids.group_by(&.class)
            grouped.each do |kclass, group|
              children.each do |child|
                unless kclass.__saci_assoc_kinds.has_key?(child)
                  raise ArgumentError.new("Unknown association '#{child}' for includes on #{kclass.name}")
                end
                __saci_preload(kclass, group, child)
                if __saci_eager_loads.includes?(parent)
                  __saci_fill_missing_eager_caches(kclass, [child], group)
                end
              end
            end
          end
        end
        if eager_plan.nil? && !__saci_eager_loads.empty? && !results.empty?
          bases = Array(Saci::Record::Base).new(results.size) { |i| results[i].as(Saci::Record::Base) }
          __saci_fill_missing_eager_caches(@klass, __saci_eager_loads, bases)
        end
        results
      end

      # An association `eager_load` reads from the main query's own rows.
      private record EagerTarget,
        name : String,
        kind : Symbol,
        factory : Proc(Saci::Record::Base),
        klass : Saci::Record::Base.class,
        columns : Array(Tuple(String, String)),
        pk_index : Int32,
        foreign_key : String? = nil

      # Targets and owner pk => target pk => record, per eager association.
      private alias EagerRows = Array(Hash(String, Hash(String, Saci::Record::Base)))

      private def __saci_eager_plan(limit_override : Int32? = nil) : Array(EagerTarget)?
        return nil if extras_select_cols || !extras_group_cols.empty? || @distinct_flag
        return nil unless @klass.__saci_column_names.any? { |(n, _)| n == @klass.__saci_primary_key }
        tables = Set{@klass.table_name}
        has_many = false
        plan = [] of EagerTarget
        __saci_eager_loads.each do |name|
          meta = @klass.__saci_assoc_meta(name)
          return nil unless meta && meta.through.nil? && {:belongs_to, :has_one, :has_many}.includes?(meta.kind)
          return nil unless factory = meta.factory
          klass = factory.call.class
          return nil if klass.__saci_sti? || klass.__saci_has_default_scope?
          return nil unless tables.add?(klass.table_name)
          columns = klass.__saci_column_names
          return nil unless pk_index = columns.index { |(n, _)| n == klass.__saci_primary_key }
          has_many ||= meta.kind == :has_many
          plan << EagerTarget.new(name, meta.kind, factory, klass, columns, pk_index, meta.foreign_key)
        end
        return nil if has_many && (limit_override || @limit || @offset)
        plan
      end

      private def __saci_load_eager(conn, ad : Adapter, plan : Array(EagerTarget), results : Array(T), limit_override : Int32? = nil) : EagerRows
        extra = [] of String
        plan.each_with_index do |target, ti|
          table = Record.quote(target.klass.table_name, ad)
          target.columns.each_with_index do |(name, _), ci|
            extra << "#{table}.#{Record.quote(name, ad)} AS #{Record.quote("__saci_e#{ti}_#{ci}", ad)}"
          end
        end
        base_columns = @klass.__saci_column_names
        pk_index = base_columns.index! { |(n, _)| n == @klass.__saci_primary_key }
        owners = {} of String => T
        rows = EagerRows.new(plan.size) { {} of String => Hash(String, Saci::Record::Base) }
        shared = Array(Hash(String, Saci::Record::Base)).new(plan.size) { {} of String => Saci::Record::Base }
        Record.query_compat(conn, select_sql(ad, extra_columns: extra, limit_override: limit_override), query_args) do |rs|
          rs.each do
            load_eager_row(rs, ad, base_columns, pk_index, plan, owners, rows, shared, results)
          end
        end
        rows
      end

      private def load_eager_row(rs : DB::ResultSet, ad : Adapter, base_columns : Array(Tuple(String, String)), pk_index : Int32,
                                 plan : Array(EagerTarget), owners : Hash(String, T), rows : EagerRows,
                                 shared : Array(Hash(String, Saci::Record::Base)), results : Array(T)) : Nil
        values = base_columns.map { |(_, t)| Record.read_typed(rs, t, ad) }
        key = values[pk_index].to_s
        unless owners.has_key?(key)
          owner = @klass.new
          owner.__saci_begin_load!
          base_columns.each_with_index { |(n, _), i| owner.__saci_set_attr(n, values[i]) }
          owner.__saci_decrypt_loaded!
          owner.__saci_mark_persisted!
          owners[key] = owner
          results << owner
        end
        plan.each_with_index do |target, ti|
          tvalues = target.columns.map { |(_, t)| Record.read_typed(rs, t, ad) }
          tpk = tvalues[target.pk_index]
          next if tpk.nil?
          tkey = tpk.to_s
          child = shared[ti][tkey]? || begin
            built = target.factory.call
            built.__saci_begin_load!
            target.columns.each_with_index { |(n, _), i| built.__saci_set_attr(n, tvalues[i]) }
            built.__saci_decrypt_loaded!
            built.__saci_mark_persisted!
            shared[ti][tkey] = built
          end
          (rows[ti][key] ||= {} of String => Saci::Record::Base)[tkey] ||= child
        end
      end

      private def __saci_finish_eager(plan : Array(EagerTarget), rows : EagerRows, results : Array(T)) : Nil
        owners = results.map(&.as(Saci::Record::Base))
        pk = @klass.__saci_primary_key
        plan.each_with_index do |target, ti|
          loaded = [] of Saci::Record::Base
          results.each do |owner|
            found = rows[ti][owner.__saci_get_attr(pk).to_s]?
            if target.kind == :has_many
              list = found ? found.values : [] of Saci::Record::Base
              loaded.concat(list)
              owner.__saci_set_assoc(target.name, list)
            else
              one = found.try(&.values.first?)
              loaded << one if one
              if one
                owner.__saci_set_assoc(target.name, one)
              elsif target.kind == :belongs_to
                fk_val = target.foreign_key ? owner.__saci_get_attr(target.foreign_key.not_nil!) : nil
                owner.__saci_set_assoc_nil(target.name, fk_val)
              else
                owner.__saci_set_assoc(target.name, nil)
              end
            end
          end
          Record.notify_records_loaded(target.klass, loaded.uniq(&.object_id))
          Record.set_inverse_after_preload(@klass, owners, target.name)
          Record.cascade_strict_loading(owners, target.name)
          Record.notify_preloaded(@klass, owners, target.name)
        end
      end

      private def __saci_apply_query_wiring(results : Array(T)) : Nil
        return unless w = @__saci_wiring
        if (owner = w.inverse_owner) && (owner_fk = w.inverse_fk)
          results.each { |r| Record.set_inverse(r, owner, owner_fk) }
        end
        if (through_rows = w.through_rows) && (through_fk = w.through_fk)
          if w.through_source_on_join
            by_pk = {} of Value => Saci::Record::Base
            through_rows.each do |jr|
              pk = jr.__saci_get_attr(jr.class.__saci_primary_key)
              by_pk[pk] = jr unless pk.nil?
            end
            results.each do |r|
              rec = r.as(Saci::Record::Base)
              val = rec.__saci_get_attr(through_fk)
              next if val.nil?
              if jr = by_pk[val]?
                Record.set_inverse(rec, jr, through_fk)
              end
            end
          else
            by_pk = {} of Value => Saci::Record::Base
            results.each do |r|
              rec = r.as(Saci::Record::Base)
              pk = rec.__saci_get_attr(rec.class.__saci_primary_key)
              by_pk[pk] = rec unless pk.nil?
            end
            through_rows.each do |jr|
              val = jr.__saci_get_attr(through_fk)
              next if val.nil?
              if hit = by_pk[val]?
                Record.set_inverse(jr, hit, through_fk)
              end
            end
          end
        end
      end

      private def __saci_select_includes_pk? : Bool
        cols = extras_select_cols
        return true if cols.nil?
        pk = @klass.__saci_primary_key
        ad = adapter
        qual = qualified(pk)
        quoted = Record.quote(pk, ad)
        cols.any? { |c| c == qual || c == quoted || c == pk }
      end

      private def __saci_eager_has_to_many? : Bool
        __saci_eager_loads.any? do |name|
          meta = @klass.__saci_assoc_meta(name)
          meta && (meta.kind == :has_many || meta.kind == :through || meta.kind == :habtm)
        end
      end

      private def __saci_fill_missing_eager_caches(klass : Saci::Record::Base.class, names : Array(String), records : Array(Saci::Record::Base)) : Nil
        names.each do |name|
          meta = klass.__saci_assoc_meta(name)
          next unless meta
          kind = meta.kind
          records.each do |rec|
            next if rec.__saci_assoc_cache.has_key?(name)
            case kind
            when :belongs_to
              fk = meta.foreign_key
              value = fk ? rec.__saci_get_attr(fk) : nil
              rec.__saci_set_assoc_nil(name, value)
            when :belongs_to_polymorphic
              id_col = meta.foreign_key.not_nil!
              id_value = rec.__saci_get_attr(id_col)
              type_value = rec.__saci_get_attr("#{name}_type")
              identity = (id_value.nil? || type_value.nil?) ? nil : "#{type_value}\u0000#{id_value}"
              rec.__saci_set_assoc_nil(name, identity)
            when :has_one, :has_one_through
              rec.__saci_set_assoc(name, nil)
            when :has_many, :through, :habtm
              rec.__saci_set_assoc(name, [] of Saci::Record::Base)
            end
          end
        end
      end

      private def __saci_preload(klass : Saci::Record::Base.class, records : Array(Saci::Record::Base), name : String) : Nil
        klass.__saci_preload_assoc(records, name)
        Record.set_inverse_after_preload(klass, records, name)
        Record.cascade_strict_loading(records, name)
        Record.notify_preloaded(klass, records, name)
      end

      private struct LoadColumn
        getter name : String
        getter type : String?
        getter extra : Bool

        def initialize(@name : String, @type : String?, @extra : Bool)
        end
      end

      # Computed once per result set: per-row metadata (column names and
      # duplicate tracking) would allocate strings/hashes for every row.
      private def build_load_columns(rs : DB::ResultSet, col_types : Hash(String, String)?) : Array(LoadColumn)
        total = rs.column_count
        plan = Array(LoadColumn).new(total)
        i = 0
        while i < total
          name = rs.column_name(i)
          t = col_types ? col_types[name]? : @klass.__saci_column_type(name)
          if t
            duplicate = false
            j = 0
            while j < i
              prev = plan[j]
              if prev.type && prev.name == name
                duplicate = true
                break
              end
              j += 1
            end
            plan << (duplicate ? LoadColumn.new(name, nil, false) : LoadColumn.new(name, t, false))
          else
            plan << LoadColumn.new(name, nil, true)
          end
          i += 1
        end
        plan
      end

      # Default `SELECT` reads the model's columns in declared order, so no
      # per-result-set name metadata is needed.
      private def load_model_row(rs : DB::ResultSet, ad : Adapter, columns : Array(Tuple(String, String))) : T
        obj = @klass.new
        obj.__saci_begin_load!
        columns.each do |(name, t)|
          obj.__saci_set_attr(name, Record.read_typed(rs, t, ad))
        end
        obj.__saci_decrypt_loaded!
        obj.__saci_mark_persisted!
        obj
      end

      # Loads one result row by column name (plain method, not a closure:
      # iterating `column_count` inside a query block ICEs this compiler,
      # so row iteration lives here where `rs` is an ordinary parameter).
      # Unknown columns become extras (`read_attribute`); repeated names
      # keep the first value (later ones are still consumed).
      private def load_plan_row(rs : DB::ResultSet, ad : Adapter, plan : Array(LoadColumn)) : T
        obj = @klass.new
        obj.__saci_begin_load!
        i = 0
        total = plan.size
        while i < total
          col = plan[i]
          if t = col.type
            obj.__saci_set_attr(col.name, Record.read_typed(rs, t, ad))
          else
            v = Record.read_generic(rs)
            obj.__saci_push_extra(col.name, v) if col.extra
          end
          i += 1
        end
        obj.__saci_decrypt_loaded!
        obj.__saci_mark_persisted!
        obj
      end

      # The inheritance column when rows may belong to STI subclasses of
      # `T` (it is an STI model and has loaded subclasses), else nil.
      private def sti_dispatch_column : String?
        return nil unless @klass.__saci_sti?
        return nil unless col = @klass.__saci_inheritance_column
        @klass.sti_names.size > 1 ? col : nil
      end

      # Like `load_plan_row`, but instantiates the class named by the
      # row's inheritance column, so the row has to be read first.
      private def load_sti_row(rs : DB::ResultSet, ad : Adapter, plan : Array(LoadColumn), sti_column : String) : T
        values = [] of Tuple(String, Value)
        extras = [] of Tuple(String, Value)
        i = 0
        total = plan.size
        while i < total
          col = plan[i]
          if t = col.type
            values << {col.name, Record.read_typed(rs, t, ad)}
          else
            v = Record.read_generic(rs)
            extras << {col.name, v} if col.extra
          end
          i += 1
        end
        type_value = nil
        values.each { |(n, v)| type_value = v if n == sti_column }
        obj = sti_instance(type_value.try(&.to_s))
        obj.__saci_begin_load!
        values.each do |(n, v)|
          obj.__saci_push_extra(n, v) unless obj.__saci_set_attr(n, v)
        end
        extras.each { |(n, v)| obj.__saci_push_extra(n, v) }
        obj.__saci_decrypt_loaded!
        obj.__saci_mark_persisted!
        obj
      end

      private def sti_instance(type_name : String?) : T
        return @klass.new if type_name.nil? || type_name.empty? || type_name == @klass.sti_name
        entry = Record.sti_class(type_name) ||
                raise SubclassNotFound.new("The single-table inheritance type '#{type_name}' in #{@klass.table_name} is not a loaded subclass of #{@klass.name}")
        entry.factory.call.as?(T) ||
          raise SubclassNotFound.new("Invalid single-table inheritance type: #{type_name} is not a subclass of #{@klass.name}")
      end

      def each(& : T ->) : Nil
        to_a.each { |r| yield r }
      end

      # `find_each(batch_size: 1000, start: nil)` — yields records one at a
      # time in primary-key order (keyset batching when the relation has no
      # explicit `order`; offset batching when it does, preserving custom
      # order). Custom primary keys are honored.
      def find_each(batch_size : Int32 = 1000, start : Value? = nil, & : T ->) : Nil
        find_in_batches(batch_size: batch_size, start: start) { |batch| batch.each { |r| yield r } }
      end

      # `find_in_batches(batch_size: 1000, start: nil)` — yields arrays of
      # records. See `in_batches` for the underlying relation batching.
      def find_in_batches(batch_size : Int32 = 1000, start : Value? = nil, finish : Value? = nil, & : Array(T) ->) : Nil
        in_batches(batch_size: batch_size, start: start, finish: finish).each do |batch|
          yield batch.to_a
        end
      end

      # `in_batches(batch_size: 1000)` — returns a `BatchEnumerator` that
      # yields relations scoped to each batch (Rails-compatible shape).
      def in_batches(batch_size : Int32 = 1000, start : Value? = nil, finish : Value? = nil) : BatchEnumerator(T)
        raise ArgumentError.new("batch_size must be positive (got #{batch_size})") if batch_size <= 0
        BatchEnumerator(T).new(self, @klass.__saci_primary_key, adapter, !@order.empty?, batch_size, start, finish)
      end

      def first : T?
        if r = @records
          return r.first?
        end
        return nil if @none_flag
        __saci_notify_lazy_load
        __saci_to_a(1).first?
      end

      def first! : T
        first || raise RecordNotFound.new("Couldn't find #{@klass.name}")
      end

      # `take` / `take(3)` — first record / first N records.
      def take : T?
        first
      end

      def take(n : Int32) : Array(T)
        return [] of T if @none_flag
        if r = @records
          return r.first(n)
        end
        __saci_notify_lazy_load
        limit(n).to_a
      end

      def take(n : Int) : Array(T)
        take(n.to_i32)
      end

      # `last` / `last(3)` — last record(s). Without an explicit order this
      # orders by primary key descending (Rails behavior); with an order it
      # applies `LIMIT/OFFSET` to the ordered scope (or slices the loaded
      # records when a limit/offset is already present).
      def last : T?
        if r = @records
          return r.last?
        end
        return nil if @none_flag
        __saci_notify_lazy_load
        if @limit || @offset
          to_a.last?
        elsif @order.empty?
          order(@klass.__saci_primary_key, :desc).limit(1).first?
        else
          c = count
          c == 0 ? nil : offset(c - 1).limit(1).first?
        end
      end

      def last(n : Int32) : Array(T)
        return [] of T if @none_flag
        if r = @records
          return r.last(n)
        end
        return to_a.last(n) if @limit || @offset
        __saci_notify_lazy_load
        return [] of T if n <= 0
        if @order.empty?
          order(@klass.__saci_primary_key, :desc).limit(n).to_a.reverse
        else
          c = count
          return [] of T if c == 0
          offset(Math.max(0_i64, c - n).to_i32).limit(n).to_a
        end
      end

      def last(n : Int) : Array(T)
        last(n.to_i32)
      end

      # Zero-based ordinal lookup (`find_nth(0)` is `first`).
      def find_nth(index : Int32) : T?
        return nil if index < 0 || @none_flag
        return @records.try(&.[index]?) if @records
        __saci_notify_lazy_load
        offset(index).limit(1).first?
      end

      def find_nth(index : Int) : T?
        find_nth(index.to_i32)
      end

      def find_nth!(index : Int32) : T
        find_nth(index) || raise RecordNotFound.new("Couldn't find #{@klass.name} at index #{index}")
      end

      def second : T?
        find_nth(1)
      end

      def third : T?
        find_nth(2)
      end

      def fourth : T?
        find_nth(3)
      end

      def fifth : T?
        find_nth(4)
      end

      def forty_two : T?
        find_nth(41)
      end

      def second_to_last : T?
        nth_from_end(1)
      end

      def third_to_last : T?
        nth_from_end(2)
      end

      # `nth_from_end(0)` is `last`.
      def nth_from_end(index : Int32) : T?
        return nil if index < 0 || @none_flag
        if r = @records
          return r.size > index ? r[r.size - 1 - index] : nil
        end
        if @limit || @offset
          recs = to_a
          return recs.size > index ? recs[recs.size - 1 - index] : nil
        end
        __saci_notify_lazy_load
        if @order.empty?
          order(@klass.__saci_primary_key, :desc).offset(index).limit(1).first?
        else
          c = count
          c > index ? offset(c - 1 - index).limit(1).first? : nil
        end
      end

      # `ids` — primary keys without instantiating records.
      def ids : Array(Value)
        return [] of Value if @none_flag
        pluck(@klass.__saci_primary_key)
      end

      def any? : Bool
        !empty?
      end

      # Loaded records first, then the owner's `counter_cache` column (for
      # an association with one), then `COUNT(*)`.
      def size : Int64
        return 0_i64 if @none_flag
        if r = @records
          return r.size.to_i64
        end
        if cached = __saci_cached_count
          return cached
        end
        __saci_notify_lazy_count
        count
      end

      # Like `size`, but falls back to `exists?` instead of `COUNT(*)`.
      def empty? : Bool
        return true if @none_flag
        if r = @records
          return r.empty?
        end
        if cached = __saci_cached_count
          return cached == 0
        end
        __saci_notify_lazy_count
        !exists?
      end

      private def __saci_notify_lazy_load : Nil
        if w = @__saci_wiring
          if (owner = w.lazy_owner) && (assoc = w.lazy_assoc)
            Record.notify_lazy_load(owner, assoc)
          end
        end
      end

      private def __saci_notify_lazy_count : Nil
        if w = @__saci_wiring
          if (owner = w.lazy_owner) && (assoc = w.lazy_assoc)
            Record.notify_lazy_count(owner, assoc)
          end
        end
      end

      # The owner's counter cache for this association, when the inverse
      # `belongs_to` declares `counter_cache:` and the owner has the column.
      def __saci_cached_count : Int64?
        return nil unless w = @__saci_wiring
        return nil unless (owner = w.owner) && (fk = w.owner_fk)
        return nil unless col = __saci_counter_cache_column(owner, fk)
        case value = owner.__saci_get_attr(col)
        when Int64 then value
        when Int32 then value.to_i64
        end
      end

      private def __saci_counter_cache_column(owner : Saci::Record::Base, fk : String) : String?
        return nil unless inverse = Record.inverse_name(@klass, owner.class.table_name, fk)
        return nil unless col = @klass.__saci_counter_cache_column(inverse)
        owner.class.__saci_column_names.any? { |(name, _)| name == col } ? col : nil
      end

      def many? : Bool
        if @none_flag
          return false
        end
        if r = @records
          return r.size > 1
        end
        __saci_notify_lazy_count
        __saci_fetch_truthy(2) > 1
      end

      def none? : Bool
        !any?
      end

      def one? : Bool
        if @none_flag
          return false
        end
        if r = @records
          return r.size == 1
        end
        __saci_fetch_truthy(2) == 1
      end

      # `pick(:title)` → first row's value; `pick(:id, :title)` → array of
      # values (nil when the scope is empty). Honors ORDER/LIMIT(1)/OFFSET.
      def pick(col : String | Symbol) : Value?
        row = pick_row([col] of String | Symbol)
        row.try(&.[0]?)
      end

      def pick(*cols : String | Symbol) : Array(Value)?
        return nil if cols.empty?
        pick_row(cols.to_a)
      end

      private def pick_row(cols : Array(String | Symbol)) : Array(Value)?
        return nil if @none_flag
        ad = adapter
        sel = cols.map { |c| qualified(c) }.join(", ")
        limit_part = @offset ? " LIMIT 1 OFFSET #{@offset}" : " LIMIT 1"
        sql = "#{annotation_sql}SELECT #{sel} FROM #{from_sql(ad)}#{joins_sql}#{where_sql}#{having_sql}#{order_sql}#{limit_part}#{lock_sql(ad)}"
        row : Array(Value)? = nil
        Record.query_compat(@klass.connection, sql, query_args) do |rs|
          rs.each do
            row = read_generic_row(rs)
            break
          end
        end
        row
      end

      # `sole` — exactly one record or raise (`RecordNotFound` for zero,
      # `SoleRecordExceeded` for more than one).
      def sole : T
        recs = @records || limit(2).to_a
        if recs.empty?
          raise RecordNotFound.new("Couldn't find #{@klass.name} (expected exactly one)")
        elsif recs.size > 1
          raise SoleRecordExceeded.new("Found more than one #{@klass.name} (expected exactly one)")
        end
        recs.first
      end

      def find_sole_by(**conds : Object) : T
        where(**conds).sole
      end

      # `User.active.find_by(email: x)` — first matching record within this
      # scope, or nil.
      def find_by(**conds : Object) : T?
        where(**conds).first
      end

      def find_by(conds : NamedTuple) : T?
        find_by(**conds)
      end

      # Like `find_by`, but raises `RecordNotFound` when nothing matches.
      def find_by!(**conds : Object) : T
        where(**conds).first || raise RecordNotFound.new("Couldn't find #{@klass.name}")
      end

      def find_by!(conds : NamedTuple) : T
        find_by!(**conds)
      end

      def find_sole_by(conds : NamedTuple) : T
        find_sole_by(**conds)
      end

      # `find_or_create_by(email: "x")` — find first, otherwise create.
      # Not race-safe (no unique-index rescue); use `create_or_find_by` for
      # the insert-first pattern.
      def find_or_create_by(**attrs : Object) : T
        where(**attrs).first || @klass.create(**attrs)
      end

      def find_or_create_by(attrs : NamedTuple) : T
        where(**attrs).first || @klass.create(**attrs)
      end

      def find_or_initialize_by(**attrs : Object) : T
        where(**attrs).first || @klass.new(**attrs)
      end

      def find_or_initialize_by(attrs : NamedTuple) : T
        where(**attrs).first || @klass.new(**attrs)
      end

      # `create_or_find_by(email: "x")` — inserts first and, on a unique
      # violation, returns the existing row. Validation errors propagate.
      def create_or_find_by(**attrs : Object) : T
        begin
          @klass.create!(**attrs)
        rescue ex : Exception
          raise ex unless unique_violation?(ex)
          where(**attrs).first || raise ex
        end
      end

      def create_or_find_by(attrs : NamedTuple) : T
        begin
          @klass.create!(**attrs)
        rescue ex : Exception
          raise ex unless unique_violation?(ex)
          where(**attrs).first || raise ex
        end
      end

      private def unique_violation?(ex : Exception) : Bool
        msg = ex.message.try(&.downcase) || ""
        msg.includes?("unique constraint") || msg.includes?("duplicate key") ||
          msg.includes?("duplicate entry") || msg.includes?("unique failed") ||
          msg.includes?("23505") || msg.includes?("constraint failed: unique")
      end

      def count : Int64
        if @none_flag
          return 0_i64
        end
        if r = @records
          return r.size.to_i64
        end
        conn = @klass.connection
        Record.scalar_compat(conn, count_sql(adapter), query_args).as(Int64)
      end

      # `User.active.exists?(email: x)` — `where(**conds).exists?`.
      def exists?(**conds : Object) : Bool
        return exists? if conds.empty?
        where(**conds).exists?
      end

      def exists? : Bool
        if r = @records
          return !r.empty?
        end
        return false if @none_flag
        __saci_fetch_truthy(1, distinct_projection: false) > 0
      end

      # Scalar aggregates (WHERE + JOINs apply; `ORDER`/`LIMIT` do not).
      def sum(col : String | Symbol) : Float64
        v = scalar_aggregate("SUM", col.to_s)
        v.is_a?(Number) ? v.to_f64 : 0.0
      end

      def average(col : String | Symbol) : Float64?
        v = scalar_aggregate("AVG", col.to_s)
        v.is_a?(Number) ? v.to_f64 : nil
      end

      def avg(col : String | Symbol) : Float64?
        average(col)
      end

      def minimum(col : String | Symbol) : Value
        scalar_aggregate("MIN", col.to_s)
      end

      def maximum(col : String | Symbol) : Value
        scalar_aggregate("MAX", col.to_s)
      end

      def update_all(attrs : NamedTuple) : Int64
        return 0_i64 if @none_flag
        ad = adapter
        sets = [] of String
        vals = [] of Value
        tenant_col = @klass.__saci_tenant_column
        attrs.each do |k, v|
          if k.to_s == tenant_col && !Saci::Tenant.unscoped?
            raise Saci::Tenant::TenantImmutable.new("update_all cannot change #{@klass.name}##{tenant_col} (use Saci::Tenant.without_tenant to move rows between tenants)")
          end
          sets << "#{Record.quote(k, ad)} = ?"
          vals << Record.to_db(v, ad)
        end
        return 0_i64 if sets.empty?
        res = Record.exec_compat(@klass.connection, "#{update_sql(ad, sets.join(", "))}", vals + @params)
        res.rows_affected
      end

      # Keyword form (`where(...).update_all(published: true)`).
      def update_all(**attrs : Object) : Int64
        update_all(attrs)
      end

      def delete_all : Int64
        return 0_i64 if @none_flag
        res = Record.exec_compat(@klass.connection, delete_sql(adapter), @params)
        res.rows_affected
      end

      # `touch_all` / `touch_all(:viewed_at)` — bumps `updated_at` (plus any
      # given timestamp columns) on every row in scope, skipping validations
      # and callbacks. `time:` overrides the timestamp (default `Time.utc`).
      # Returns the number of rows touched.
      def touch_all(*names, time : Time? = nil) : Int64
        return 0_i64 if @none_flag
        ad = adapter
        cols = [] of String
        names.each { |x| cols << x.to_s }
        cols.each do |c|
          unless @klass.__saci_column_names.any? { |(n, _)| n == c }
            raise UnknownAttributeError.new("unknown attribute '#{c}' for #{@klass.name}")
          end
        end
        stamp = time || Time.utc
        sets = [] of String
        vals = [] of Value
        if @klass.__saci_timestamps?
          sets << "#{Record.quote("updated_at", ad)} = ?"
          vals << Record.to_db(stamp, ad)
        end
        cols.each do |c|
          next if c == "updated_at" && @klass.__saci_timestamps?
          sets << "#{Record.quote(c, ad)} = ?"
          vals << Record.to_db(stamp, ad)
        end
        return 0_i64 if sets.empty?
        res = Record.exec_compat(@klass.connection, "#{update_sql(ad, sets.join(", "))}", vals + @params)
        res.rows_affected
      end

      def pluck(col : String | Symbol) : Array(Value)
        return [] of Value if @none_flag
        ad = adapter
        col_type = @klass.__saci_column_names.find { |(n, _)| n == col.to_s }.try(&.[1]) || "String"
        d = @distinct_flag ? "DISTINCT " : ""
        values = [] of Value
        sql = "#{annotation_sql}SELECT #{d}#{qualified(col)} FROM #{from_sql(ad)}#{joins_sql}#{where_sql}#{group_sql}#{having_sql}#{order_sql}#{limit_sql(ad)}"
        Record.query_compat(@klass.connection, sql, query_args) do |rs|
          rs.each do
            values << Record.read_typed(rs, col_type, ad)
          end
        end
        if @klass.__saci_encrypts? && @klass.__saci_encrypted_columns.any? { |(n, _, _)| n == col.to_s }
          values = values.map { |v| Encryption.decode(v) }
        end
        values
      end

      # Attaches preloaded records to this (already scoped) query. Terminal
      # reads use them; further chaining re-queries. Used by `has_many`
      # getters when the association was eager-loaded.
      def __saci_with_records(records : Array(T)) : Query(T)
        @records = records
        self
      end

      # Wires this scope to its owner association (called by has_many
      # getters). Used by `build`/`create` and autosave registration.
      def __saci_with_owner(owner : Saci::Record::Base, fk : String, assoc : String) : Query(T)
        w = wiring
        w.owner = owner
        w.owner_fk = fk
        w.owner_assoc = assoc
        w.inverse_owner = owner
        w.inverse_fk = fk
        self
      end

      # Materializing this query is a lazy load of `owner.assoc`.
      def __saci_lazy_association(owner : Saci::Record::Base, assoc : String) : Query(T)
        w = wiring
        w.lazy_owner = owner
        w.lazy_assoc = assoc
        self
      end

      # Loaded records get their inverse `belongs_to` set to `owner`.
      def __saci_with_inverse(owner : Saci::Record::Base, fk : String) : Query(T)
        w = wiring
        w.inverse_owner = owner
        w.inverse_fk = fk
        self
      end

      # Through association wiring: maps loaded targets back to their loaded
      # join rows (and join rows back to their targets) so inverse
      # `belongs_to` associations reuse them without extra queries.
      def __saci_with_through_inverse(rows : Array(Saci::Record::Base), fk : String?, source_on_join : Bool) : Query(T)
        w = wiring
        w.through_rows = rows
        w.through_fk = fk
        w.through_source_on_join = source_on_join
        self
      end

      def __saci_with_habtm(owner : Saci::Record::Base, table : String, fk : String, afk : String) : Query(T)
        w = wiring
        w.habtm_owner = owner
        w.habtm_table = table
        w.habtm_fk = fk
        w.habtm_afk = afk
        self
      end

      # `article.tags << tag` — inserts one join row (idempotent) when this
      # query came from a `has_and_belongs_to_many` getter.
      def <<(record : T) : T
        owner = @__saci_wiring.try(&.habtm_owner)
        table = @__saci_wiring.try(&.habtm_table)
        fk = @__saci_wiring.try(&.habtm_fk)
        afk = @__saci_wiring.try(&.habtm_afk)
        if owner.nil? || table.nil? || fk.nil? || afk.nil?
          raise ArgumentError.new("<< is only available on has_and_belongs_to_many associations")
        end
        owner_pk = owner.__saci_get_attr(owner.class.__saci_primary_key)
        target_pk = record.__saci_get_attr(@klass.__saci_primary_key)
        raise RecordNotSaved.new("Cannot add to a HABTM association on an unsaved owner") if owner_pk.nil?
        raise RecordNotSaved.new("Cannot add an unsaved #{@klass} to a HABTM association") if target_pk.nil?
        ad = adapter
        tbl = Record.quote(table, ad)
        fkq = Record.quote(fk, ad)
        afkq = Record.quote(afk, ad)
        count = Record.scalar_compat(@klass.connection,
          "SELECT COUNT(*) FROM " + tbl + " WHERE " + fkq + " = ? AND " + afkq + " = ?",
          [Record.to_db(owner_pk, ad), Record.to_db(target_pk, ad)] of Value)
        unless count.as(Int64) > 0
          Record.exec_compat(@klass.connection,
            "INSERT INTO " + tbl + " (" + fkq + ", " + afkq + ") VALUES (?, ?)",
            [Record.to_db(owner_pk, ad), Record.to_db(target_pk, ad)] of Value)
        end
        record
      end

      # `article.tags.delete(tag)` — removes the join row for `tag`.
      def delete(record : T) : T
        owner = @__saci_wiring.try(&.habtm_owner)
        table = @__saci_wiring.try(&.habtm_table)
        fk = @__saci_wiring.try(&.habtm_fk)
        afk = @__saci_wiring.try(&.habtm_afk)
        if owner.nil? || table.nil? || fk.nil? || afk.nil?
          raise ArgumentError.new("delete is only available on has_and_belongs_to_many associations")
        end
        owner_pk = owner.__saci_get_attr(owner.class.__saci_primary_key)
        target_pk = record.__saci_get_attr(@klass.__saci_primary_key)
        if !owner_pk.nil? && !target_pk.nil?
          ad = adapter
          Record.exec_compat(@klass.connection,
            "DELETE FROM " + Record.quote(table, ad) +
            " WHERE " + Record.quote(fk, ad) + " = ?" +
            " AND " + Record.quote(afk, ad) + " = ?",
            [Record.to_db(owner_pk, ad), Record.to_db(target_pk, ad)] of Value)
        end
        record
      end

      # `author.posts.build(title: "x")` — new child with the owner's
      # foreign key applied when the owner is persisted. With
      # `autosave: true` the child is registered and saved with the owner.
      def build : T
        obj = @klass.new
        __saci_apply_owner(obj)
        obj
      end

      def build(attrs : NamedTuple) : T
        obj = @klass.new(attrs)
        __saci_apply_owner(obj)
        obj
      end

      def build(**attrs : Object) : T
        obj = @klass.new(attrs)
        __saci_apply_owner(obj)
        obj
      end

      # `author.posts.create(title: "x")` — builds and persists immediately.
      # Requires a persisted owner (the child needs its foreign key).
      def create(attrs : NamedTuple) : T
        obj = build(attrs)
        obj.save!
        __saci_bump_cached_count
        obj
      end

      private def __saci_bump_cached_count : Nil
        return unless w = @__saci_wiring
        return unless (owner = w.owner) && (fk = w.owner_fk)
        return unless col = __saci_counter_cache_column(owner, fk)
        current = owner.__saci_get_attr(col)
        return unless current.is_a?(Int64) || current.is_a?(Int32)
        owner.__saci_set_attr(col, current.to_i64 + 1)
        owner.__saci_mark_attribute_clean(col)
      end

      def create(**attrs : Object) : T
        create(attrs)
      end

      private def __saci_apply_owner(obj : T) : Nil
        if w = @__saci_wiring
          if owner = w.owner
            pk = owner.__saci_get_attr(owner.class.__saci_primary_key)
            if (fk = w.owner_fk) && !pk.nil?
              obj.__saci_set_attr(fk, pk)
            end
            if assoc = w.owner_assoc
              owner.__saci_autosave_register(assoc, obj.as(Saci::Record::Base))
            end
          end
        end
      end

      # Rendered SELECT (without executing it). `ad` defaults to the model's
      # adapter; passing another adapter is how the suite pins
      # PostgreSQL/MySQL SQL strings without a live server (G21).
      def to_sql(ad : Adapter = adapter) : String
        select_sql(ad)
      end

      # :nodoc:
      def __saci_count_sql(ad : Adapter = adapter) : String
        count_sql(ad)
      end

      # :nodoc:
      def __saci_query_args : Array(Value)
        query_args
      end

      # :nodoc:
      def __saci_clear_sql_cache : Nil
        @klass.clear_sql_cache
      end

      # Group columns for `GroupedQuery` (empty on plain queries).
      def __saci_group_cols : Array(String)
        extras_group_cols.dup
      end

      # Runs `SELECT <groups>, <expr> ... GROUP BY <groups>`, one generic
      # row per group (`[key..., value]`). A single plain-column group key
      # is read with its column type (so `Bool`/`Time` keys match model
      # values); anything else stays a raw value.
      def __saci_grouped_rows(expr : String) : Array(Array(Value))
        ad = adapter
        groups = extras_group_cols.join(", ")
        key_type : String? = nil
        if extras_group_cols.size == 1
          frag = extras_group_cols.first
          @klass.__saci_column_names.each do |(n, t)|
            if Record.quote(n, ad) == frag || "#{Record.quote(@klass.table_name, ad)}.#{Record.quote(n, ad)}" == frag
              key_type = t
              break
            end
          end
        end
        sql = "#{annotation_sql}SELECT #{groups}, #{expr} FROM #{from_sql(ad)}#{joins_sql}#{where_sql} GROUP BY #{groups}#{having_sql}"
        rows = [] of Array(Value)
        Record.query_compat(@klass.connection, sql, query_args) do |rs|
          rs.each do
            rows << read_grouped_row(rs, ad, key_type)
          end
        end
        rows
      end

      # Reads one grouped row (plain method — see `load_indexed_row`).
      private def read_grouped_row(rs : DB::ResultSet, ad : Adapter, key_type : String?) : Array(Value)
        row = [] of Value
        i = 0
        total = rs.column_count
        coerce = !key_type.nil? && extras_group_cols.size == 1
        while i < total
          if i == 0 && coerce
            row << Record.read_typed(rs, key_type.as(String), ad)
          else
            row << Record.read_generic(rs)
          end
          i += 1
        end
        row
      end

      # Grouped aggregate with a model column (`GroupedQuery` entry point).
      def __saci_grouped_aggregate(func : String, col : String) : Array(Array(Value))
        __saci_grouped_rows("#{func}(#{qualified(col)})")
      end

      private def scalar_aggregate(func : String, col : String) : Value
        ad = adapter
        result : Value = nil
        sql = "#{annotation_sql}SELECT #{func}(#{qualified(col)}) FROM #{from_sql(ad)}#{joins_sql}#{where_sql}#{having_sql}"
        Record.query_compat(@klass.connection, sql, query_args) do |rs|
          rs.each { result = Record.read_generic(rs) }
        end
        result
      end

      # `explain` / `explain(analyze: true)` — runs the relation's SELECT
      # through the adapter's plan command and returns a readable string
      # (SQL plus one plan row per line). SQLite uses `EXPLAIN QUERY PLAN`
      # (it has no ANALYZE variant); PostgreSQL uses `EXPLAIN` /
      # `EXPLAIN (ANALYZE, BUFFERS)`; MySQL uses `EXPLAIN` /
      # `EXPLAIN ANALYZE`.
      def explain(analyze : Bool = false) : String
        if @none_flag
          return "Saci::Record::Query#none — no SQL executed"
        end
        ad = adapter
        sql = select_sql(ad)
        prefix = case ad
                 when :sqlite   then "EXPLAIN QUERY PLAN "
                 when :postgres then analyze ? "EXPLAIN (ANALYZE, BUFFERS) " : "EXPLAIN "
                 when :mysql    then analyze ? "EXPLAIN ANALYZE " : "EXPLAIN "
                 else                "EXPLAIN "
                 end
        String.build do |io|
          io << prefix << sql << '\n'
          Record.query_compat(@klass.connection, prefix + sql, query_args) do |rs|
            write_explain_rows(io, rs)
          end
        end
      end

      # Writes column headers + rows for `explain` (plain method: iterating
      # column metadata inside a query block ICEs this compiler).
      private def write_explain_rows(io : IO, rs : DB::ResultSet) : Nil
        total = rs.column_count
        headers = [] of String
        i = 0
        while i < total
          headers << rs.column_name(i)
          i += 1
        end
        io << headers.join(" | ") << '\n'
        rs.each do
          vals = [] of String
          j = 0
          while j < total
            v = Record.read_generic(rs)
            vals << (v.nil? ? "NULL" : v.to_s)
            j += 1
          end
          io << vals.join(" | ") << '\n'
        end
      end

      # Reads one row of arbitrary columns (`pick`).
      private def read_generic_row(rs : DB::ResultSet) : Array(Value)
        vals = [] of Value
        i = 0
        total = rs.column_count
        while i < total
          vals << Record.read_generic(rs)
          i += 1
        end
        vals
      end

      private def query_args : Array(Value)
        return @params if extras_having_params.empty?
        result = Array(Value).new(@params.size + extras_having_params.size)
        result.concat(@params)
        result.concat(extras_having_params)
        result
      end

      private def write_joined(io : IO, values : Array(String), separator : String) : Nil
        first = true
        values.each do |value|
          io << separator unless first
          first = false
          io << value
        end
      end

      private def write_where_sql(io : IO, ad : Adapter) : Nil
        tenant = @klass.__saci_tenant_condition(ad)
        return if @conditions.empty? && tenant.nil?
        io << " WHERE "
        if tenant
          io << tenant
          @conditions.each { |c| io << " AND " << c }
        else
          write_joined(io, @conditions, " AND ")
        end
      end

      private def where_sql(ad : Adapter = adapter) : String
        tenant = @klass.__saci_tenant_condition(ad)
        return "" if @conditions.empty? && tenant.nil?
        String.build do |io|
          io << " WHERE "
          if tenant
            io << tenant
            @conditions.each { |c| io << " AND " << c }
          else
            write_joined(io, @conditions, " AND ")
          end
        end
      end

      private def write_joins_sql(io : IO, ad : Adapter) : Nil
        return if extras_joins.empty?
        io << ' '
        joined = if extras_joins.size == 1
                   extras_joins.first
                 else
                   String.build do |str|
                     first = true
                     extras_joins.each do |j|
                       str << ' ' unless first
                       first = false
                       str << j
                     end
                   end
                 end
        io << Saci::Tenant.resolve_joins(joined, ad)
      end

      private def joins_sql(ad : Adapter = adapter) : String
        return "" if extras_joins.empty?
        String.build { |io| write_joins_sql(io, ad) }
      end

      private def group_sql : String
        return "" if extras_group_cols.empty?
        String.build do |io|
          io << " GROUP BY "
          write_joined(io, extras_group_cols, ", ")
        end
      end

      private def having_sql : String
        return "" if extras_having.empty?
        String.build do |io|
          io << " HAVING "
          write_joined(io, extras_having, " AND ")
        end
      end

      private def order_sql : String
        return "" if @order.empty?
        String.build do |io|
          io << " ORDER BY "
          write_joined(io, @order, ", ")
        end
      end

      private def write_limit_sql(io : IO, ad : Adapter, limit_override : Int32? = nil) : Nil
        if l = limit_override || @limit
          io << " LIMIT " << l
          if o = @offset
            io << " OFFSET " << o
          end
        elsif o = @offset
          # MySQL has no `LIMIT -1` — use the maximum unsigned BIGINT.
          if ad == :mysql
            io << " LIMIT 18446744073709551615 OFFSET " << o
          else
            io << " LIMIT -1 OFFSET " << o
          end
        end
      end

      private def limit_sql(ad : Adapter) : String
        return "" unless @limit || @offset
        String.build { |io| write_limit_sql(io, ad) }
      end

      # SQL comments (`annotate`) — sanitized so a comment cannot close
      # itself early.
      private def annotation_sql : String
        return "" if extras_annotations.empty?
        String.build do |io|
          extras_annotations.each do |a|
            io << "/* " << a.gsub("*/", "* /") << " */ "
          end
        end
      end

      private def from_sql(ad : Adapter) : String
        extras_from_clause || Record.quote(@klass.table_name, ad)
      end

      # `FOR UPDATE` is emitted on PostgreSQL/MySQL; SQLite has no row locks
      # (documented no-op fallback, G21).
      private def lock_sql(ad : Adapter) : String
        clause = extras_lock_clause
        return "" if clause.nil?
        if emitted = Record.locking_clause(ad, clause)
          " #{emitted}"
        else
          ""
        end
      end

      private def write_select_columns(io : IO, ad : Adapter, columns : Array(String)?, extra_columns : Array(String)?) : Nil
        if s = extras_select_cols
          write_joined(io, s, ", ")
        else
          table = @klass.table_name
          if cols = columns
            first = true
            cols.each do |n|
              io << ", " unless first
              first = false
              Record.quote_into(io, table, ad)
              io << '.'
              Record.quote_into(io, n, ad)
            end
          else
            first = true
            @klass.__saci_column_names.each do |(n, _)|
              io << ", " unless first
              first = false
              Record.quote_into(io, table, ad)
              io << '.'
              Record.quote_into(io, n, ad)
            end
          end
        end
        if extra = extra_columns
          extra.each { |e| io << ", " << e }
        end
      end

      private def decimal_digits(n : Int32) : Int32
        v = n.abs
        if v < 10
          1
        elsif v < 100
          2
        elsif v < 1_000
          3
        elsif v < 10_000
          4
        elsif v < 100_000
          5
        elsif v < 1_000_000
          6
        elsif v < 10_000_000
          7
        elsif v < 100_000_000
          8
        elsif v < 1_000_000_000
          9
        else
          10
        end
      end

      private def select_sql_capacity(ad : Adapter, columns : Array(String)?, extra_columns : Array(String)?, limit_override : Int32? = nil) : Int32
        cap = 7
        cap += 9 if @distinct_flag
        first = true
        if s = extras_select_cols
          s.each do |f|
            cap += 2 unless first
            first = false
            cap += f.bytesize
          end
        else
          table_len = Record.quoted_identifier_size(@klass.table_name, ad)
          if cols = columns
            cols.each do |n|
              cap += 2 unless first
              first = false
              cap += table_len + 1 + Record.quoted_identifier_size(n, ad)
            end
          else
            @klass.__saci_column_names.each do |(n, _)|
              cap += 2 unless first
              first = false
              cap += table_len + 1 + Record.quoted_identifier_size(n, ad)
            end
          end
        end
        if extra = extra_columns
          extra.each { |e| cap += 2 + e.bytesize }
        end
        cap += 6
        if from = extras_from_clause
          cap += from.bytesize
        else
          cap += Record.quoted_identifier_size(@klass.table_name, ad)
        end
        unless extras_joins.empty?
          cap += 1 + 32
          extras_joins.each_with_index { |j, i| cap += j.bytesize + (i > 0 ? 1 : 0) }
        end
        if !@conditions.empty? || @klass.__saci_tenant_column
          cap += 7
          cap += 48 if @klass.__saci_tenant_column
          @conditions.each_with_index do |c, i|
            cap += 5 if i > 0 || @klass.__saci_tenant_column
            cap += c.bytesize
          end
        end
        unless extras_group_cols.empty?
          cap += 10
          extras_group_cols.each_with_index { |g, i| cap += g.bytesize + (i > 0 ? 2 : 0) }
        end
        unless extras_having.empty?
          cap += 8
          extras_having.each_with_index { |h, i| cap += h.bytesize + (i > 0 ? 5 : 0) }
        end
        unless @order.empty?
          cap += 10
          @order.each_with_index { |o, i| cap += o.bytesize + (i > 0 ? 2 : 0) }
        end
        if l = limit_override || @limit
          cap += 7 + decimal_digits(l)
          if o = @offset
            cap += 8 + decimal_digits(o)
          end
        elsif o = @offset
          cap += (ad == :mysql ? 37 : 15) + decimal_digits(o)
        end
        extras_annotations.each { |a| cap += a.bytesize + 8 }
        cap += 32 if extras_lock_clause
        cap
      end

      # Structural key for the SQL text cache; nil when the query cannot be
      # cached safely (raw SQL/values embedded in SQL, tenant scoping, disabled
      # cache).
      private def sql_cache_shape(ad : Adapter, kind : Char, columns : Array(String)? = nil, extra_columns : Array(String)? = nil, limit_override : Int32? = nil, distinct_projection : Bool = true) : SqlCache::ShapeKey?
        return nil unless Saci::Record.sql_cache_enabled
        return nil if @__saci_cache_unsafe
        return nil unless @klass.__saci_tenant_column.nil?
        unless extras_joins.empty?
          extras_joins.each do |j|
            return nil if j.includes?(Saci::Tenant::JOIN_OPEN)
          end
        end
        adapter_code = Record.adapter_cache_code(ad)
        if kind == 's'
          flags = 0_u8
          flags |= 1_u8 if @distinct_flag
          flags |= 2_u8 unless extras_select_cols.nil?
          flags |= 4_u8 unless columns.nil?
          flags |= 8_u8 unless extra_columns.nil?
          flags |= 16_u8 unless extras_from_clause.nil?
          flags |= 32_u8 unless extras_lock_clause.nil?
          SqlCache::ShapeKey.new('s', adapter_code, flags, @limit, @offset, limit_override,
            @conditions, @order, extras_joins, extras_group_cols, extras_having, extras_annotations,
            extras_select_cols, columns, extra_columns, extras_from_clause, extras_lock_clause)
        elsif kind == 't'
          flags = 0_u8
          flags |= 1_u8 if @distinct_flag
          flags |= 2_u8 if distinct_projection
          SqlCache::ShapeKey.new('t', adapter_code, flags, nil, @offset, limit_override,
            @conditions, @order, extras_joins, extras_group_cols, extras_having, extras_annotations,
            extras_select_cols, nil, nil, extras_from_clause, extras_lock_clause)
        else
          flags = 0_u8
          flags |= 1_u8 if @distinct_flag
          flags |= 2_u8 unless extras_from_clause.nil?
          flags |= 4_u8 unless __saci_eager_loads.empty?
          SqlCache::ShapeKey.new('c', adapter_code, flags, nil, nil, nil,
            @conditions, EMPTY_STRINGS, extras_joins, EMPTY_STRINGS, extras_having, extras_annotations,
            extras_select_cols, nil, nil, extras_from_clause, nil)
        end
      end

      # `columns` overrides the model's columns in the default select list
      # (STI loads add the columns subclasses declare).
      private def select_sql(ad : Adapter, columns : Array(String)? = nil, extra_columns : Array(String)? = nil, limit_override : Int32? = nil) : String
        if key = sql_cache_shape(ad, 's', columns, extra_columns, limit_override)
          cache = @klass.__saci_sql_cache
          if cached = cache.fetch_shape(key)
            return cached
          end
          sql = build_select_sql(ad, columns, extra_columns, limit_override)
          cache.store_shape(key, sql)
          sql
        else
          build_select_sql(ad, columns, extra_columns, limit_override)
        end
      end

      private def build_select_sql(ad : Adapter, columns : Array(String)? = nil, extra_columns : Array(String)? = nil, limit_override : Int32? = nil) : String
        String.build(select_sql_capacity(ad, columns, extra_columns, limit_override)) do |io|
          ann = annotation_sql
          io << ann unless ann.empty?
          io << "SELECT "
          io << "DISTINCT " if @distinct_flag
          write_select_columns(io, ad, columns, extra_columns)
          io << " FROM "
          if from = extras_from_clause
            io << from
          else
            Record.quote_into(io, @klass.table_name, ad)
          end
          write_joins_sql(io, ad)
          write_where_sql(io, ad)
          unless extras_group_cols.empty?
            io << " GROUP BY "
            write_joined(io, extras_group_cols, ", ")
          end
          unless extras_having.empty?
            io << " HAVING "
            write_joined(io, extras_having, " AND ")
          end
          unless @order.empty?
            io << " ORDER BY "
            write_joined(io, @order, ", ")
          end
          write_limit_sql(io, ad, limit_override)
          if clause = extras_lock_clause
            if emitted = Record.locking_clause(ad, clause)
              io << ' ' << emitted
            end
          end
        end
      end

      # Lightweight existence/cardinality probe: selects a constant instead of
      # hydrating models (or preloading includes/eager associations).
      private def truthy_sql(ad : Adapter, limit_override : Int32, distinct_projection : Bool = true) : String
        if shape = sql_cache_shape(ad, 't', nil, nil, limit_override, distinct_projection)
          cache = @klass.__saci_sql_cache
          if cached = cache.fetch_shape(shape)
            return cached
          end
          sql = build_truthy_sql(ad, limit_override, distinct_projection)
          cache.store_shape(shape, sql)
          sql
        else
          build_truthy_sql(ad, limit_override, distinct_projection)
        end
      end

      private def build_truthy_sql(ad : Adapter, limit_override : Int32, distinct_projection : Bool = true) : String
        String.build do |io|
          ann = annotation_sql
          io << ann unless ann.empty?
          io << "SELECT "
          if @distinct_flag && distinct_projection
            io << "DISTINCT "
            if sc = extras_select_cols
              write_joined(io, sc, ", ")
            else
              first = true
              @klass.__saci_column_names.each do |(n, _)|
                io << ", " unless first
                first = false
                Record.quote_into(io, @klass.table_name, ad)
                io << '.'
                Record.quote_into(io, n, ad)
              end
            end
          else
            io << '1'
          end
          io << " FROM "
          if from = extras_from_clause
            io << from
          else
            Record.quote_into(io, @klass.table_name, ad)
          end
          write_joins_sql(io, ad)
          write_where_sql(io, ad)
          unless extras_group_cols.empty?
            io << " GROUP BY "
            write_joined(io, extras_group_cols, ", ")
          end
          unless extras_having.empty?
            io << " HAVING "
            write_joined(io, extras_having, " AND ")
          end
          unless @order.empty?
            io << " ORDER BY "
            write_joined(io, @order, ", ")
          end
          write_limit_sql(io, ad, limit_override)
          if clause = extras_lock_clause
            if emitted = Record.locking_clause(ad, clause)
              io << ' ' << emitted
            end
          end
        end
      end

      private def __saci_fetch_truthy(limit_override : Int32, distinct_projection : Bool = true) : Int32
        sql = truthy_sql(adapter, limit_override, distinct_projection)
        count = 0
        Record.query_compat(@klass.connection, sql, query_args) do |rs|
          while rs.move_next
            count += 1
            break if count >= limit_override
          end
        end
        count
      end

      private def count_sql(ad : Adapter) : String
        if key = sql_cache_shape(ad, 'c')
          cache = @klass.__saci_sql_cache
          if cached = cache.fetch_shape(key)
            return cached
          end
          sql = build_count_sql(ad)
          cache.store_shape(key, sql)
          sql
        else
          build_count_sql(ad)
        end
      end

      private def count_distinct_exprs(ad : Adapter) : Array(String)?
        if @distinct_flag
          if sc = extras_select_cols
            exprs = sc.map { |e| e.sub(/\s+AS\s+[A-Za-z_][A-Za-z0-9_]*\s*\z/i, "") }
            return exprs unless exprs.empty?
          end
          return primary_key_count_exprs(ad)
        end
        if !__saci_eager_loads.empty? && !extras_joins.empty?
          return primary_key_count_exprs(ad)
        end
        nil
      end

      private def primary_key_count_exprs(ad : Adapter) : Array(String)?
        pk = @klass.__saci_primary_key
        return nil unless @klass.__saci_column_names.any? { |(n, _)| n == pk }
        [qualified(pk, ad)]
      end

      private def write_count_from(io : IO, ad : Adapter) : Nil
        if from = extras_from_clause
          io << from
        else
          Record.quote_into(io, @klass.table_name, ad)
        end
        write_joins_sql(io, ad)
        write_where_sql(io, ad)
        unless extras_having.empty?
          io << " HAVING "
          write_joined(io, extras_having, " AND ")
        end
      end

      private def build_count_sql(ad : Adapter) : String
        String.build do |io|
          ann = annotation_sql
          io << ann unless ann.empty?
          if exprs = count_distinct_exprs(ad)
            multi = exprs.size > 1 || exprs.any? { |e| e.includes?(",") }
            if ad == :sqlite && multi
              io << "SELECT COUNT(*) FROM (SELECT DISTINCT "
              write_joined(io, exprs, ", ")
              io << " FROM "
              write_count_from(io, ad)
              io << ") AS " << Record.quote("__saci_distinct_count", ad)
            elsif ad == :postgres && multi
              io << "SELECT COUNT(DISTINCT ("
              write_joined(io, exprs, ", ")
              io << ")) FROM "
              write_count_from(io, ad)
            else
              io << "SELECT COUNT(DISTINCT "
              write_joined(io, exprs, ", ")
              io << ") FROM "
              write_count_from(io, ad)
            end
          else
            io << "SELECT COUNT(*) FROM "
            write_count_from(io, ad)
          end
        end
      end

      private def update_sql(ad : Adapter, sets : String) : String
        String.build do |io|
          io << "UPDATE "
          Record.quote_into(io, @klass.table_name, ad)
          io << " SET " << sets
          write_where_sql(io, ad)
        end
      end

      private def delete_sql(ad : Adapter) : String
        String.build do |io|
          io << "DELETE FROM "
          Record.quote_into(io, @klass.table_name, ad)
          write_where_sql(io, ad)
        end
      end
    end

    # Batch iterator returned by `Query#in_batches`. Yields relations, one
    # per batch, each carrying the batch's loaded records (so `to_a` does
    # not re-query) and still supporting `update_all` / `delete_all` /
    # `pluck`.
    #
    # ```
    # Post.where(published: true).in_batches(batch_size: 100) do |batch|
    #   batch.update_all(seen: true)
    #   batch.each_record { |post| ... }
    # end
    # ```
    class BatchEnumerator(T)
      @pk : String
      @adapter : Adapter
      @ordered : Bool
      @batch_size : Int32
      @start : Value?
      @finish : Value?

      def initialize(@query : Query(T), @pk : String, @adapter : Adapter, @ordered : Bool, @batch_size : Int32 = 1000, @start : Value? = nil, @finish : Value? = nil)
      end

      getter batch_size : Int32

      # Yields one relation per batch. Keyset pagination (`pk > last`) is
      # used for unordered relations; explicit orders fall back to
      # LIMIT/OFFSET so the caller's ordering is preserved.
      def each(& : Query(T) ->) : Nil
        return if @batch_size <= 0
        qpk = Record.quote(@pk, @adapter)
        after = @start
        off = 0
        first = true
        loop do
          scope = @query
          if after
            scope = scope.where("#{qpk} #{first ? ">=" : ">"} ?", after)
          end
          if @ordered
            scope = scope.offset(off)
          else
            scope = scope.order(@pk, :asc)
          end
          scope = scope.where("#{qpk} <= ?", @finish) if @finish
          records = scope.limit(@batch_size).to_a
          break if records.empty?
          ids = records.map { |r| r.__saci_get_attr(@pk) }.reject(&.nil?)
          if ids.empty?
            # Model without a usable primary key: fall back to plain yields.
            yield scope.limit(@batch_size)
          else
            ph = Array(String).new(ids.size, "?").join(", ")
            rel = @query.where("#{qpk} IN (#{ph})", ids).__saci_with_records(records)
            yield rel
          end
          break if records.size < @batch_size
          first = false
          if @ordered
            off += @batch_size
          else
            after = ids.last? || break
          end
        end
      end

      # Yields individual records across all batches.
      def each_record(& : T ->) : Nil
        each { |batch| batch.each { |r| yield r } }
      end

      def update_all(attrs : NamedTuple) : Int64
        total = 0_i64
        each { |batch| total += batch.update_all(attrs) }
        total
      end

      def update_all(**attrs : Object) : Int64
        update_all(attrs)
      end

      def delete_all : Int64
        total = 0_i64
        each { |batch| total += batch.delete_all }
        total
      end

      def pluck(col : String | Symbol) : Array(Value)
        values = [] of Value
        each { |batch| values.concat(batch.pluck(col)) }
        values
      end

      def count : Int64
        total = 0_i64
        each { |batch| total += batch.count }
        total
      end
    end

    # Result of `Query#group` — Rails-style grouped aggregates plus the
    # underlying grouped relation (`where` / `order` / `to_a` / ...).
    #
    # ```
    # Post.group(:published).count       # => {true => 2, false => 1}
    # Post.group(:published).sum(:views) # => {true => 550.0, ...}
    # ```
    class GroupedQuery(T)
      include Enumerable(T)

      def initialize(@query : Query(T))
      end

      def where(**conds : Object) : GroupedQuery(T)
        GroupedQuery(T).new(@query.where(**conds))
      end

      def where(sql : String, *args : Object) : GroupedQuery(T)
        GroupedQuery(T).new(@query.where(sql, *args))
      end

      def where(sql : String) : GroupedQuery(T)
        GroupedQuery(T).new(@query.where(sql))
      end

      def having(sql : String, *args : Object) : GroupedQuery(T)
        GroupedQuery(T).new(@query.having(sql, *args))
      end

      def having(sql : String) : GroupedQuery(T)
        GroupedQuery(T).new(@query.having(sql))
      end

      def having(**conds : Object) : GroupedQuery(T)
        GroupedQuery(T).new(@query.having(**conds))
      end

      def order(field : Symbol | String, dir : Symbol = :asc) : GroupedQuery(T)
        GroupedQuery(T).new(@query.order(field, dir))
      end

      def order(**opts : Object) : GroupedQuery(T)
        GroupedQuery(T).new(@query.order(**opts))
      end

      def limit(n : Int) : GroupedQuery(T)
        GroupedQuery(T).new(@query.limit(n))
      end

      def offset(n : Int) : GroupedQuery(T)
        GroupedQuery(T).new(@query.offset(n))
      end

      def to_a : Array(T)
        @query.to_a
      end

      def each(& : T ->) : Nil
        @query.each { |r| yield r }
      end

      def first : T?
        @query.first
      end

      def first! : T
        @query.first!
      end

      # `{group_key => count}` (single group column keys keep their type;
      # multi-column groups key on the values joined by `"\u0000"`).
      def count : Hash(Value, Int64)
        h = {} of Value => Int64
        @query.__saci_grouped_rows("COUNT(*)").each do |row|
          h[group_key(row[0...-1])] = Record.to_i64(row.last) || 0_i64
        end
        h
      end

      def sum(col : String | Symbol) : Hash(Value, Float64)
        h = {} of Value => Float64
        @query.__saci_grouped_aggregate("SUM", col.to_s).each do |row|
          v = row.last
          h[group_key(row[0...-1])] = v.is_a?(Number) ? v.to_f64 : 0.0
        end
        h
      end

      def average(col : String | Symbol) : Hash(Value, Float64)
        h = {} of Value => Float64
        @query.__saci_grouped_aggregate("AVG", col.to_s).each do |row|
          v = row.last
          h[group_key(row[0...-1])] = v.is_a?(Number) ? v.to_f64 : 0.0
        end
        h
      end

      def avg(col : String | Symbol) : Hash(Value, Float64)
        average(col)
      end

      def minimum(col : String | Symbol) : Hash(Value, Value)
        h = {} of Value => Value
        @query.__saci_grouped_aggregate("MIN", col.to_s).each do |row|
          h[group_key(row[0...-1])] = row.last
        end
        h
      end

      def maximum(col : String | Symbol) : Hash(Value, Value)
        h = {} of Value => Value
        @query.__saci_grouped_aggregate("MAX", col.to_s).each do |row|
          h[group_key(row[0...-1])] = row.last
        end
        h
      end

      private def group_key(vals : Array(Value)) : Value
        vals.size == 1 ? vals[0] : vals.map(&.to_s).join("\u0000")
      end
    end
  end
end

# Bulk writes / class-level finders / dialect helpers live in separate
# files; requiring them here keeps `require "./record/query"` self-contained.
# The coordinator may also list them in `src/saci.cr` (requires are
# idempotent).
require "./bulk"
require "./finders"
require "./dialect"
