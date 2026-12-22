module Saci
  module Record
    # Compile-time metadata registered by every association macro. Used by
    # `accepts_nested_attributes_for` (G19), `has_one :through` joins
    # (G186), autosave (G240) and HABTM (G33) without runtime reflection
    # (Crystal has no `send`/`constantize`).
    #
    # `factory` instantiates a bare target record; `finder` loads one by
    # primary key. Storing small procs per association keeps the generated
    # code type-safe while still allowing generic nested-attribute code to
    # work with any model.
    struct AssocMeta
      getter kind : Symbol
      getter table : String
      getter foreign_key : String?
      getter through : String?
      getter factory : Proc(Saci::Record::Base)?
      getter finder : Proc(Value, Saci::Record::Base)?
      # Polymorphic `as:` name for `has_many`/`has_one ... as: :notable`.
      getter as_name : String?

      def initialize(@kind : Symbol, @table : String, @foreign_key : String? = nil,
                     @through : String? = nil,
                     @factory : Proc(Saci::Record::Base)? = nil,
                     @finder : Proc(Value, Saci::Record::Base)? = nil,
                     @as_name : String? = nil)
      end
    end

    # Stores eager-loaded associations. Most records cache a single
    # association (an inverse `belongs_to` or preloaded children), so the
    # first entry lives inline and a Hash is only allocated for more.
    class AssocCache
      @key : String? = nil
      @value : Base | Array(Base) | Nil = nil
      @hash : Hash(String, Base | Array(Base) | Nil)? = nil
      # Foreign key or polymorphic type/id identity captured when a missing
      # association is cached as nil, so a later foreign-key change still
      # reloads it.
      @nil_identities : Hash(String, Value)? = nil

      def has_key?(key : String) : Bool
        if @key == key
          true
        elsif hash = @hash
          hash.has_key?(key)
        else
          false
        end
      end

      def []?(key : String) : Base | Array(Base) | Nil
        if @key == key
          @value
        elsif hash = @hash
          hash[key]?
        else
          nil
        end
      end

      def [](key : String) : Base | Array(Base) | Nil
        if @key == key
          @value
        elsif hash = @hash
          hash[key]
        else
          raise KeyError.new("Missing hash key: #{key.inspect}")
        end
      end

      def []=(key : String, value : Base | Array(Base) | Nil) : Nil
        @nil_identities.try(&.delete(key))
        if hash = @hash
          hash[key] = value
        elsif @key.nil? || @key == key
          @key = key
          @value = value
        else
          hash = {} of String => Base | Array(Base) | Nil
          hash[@key.not_nil!] = @value
          hash[key] = value
          @hash = hash
          @key = nil
          @value = nil
        end
      end

      def clear : Nil
        @key = nil
        @value = nil
        @hash.try(&.clear)
        @nil_identities.try(&.clear)
      end

      def set_nil_identity(key : String, value : Value) : Nil
        identities = @nil_identities ||= {} of String => Value
        identities[key] = value
      end

      def nil_identity_matches?(key : String, value : Value) : Bool
        identities = @nil_identities
        return false unless identities
        return false unless identities.has_key?(key)
        identities[key] == value
      end
    end

    # Rarely used per-record state (errors, extra columns, dirty snapshots,
    # strict loading), allocated on first use so plain loaded rows stay small.
    class RecordState
      property errors : Errors? = nil
      property extra : Hash(String, Value)? = nil
      property validation_context : Symbol = :create
      property dirty_changes : Hash(String, Array(Value))? = nil
      property previous_changes : Hash(String, Array(Value))? = nil
      property strict_loading : Symbol? = nil
    end

    # ActiveRecord-equivalent base class.
    #
    # ```
    # class ApplicationRecord < Saci::Record::Base
    # end
    #
    # class Post < ApplicationRecord
    #   column id : Int64, primary: true
    #   column title : String
    #   column views : Int64
    #   column published : Bool
    #   timestamps
    #
    #   validates :title, presence: true, max_length: 200
    #
    #   belongs_to :user
    # end
    #
    # post = Post.create(title: "Hi")
    # post.persisted? # => true
    # Post.where(published: true).order(views: :desc).limit(5).to_a
    # ```
    #
    # Supported column types: `Int16`, `Int32`, `Int64`, `Float32`,
    # `Float64`, `String`, `Bool`, `Time`, `Bytes`, `UUID` (all
    # automatically nilable), plus logical types `Decimal` (exact
    # `BigDecimal`-backed money — G297), `Date` (Time-backed), `JSON`
    # (String-backed, with a `<name>_json` helper), `Array(String)`,
    # `Array(Int32)`, `Array(Int64)`, `Array(Float64)` (native arrays on
    # PostgreSQL, JSON text elsewhere) and `Hash(String, String)`
    # (`hstore` on PostgreSQL, JSON text elsewhere). Other types are
    # added with `Saci::Record.register_type`.
    class Base
      # Delegates to the module-global connection (see `Saci::Record` —
      # Crystal class variables are per-class, so connection state cannot
      # live here and be visible to subclasses).

      def self.connection=(db : DB::Database) : Nil
        Record.connection = db
      end

      def self.connection : DB::Database | DB::Connection
        Record.connection
      end

      # Adapter of this model's database; falls back to the adapter recorded
      # for its database name before a connection is opened.
      def self.__saci_adapter : Adapter
        Record.adapter_of(connection)
      rescue
        Record.adapter_for_name(__saci_database_name)
      end

      @@__saci_sql_cache : Saci::Record::SqlCache? = nil

      def self.__saci_sql_cache : Saci::Record::SqlCache
        @@__saci_sql_cache ||= Saci::Record::SqlCache.new
      end

      def self.clear_sql_cache : Nil
        @@__saci_sql_cache.try(&.clear)
      end

      # Runs the block in a transaction. `isolation:` (G21) accepts
      # `:serializable`, `:repeatable_read`, `:read_committed` and
      # `:read_uncommitted`; PostgreSQL emits `BEGIN ISOLATION LEVEL …` and
      # MySQL `SET TRANSACTION ISOLATION LEVEL …` before `BEGIN`. SQLite has
      # a single serializable mode, so the option is documented as a no-op
      # there. Nested calls reuse the open transaction and ignore isolation.
      def self.transaction(isolation : Symbol? = nil, &block : DB::Connection -> T) : T? forall T
        conn = self.connection
        if iso = isolation
          Record.transaction_with_isolation(conn, iso) { |tx| block.call(tx) }
        else
          Record.transaction_on(conn) { |tx| block.call(tx) }
        end
      end

      # Pins this model to a named database (`Saci::Record.establish_connection`).
      #
      # ```
      # class Event < ApplicationRecord
      #   connects_to database: "analytics"
      # end
      # ```
      macro connects_to(database = nil)
        {% if database %}
          def self.connection : DB::Database | DB::Connection
            Saci::Record.connection_for({{database}}.to_s)
          end

          def self.__saci_database_name : String
            {{database}}.to_s
          end
        {% end %}
      end

      # Name of the database this model lives in: the `connects_to` name
      # (inherited from an abstract base), `"primary"` otherwise. Used by
      # `Saci::Record.check_schema!` to check each model in its own database.
      def self.__saci_database_name : String
        "primary"
      end

      macro inherited
        # Self-register for schema drift checks (`Saci::Record.check_schema!`,
        # mirroring `Saci::Job.register`). A statement, not a method — the
        # `previous_def` chains below are untouched. Column-less
        # intermediates (e.g. `ApplicationRecord`) register too but are
        # skipped by the check (no columns = no table by design).
        Saci::Record.register_model(self)

        def self.__saci_apply_default_scope(q)
          super(q)
        end

        def self.__saci_encrypted_columns : Array({String, Bool, Bool})
          super
        end

        def self.__saci_enums : Hash(String, Hash(String, Saci::Record::Value))
          super
        end

        def self.__saci_column_names : Array(Tuple(String, String))
          super
        end

        def __saci_set_attr(key : String, value : Saci::Record::Value) : Bool
          super
        end

        def __saci_get_attr(key : String) : Saci::Record::Value
          super
        end

        def __saci_ensure_column_types : Nil
          super
        end

        def __saci_run_validations(errors : Saci::Record::Errors) : Nil
          super
        end

        def run_validations(errors : Saci::Record::Errors) : Nil
          super
        end

        def __saci_before_validation : Nil
          super
        end

        def __saci_before_validation_on_create : Nil
          super
        end

        def __saci_before_validation_on_update : Nil
          super
        end

        def __saci_before_save : Nil
          super
        end

        def __saci_after_save : Nil
          super
        end

        def __saci_after_create : Nil
          super
        end

        def __saci_after_create_commit : Nil
          super
        end

        def __saci_after_update_commit : Nil
          super
        end

        def __saci_after_commit : Nil
          super
        end

        def __saci_after_destroy : Nil
          super
        end

        def __saci_before_create : Nil
          super
        end

        def __saci_before_update : Nil
          super
        end

        def __saci_after_update : Nil
          super
        end

        def __saci_before_destroy : Nil
          super
        end

        def __saci_after_destroy_commit : Nil
          super
        end

        def __saci_around_save(&block : -> Nil) : Nil
          super(&block)
        end

        def __saci_around_create(&block : -> Nil) : Nil
          super(&block)
        end

        def __saci_around_update(&block : -> Nil) : Nil
          super(&block)
        end

        def __saci_around_destroy(&block : -> Nil) : Nil
          super(&block)
        end

        def __saci_run_dependents : Nil
          super
        end

        def self.__saci_assoc_kinds : Hash(String, Symbol)
          super
        end

        def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
          super
        end

        def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
          super
        end

        def __saci_assoc_writes_pending? : Bool
          super
        end

        def __saci_assoc_write_before : Nil
          super
        end

        def __saci_assoc_write_after : Nil
          super
        end

        def __saci_assoc_validate(errors : Saci::Record::Errors) : Nil
          super
        end

        def __saci_set_nested_attributes(name : String, value : Object) : Bool
          super
        end

        def __saci_autosave_register(assoc_name : String, child : Saci::Record::Base) : Nil
          super
        end

        def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
          super
        end

        def self.__saci_join_sql(assoc_name : String) : String?
          super
        end

        def self.__saci_reset_counter(id : Saci::Record::Value, assoc_name : String) : Bool
          super
        end

        def self.__saci_counter_cache_column(assoc_name : String) : String?
          super
        end

        def __saci_apply_defaults : Nil
          super
        end

        # Auto-register every model for polymorphic resolution (full name +
        # short name). Batch fetcher runs one `WHERE pk IN (...)` query.
        Saci::Record.register_polymorphic_model({{@type.name.stringify}}, self)

        # Single-table inheritance: a subclass of a model whose table has the
        # inheritance column (`type`) shares that table and is filtered by it.
        # Memoized: `table_name` asks on every query.
        @@__saci_sti_child_memo : Bool? = nil

        def self.__saci_sti_child? : Bool
          memo = @@__saci_sti_child_memo
          return memo unless memo.nil?
          @@__saci_sti_child_memo = {{@type.superclass}}.__saci_sti?
        end

        def self.__saci_table_name : String
          @@__saci_table_name_cache ||= __saci_sti_child? ? {{@type.superclass}}.table_name : super
        end

        {% unless @type.abstract? %}
          macro finished
            {% marker = @type.all_methods.find { |m| m.name.stringify == "__saci_inheritance_column_name" } %}
            {% col = nil %}
            {% if marker %}
              {% body = marker.body %}
              {% if body.is_a?(Expressions) && body.expressions.size == 1 %}
                {% body = body.expressions[0] %}
              {% end %}
              {% if body.is_a?(StringLiteral) %}
                {% col = body.id.stringify %}
              {% end %}
            {% end %}
            {% if col && @type.all_methods.any? { |m| m.name.stringify == col && m.args.empty? } %}
              Saci::Record.register_sti_class(
                {{@type.name.stringify}},
                ({{@type.ancestors.select { |a| a < ::Saci::Record::Base }.map(&.name.stringify)}} of String),
                -> { {{@type}}.new.as(Saci::Record::Base) },
                -> { {{@type}}.__saci_column_names })
            {% end %}
          end
        {% end %}
      end

      # Explicit table name (`table "posts"`). Default: inflected class name
      # (`SpecUser` -> `spec_users`). A PostgreSQL schema-qualified name
      # (`table "curated.sector_indicators"`) is quoted part by part.
      macro table(name)
        def self.__saci_table_name : String
          {{name}}
        end
      end

      # Rails-style alias of `table`: `table_name "curated.sector_indicators"`.
      macro table_name(name)
        table({{name}})
      end

      def self.__saci_table_name : String
        Inflector.tableize(self.name.split("::").last)
      end

      # Single-table inheritance (Rails STI). A model whose table has a
      # `type` column is an STI base; its subclasses share the table,
      # store their class name in `type` and only see their own rows:
      #
      # ```
      # class Vehicle < ApplicationRecord
      #   column id : Int64, primary: true
      #   column type : String
      #   column name : String
      # end
      #
      # class Car < Vehicle
      # end
      #
      # class SportsCar < Car
      # end
      #
      # Car.create(name: "Fusca") # type = "Car"
      # Vehicle.all.to_a          # each row as Vehicle, Car or SportsCar
      # Car.count                 # WHERE type IN ('Car', 'SportsCar')
      # ```
      #
      # The base class sees every row and leaves `type` nil on its own
      # records. A row whose `type` names no loaded subclass raises
      # `SubclassNotFound`. `inheritance_column :kind` uses another
      # column; `inheritance_column nil` turns STI off for that table.
      macro inheritance_column(name)
        def self.__saci_inheritance_column : String?
          {% if name.is_a?(NilLiteral) %}
            nil
          {% else %}
            {{name.id.stringify}}
          {% end %}
        end

        private def __saci_inheritance_column_name : String?
          {% if name.is_a?(NilLiteral) %}
            nil
          {% else %}
            {{name.id.stringify}}
          {% end %}
        end
      end

      def self.__saci_inheritance_column : String?
        "type"
      end

      private def __saci_inheritance_column_name : String?
        "type"
      end

      def self.__saci_sti_child? : Bool
        false
      end

      def self.__saci_has_default_scope? : Bool
        false
      end

      # True for an STI base class and every subclass of one.
      def self.__saci_sti? : Bool
        return true if __saci_sti_child?
        return false unless col = __saci_inheritance_column
        __saci_column_names.any? { |(n, _)| n == col }
      end

      # The value stored in the inheritance column (the full class name).
      def self.sti_name : String
        name
      end

      # This class followed by its loaded STI subclasses (names as stored
      # in the inheritance column).
      def self.sti_names : Array(String)
        Record.sti_names(sti_name)
      end

      def self.table_name : String
        __saci_table_name
      end

      def self.__saci_primary_key : String
        "id"
      end

      def self.primary_key_name : String
        __saci_primary_key
      end

      def self.__saci_timestamps? : Bool
        false
      end

      # Declares a typed attribute. Automatically nilable.
      # `default:` sets the initial value on `new` (like ActiveRecord).
      #
      # Logical types `Decimal` / `Saci::Record::Decimal` (exact
      # `BigDecimal`-backed money — never Float64), `Date` (Time-backed,
      # use `.date` on values), `JSON` (String-backed, with a
      # `<name>_json` / `<name>_json=` `JSON::Any` helper) and
      # `Array(String)` (string arrays, declared as
      # `column tags : Array(String)` for `t.string_array` columns) map to
      # physical column types for storage.
      #
      # `UUID`, `Int16`, `Float32`, `Array(Int32)`, `Array(Int64)`,
      # `Array(Float64)` and `Hash(String, String)` (`hstore` on
      # PostgreSQL) are built in as well. Any other type needs a
      # `Saci::Record::Type(T)` converter (checked at compile time) that is
      # registered with `Saci::Record.register_type` at boot.
      macro column(decl, primary = false, default = nil)
        {% ctype = decl.type.stringify %}
        {% if ctype.ends_with?("?") %}
          {% raise "Saci::Record.column #{decl.var}: declare a non-nilable type (nilability is automatic). Got: #{ctype}" %}
        {% end %}
        {% if ctype == "Decimal" || ctype == "BigDecimal" || ctype.ends_with?("::Decimal") %}
          {% ptype = "BigDecimal" %}
          {% stype = "Decimal" %}
        {% elsif ctype == "Date" %}
          {% ptype = "Time" %}
          {% stype = "Time" %}
        {% elsif ctype == "JSON" %}
          {% ptype = "String" %}
          {% stype = "String" %}
        {% elsif ctype == "::UUID" %}
          {% ptype = "UUID" %}
          {% stype = "UUID" %}
        {% else %}
          {% ptype = ctype %}
          {% stype = ctype %}
        {% end %}
        {% custom = !["Int16", "Int32", "Int64", "Float32", "Float64", "String", "Bool", "Time", "Bytes", "UUID",
                      "Array(String)", "Array(Int32)", "Array(Int64)", "Array(Float64)", "Hash(String, String)",
                      "BigDecimal"].includes?(ptype) %}
        {% if custom %}
          Saci::Record.ensure_column_type_registered({{ptype.id}})
          {% if ptype != "Saci::Vector" && !ptype.starts_with?("Saci::Geo::") %}
            macro finished
              \{% t = {{decl.type}}.resolve %}
              \{% unless Saci::Record::TypeBase.all_subclasses.any? { |s| s.superclass.type_vars.size == 1 && t <= s.superclass.type_vars.first.resolve } %}
                \{% raise "Saci::Record.column {{decl.var}} in #{@type}: #{t} is not a built-in column type and no Saci::Record::Type(#{t}) converter is defined. Built-in: Int16, Int32, Int64, Float32, Float64, String, Bool, Time, Date, Bytes, UUID, Decimal, JSON, Array(String), Array(Int32), Array(Int64), Array(Float64), Hash(String, String). For another type, subclass Saci::Record::Type(#{t}) and call Saci::Record.register_type." %}
              \{% end %}
            end
          {% end %}
        {% end %}
        {% if custom %}
          @{{decl.var.id}} : Saci::Record::Value = nil
        {% else %}
          @{{decl.var.id}} : {{ptype.id}}?
        {% end %}

        def {{decl.var.id}} : {{ptype.id}}?
          {% if custom %}
            Saci::Record.cast_custom({{ptype.id}}, @{{decl.var.id}})
          {% else %}
            @{{decl.var.id}}
          {% end %}
        end

        def {{decl.var.id}}=(value : {{ptype.id}}?) : {{ptype.id}}?
          %old_attr = @{{decl.var.id}}
          {% if custom %}
            @{{decl.var.id}} = Saci::Record.encode_custom({{ptype.id}}, value, self.class.__saci_adapter)
          {% else %}
            @{{decl.var.id}} = value
          {% end %}
          __saci_track_write({{decl.var.stringify}}, %old_attr, @{{decl.var.id}})
          value
        end

        {% if stype == "Decimal" %}
          # Convenience overloads: `record.price = 12.5` / `= 12` keep
          # working while the stored attribute stays exact (`BigDecimal`).
          def {{decl.var.id}}=(value : Int | Float) : {{ptype.id}}?
            %converted = Saci::Record.to_decimal(value)
            %old_attr = @{{decl.var.id}}
            @{{decl.var.id}} = %converted
            __saci_track_write({{decl.var.stringify}}, %old_attr, @{{decl.var.id}})
            %converted
          end
        {% end %}

        {% if stype == "UUID" %}
          def {{decl.var.id}}=(value : String) : UUID?
            %old_attr = @{{decl.var.id}}
            @{{decl.var.id}} = Saci::Record.to_uuid(value)
            __saci_track_write({{decl.var.stringify}}, %old_attr, @{{decl.var.id}})
            @{{decl.var.id}}
          end
        {% end %}

        {% if ctype == "JSON" %}
          # Parsed view of a JSON column (`nil` when blank; raises
          # `JSON::ParseException` on corrupt content).
          def {{decl.var.id}}_json : ::JSON::Any?
            %raw = @{{decl.var.id}}
            return nil if %raw.nil? || %raw.strip.empty?
            ::JSON.parse(%raw)
          end

          def {{decl.var.id}}_json=(value : ::JSON::Any) : ::JSON::Any
            self.{{decl.var.id}} = value.to_json
            value
          end
        {% end %}

        def {{decl.var.id}}_changed? : Bool
          __saci_attribute_changed?({{decl.var.stringify}})
        end

        def {{decl.var.id}}_change : Array(Saci::Record::Value)?
          __saci_attribute_change({{decl.var.stringify}})
        end

        def {{decl.var.id}}_was : {{ptype.id}}?
          %was = __saci_attribute_was({{decl.var.stringify}})
          {% if custom %}
            Saci::Record.cast_custom({{ptype.id}}, %was)
          {% else %}
            %was.is_a?({{ptype.id}}) ? %was : nil
          {% end %}
        end

        def {{decl.var.id}}_previously_was : {{ptype.id}}?
          %was = __saci_attribute_previously_was({{decl.var.stringify}})
          {% if custom %}
            Saci::Record.cast_custom({{ptype.id}}, %was)
          {% else %}
            %was.is_a?({{ptype.id}}) ? %was : nil
          {% end %}
        end

        def saved_change_to_{{decl.var.id}} : Array(Saci::Record::Value)?
          __saci_saved_change_to({{decl.var.stringify}})
        end

        def saved_change_to_{{decl.var.id}}? : Bool
          __saci_saved_change_to?({{decl.var.stringify}})
        end

        def will_save_change_to_{{decl.var.id}}? : Bool
          __saci_will_save_change_to?({{decl.var.stringify}})
        end

        def self.__saci_column_names : Array(Tuple(String, String))
          @@__saci_column_names_cache ||=
            {% if custom %}
              previous_def + [{ {{decl.var.stringify}}, {{ptype.id}}.name }]
            {% else %}
              previous_def + [{ {{decl.var.stringify}}, {{stype}} }]
            {% end %}
        end

        def __saci_set_attr(key : String, value : Saci::Record::Value) : Bool
          if key == {{decl.var.stringify}}
            %old_attr = @{{decl.var.id}}
            {% if stype == "String" %}
              @{{decl.var.id}} = value.nil? ? nil : value.to_s
            {% elsif stype == "Decimal" %}
              @{{decl.var.id}} = Saci::Record.to_decimal(value)
            {% elsif stype == "Int64" %}
              @{{decl.var.id}} = Saci::Record.to_i64(value)
            {% elsif stype == "Int32" %}
              @{{decl.var.id}} = Saci::Record.to_i32(value)
            {% elsif stype == "Int16" %}
              @{{decl.var.id}} = Saci::Record.to_i16(value)
            {% elsif stype == "Float64" %}
              @{{decl.var.id}} = Saci::Record.to_f64(value)
            {% elsif stype == "Float32" %}
              @{{decl.var.id}} = Saci::Record.to_f32(value)
            {% elsif stype == "Bool" %}
              @{{decl.var.id}} = Saci::Record.to_bool(value)
            {% elsif stype == "Time" %}
              @{{decl.var.id}} = value.is_a?(Time) ? value : nil
            {% elsif stype == "Bytes" %}
              @{{decl.var.id}} = value.is_a?(Bytes) ? value : nil
            {% elsif stype == "UUID" %}
              @{{decl.var.id}} = Saci::Record.to_uuid(value)
            {% elsif stype == "Array(String)" %}
              @{{decl.var.id}} = Saci::Record.to_string_array(value)
            {% elsif stype == "Array(Int32)" %}
              @{{decl.var.id}} = Saci::Record.to_int32_array(value)
            {% elsif stype == "Array(Int64)" %}
              @{{decl.var.id}} = Saci::Record.to_int64_array(value)
            {% elsif stype == "Array(Float64)" %}
              @{{decl.var.id}} = Saci::Record.to_float64_array(value)
            {% elsif stype == "Hash(String, String)" %}
              @{{decl.var.id}} = Saci::Record.to_string_hash(value)
            {% elsif custom %}
              if @__saci_loading
                @{{decl.var.id}} = value
              else
                @{{decl.var.id}} = Saci::Record.encode_custom({{ptype.id}}, Saci::Record.cast_custom({{ptype.id}}, value), self.class.__saci_adapter)
              end
            {% end %}
            __saci_track_write({{decl.var.stringify}}, %old_attr, @{{decl.var.id}})
            return true
          end
          previous_def
        end

        def __saci_get_attr(key : String) : Saci::Record::Value
          return @{{decl.var.id}} if key == {{decl.var.stringify}}
          previous_def
        end

        {% if custom %}
          def __saci_ensure_column_types : Nil
            previous_def
            Saci::Record.type_for({{ptype.id}})
            nil
          end
        {% end %}

        {% unless default.is_a?(NilLiteral) %}
          def __saci_apply_defaults : Nil
            previous_def
            {% if custom %}
              @{{decl.var.id}} = Saci::Record.encode_custom({{ptype.id}}, {{default}}, self.class.__saci_adapter)
            {% elsif stype == "Decimal" %}
              @{{decl.var.id}} = Saci::Record.to_decimal({{default}})
            {% else %}
              @{{decl.var.id}} = {{default}}
            {% end %}
          end
        {% end %}

        {% if primary %}
          def self.__saci_primary_key : String
            {{decl.var.stringify}}
          end
        {% end %}
      end

      # Adds `created_at` / `updated_at` columns, auto-maintained on save.
      # Explicitly assigned timestamps are preserved: on create only nil
      # values are filled, and on update `updated_at` is not overwritten
      # when the record assigned it during that save (G299).
      macro timestamps
        column created_at : Time
        column updated_at : Time

        def self.__saci_timestamps? : Bool
          true
        end
      end

      # Rails-style model enum (G13). Crystal reserves the `enum` keyword,
      # so the DSL is `model_enum`:
      #
      # ```
      # class Post < ApplicationRecord
      #   column status : Int32
      #   model_enum status: {draft: 0, live: 1}
      # end
      #
      # post.draft?       # => true
      # post.live!        # assign + save!
      # post.status_value # => 1 (raw column value)
      # Post.live         # scope
      # Post.statuses     # => {"draft" => 0, "live" => 1}
      # ```
      #
      # Generates predicates (`draft?`), bang setters (`draft!`), scopes
      # (`Post.draft`), the `status_value` reader, a class-level
      # `statuses` hash and an inclusion validation for non-nil values.
      # String-backed enums work too (`model_enum status: {draft: "draft"}`).
      macro model_enum(**mapping)
        {% unless mapping.is_a?(NamedTupleLiteral) && mapping.keys.size == 1 %}
          {% raise "model_enum expects one attribute, e.g. `model_enum status: {draft: 0, live: 1}` (got #{mapping})" %}
        {% end %}
        {% attr = mapping.keys[0] %}
        {% values = mapping[attr] %}
        {% plural = attr.stringify.ends_with?("s") ? attr.stringify + "es" : attr.stringify + "s" %}
        {% unless values.is_a?(NamedTupleLiteral) && values.keys.size > 0 %}
          {% raise "model_enum #{attr}: expected a non-empty hash, e.g. {draft: 0, live: 1}" %}
        {% end %}

        {% for label in values.keys %}
          def {{label.id}}? : Bool
            self.{{attr.id}} == {{values[label]}}
          end

          def {{label.id}}! : self
            self.{{attr.id}} = {{values[label]}}
            save!
          end

          def self.{{label.id}} : Saci::Record::Query(self)
            where({{attr.id}}: {{values[label]}})
          end
        {% end %}

        # Raw stored value (`1`, not the label) — Rails' `status_before_type_cast`
        # equivalent, kept simple under this framework's column model.
        def {{attr.id}}_value : Saci::Record::Value
          self.{{attr.id}}
        end

        # Label => raw value mapping (string keys, like Rails `Model.statuses`).
        def self.{{plural.id}} : Hash(String, Saci::Record::Value)
          %mapping = {} of String => Saci::Record::Value
          {% for label in values.keys %}
            %mapping[{{label.stringify}}] = {{values[label]}}
          {% end %}
          %mapping
        end

        # Registers the mapping so hash conditions (`where(status: :live)`,
        # `where(status: [:draft, :live])`, `not`, `find_by`, `exists?`)
        # translate labels into stored values.
        def self.__saci_enums? : Bool
          true
        end

        def self.__saci_enums : Hash(String, Hash(String, Saci::Record::Value))
          %enums = previous_def
          %enums[{{attr.id.stringify}}] = {{plural.id}}
          %enums
        end

        def __saci_run_validations(errors : Saci::Record::Errors) : Nil
          previous_def
          %enum_value = self.{{attr.id}}
          unless %enum_value.nil?
            %enum_valid = false
            {% for label in values.keys %}
              %enum_valid = true if %enum_value == {{values[label]}}
            {% end %}
            errors.add({{attr.id.stringify}}, "is not included in the list") unless %enum_valid
          end
        end
      end

      @@__saci_column_names_cache : Array(Tuple(String, String))? = nil
      @@__saci_table_name_cache : String? = nil

      EMPTY_COLUMN_NAMES = [] of Tuple(String, String)

      def self.__saci_column_names : Array(Tuple(String, String))
        EMPTY_COLUMN_NAMES
      end

      def __saci_set_attr(key : String, value : Saci::Record::Value) : Bool
        false
      end

      def __saci_get_attr(key : String) : Saci::Record::Value
        nil
      end

      def __saci_ensure_column_types : Nil
      end

      def __saci_run_validations(errors : Errors) : Nil
      end

      # Entry point for `valid?`: the most-derived class resolves the chain
      # (each subclass's `inherited` hook forwards via `super`, and every
      # `validates`/`validate` macro appends to `__saci_run_validations`
      # with `previous_def`). The `__saci_run_validations` call happens
      # HERE, once — calling it from each subclass hook ran leaf validations
      # twice whenever a model inherited from an intermediate base class
      # (e.g. `ApplicationRecord < Saci::Record::Base`).
      def run_validations(errors : Errors) : Nil
        __saci_run_validations(errors)
      end

      # Callback chains (overridden via `previous_def` by the callback
      # macros below; the `inherited` hook forwards them through super).
      def __saci_before_validation : Nil
      end

      def __saci_before_validation_on_create : Nil
      end

      def __saci_before_validation_on_update : Nil
      end

      def __saci_before_save : Nil
      end

      def __saci_after_save : Nil
      end

      def __saci_after_create : Nil
      end

      def __saci_after_create_commit : Nil
      end

      def __saci_after_update_commit : Nil
      end

      def __saci_after_commit : Nil
      end

      def __saci_after_destroy : Nil
      end

      def __saci_before_create : Nil
      end

      def __saci_before_update : Nil
      end

      def __saci_after_update : Nil
      end

      def __saci_before_destroy : Nil
      end

      def __saci_after_destroy_commit : Nil
      end

      # `around_*` chains: each link wraps the next and must call the block
      # it is given (the write itself sits innermost).
      def __saci_around_save(&block : -> Nil) : Nil
        block.call
      end

      def __saci_around_create(&block : -> Nil) : Nil
        block.call
      end

      def __saci_around_update(&block : -> Nil) : Nil
        block.call
      end

      def __saci_around_destroy(&block : -> Nil) : Nil
        block.call
      end

      # Set when the last `save`/`destroy` was halted by a callback, so
      # `save!` raises `RecordNotSaved` instead of `RecordInvalid`.
      @__saci_halted : Bool = false

      # Rails `throw :abort`: halts the current save or destroy from a
      # `before_*`/`around_*` callback (or `before_validation`). `save` and
      # `destroy` then return false, `save!` raises `RecordNotSaved` and
      # `destroy!` raises `RecordNotDestroyed`. Nothing is written.
      #
      # ```
      # before_destroy { |post| post.throw_abort if post.locked? }
      # ```
      def throw_abort : NoReturn
        raise Saci::Record::CallbackAbort.new
      end

      # Encrypted columns (`encrypts`): {name, deterministic?, downcase?}.
      def self.__saci_encrypted_columns : Array({String, Bool, Bool})
        [] of {String, Bool, Bool}
      end

      # Fast path: false until a model (or a parent) calls `encrypts`.
      def self.__saci_encrypts? : Bool
        false
      end

      # The value written to the database for column *name*.
      def self.__saci_encode_column(name : String, value : Saci::Record::Value) : Saci::Record::Value
        return value unless __saci_encrypts?
        __saci_encrypted_columns.each do |(col, deterministic, downcase)|
          return Saci::Record::Encryption.encode(value, deterministic, downcase) if col == name
        end
        value
      end

      # `model_enum` attributes: attribute name => {label => stored value}.
      def self.__saci_enums : Hash(String, Hash(String, Saci::Record::Value))
        {} of String => Hash(String, Saci::Record::Value)
      end

      # Fast path: false until a model (or a parent) calls `model_enum`.
      def self.__saci_enums? : Bool
        false
      end

      # Maps a `model_enum` label in a hash condition to its stored value
      # (`where(status: :live)` binds `1`). Symbols must name a label;
      # Strings may be a label or a stored value (string-backed enums),
      # labels winning; other values (raw integers) pass through unchanged.
      # An unknown label raises `ArgumentError` instead of silently
      # matching nothing. Non-enum attributes are returned as-is.
      def self.__saci_enum_query_value(name : String, value)
        return value unless __saci_enums?
        mapping = __saci_enums[name]?
        return value unless mapping
        case value
        when Symbol
          mapping.fetch(value.to_s) { raise __saci_invalid_enum_label(name, value, mapping) }
        when String
          if mapping.has_key?(value)
            mapping[value]
          elsif mapping.values.includes?(value)
            value
          else
            raise __saci_invalid_enum_label(name, value, mapping)
          end
        else
          value
        end
      end

      private def self.__saci_invalid_enum_label(name : String, value, mapping : Hash(String, Saci::Record::Value)) : ArgumentError
        ArgumentError.new("#{value.inspect} is not a valid #{name} for #{self.name} (valid: #{mapping.keys.join(", ")})")
      end

      # The bind value for `where(name: value)`: `model_enum` labels map to
      # their stored values, and deterministic columns compare ciphertexts,
      # so the value is encrypted the same way. Pass `enum_labels: false`
      # for values that are already stored values (e.g. a record's own
      # attribute in the uniqueness check).
      def self.__saci_query_value(name : String, value, enum_labels : Bool = true, adapter : Adapter? = nil)
        value = __saci_enum_query_value(name, value) if enum_labels
        value = __saci_coerce_column(name, value, adapter: adapter)
        return value unless value.is_a?(String) && __saci_encrypts?
        __saci_encrypted_columns.each do |(col, deterministic, downcase)|
          if col == name && deterministic
            return Saci::Record::Encryption.encode(value, true, downcase)
          end
        end
        value
      end

      # Declared type of column *name* (as listed by `__saci_column_names`).
      def self.__saci_column_type(name : String) : String?
        __saci_column_names.each { |(n, t)| return t if n == name }
        nil
      end

      # Brings a condition value to the column's declared type where the
      # database comparison depends on it: strings compared with a `UUID`
      # column are parsed (an invalid one matches nothing), and values for
      # a registered custom type become the converter's database form.
      def self.__saci_coerce_column(name : String, value, keep_invalid : Bool = false, adapter : Adapter? = nil)
        __saci_coerce_typed(__saci_column_type(name), value, keep_invalid, adapter)
      end

      # Type-driven half of `__saci_coerce_column` (used directly by bulk
      # writes, which resolve a column => type map once). Built-in column
      # types return immediately without touching the custom type registry.
      def self.__saci_coerce_typed(type_name : String?, value, keep_invalid : Bool = false, adapter : Adapter? = nil)
        case type_name
        when Nil then value
        when "UUID"
          value.is_a?(String) ? (Record.to_uuid(value) || (keep_invalid ? value : nil)) : value
        when "String", "Text", "Int16", "Int32", "Int64", "Float32", "Float64",
             "Bool", "Time", "Date", "Bytes", "Decimal", "BigDecimal", "JSON",
             "Array(String)", "Array(Int32)", "Array(Int64)", "Array(Float64)",
             "Hash(String, String)"
          value
        else
          return value unless Record.types_registered?
          if custom = Record.registered_type?(type_name)
            return nil if value.nil?
            ad = adapter || (Record.adapter_of(connection) rescue :sqlite)
            raw : Saci::Record::Value = value.is_a?(Saci::Record::Value) ? value : custom.to_db_value(value, ad)
            custom.cast_value(raw, ad)
          else
            value
          end
        end
      end

      # Columns whose stored ciphertext was decrypted with a previous key (or
      # stored as plain text in `support_unencrypted_data` mode). A save
      # re-encrypts them with the current keys even if their plaintext did not
      # change; otherwise untouched encrypted columns are skipped like any
      # other clean column. Storage lives only on models that declare
      # `encrypts`, avoiding an extra pointer slot on every other record.
      def __saci_reencrypt_columns : Array(String)?
        nil
      end

      def __saci_reencrypt_columns=(value : Array(String)?) : Array(String)?
        value
      end

      # Decrypts encrypted columns of a freshly loaded row in place.
      def __saci_decrypt_loaded! : Nil
        return unless self.class.__saci_encrypts?
        reencrypt : Array(String)? = nil
        self.class.__saci_encrypted_columns.each do |(col, deterministic, _)|
          raw = __saci_get_attr(col)
          if raw.is_a?(String) && __saci_ciphertext_needs_rotation?(raw, deterministic)
            (reencrypt ||= [] of String) << col
          end
          __saci_set_attr(col, Saci::Record::Encryption.decode(raw))
        end
        self.__saci_reencrypt_columns = reencrypt
      end

      private def __saci_ciphertext_needs_rotation?(raw : String, deterministic : Bool) : Bool
        previous_keys = Saci::Record::Encryption.previous_keys
        support_plain = Saci::Record::Encryption.support_unencrypted_data?
        return false if previous_keys.empty? && !support_plain
        unless raw.count('-') >= 4 && raw.split("--").size == 3
          return support_plain
        end
        return false if previous_keys.empty?
        key = deterministic ? Saci::Record::Encryption.deterministic_aes_key : Saci::Record::Encryption.primary_aes_key
        begin
          Saci::MessageEncryptor.decrypt_and_verify(key, raw)
          false
        rescue Saci::MessageEncryptor::Error
          true
        end
      end

      # `dependent:` association cleanup (overridden per association).
      def __saci_run_dependents : Nil
      end

      # These chains are appended to by association macros (`autosave: true`)
      # and by `accepts_nested_attributes_for`. `Base#save` consults them to
      # (a) validate associated records before writing and (b) write them in
      # the same transaction as the owner.
      def __saci_assoc_writes_pending? : Bool
        false
      end

      # Runs before the owner INSERT/UPDATE (belongs_to saves the parent
      # record first so its generated id can be copied onto the owner).
      def __saci_assoc_write_before : Nil
      end

      # Runs after the owner INSERT/UPDATE (has_many/has_one need the
      # owner's generated primary key).
      def __saci_assoc_write_after : Nil
      end

      # Adds `"<assoc> is invalid"` when an autosaved/nested child is invalid.
      def __saci_assoc_validate(errors : Errors) : Nil
      end

      # Currently associated records, read from the eager-load cache when
      # present. Used by autosave (never forces a query for has_many) and by
      # nested attributes (`has_one`, `update_only:`).
      def __saci_assoc_current(assoc_name : String) : Array(Base)
        [] of Base
      end

      # Runtime hook used by `assign`/`initialize` so nested-attribute
      # hashes can be passed as `Model.new(comments_attributes: [...])`.
      def __saci_set_nested_attributes(name : String, value : Object) : Bool
        false
      end

      # Called by `Query#build` so autosaved collections can register the
      # child before the owner is saved.
      def __saci_autosave_register(assoc_name : String, child : Base) : Nil
      end

      # Metadata for one association (`accepts_nested_attributes_for`).
      def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
        nil
      end

      # Parent column a `belongs_to ..., counter_cache:` keeps up to date.
      def self.__saci_counter_cache_column(assoc_name : String) : String?
        nil
      end

      # Association metadata for `includes` (`name => kind`), accumulated
      # via `previous_def` by the association macros below.
      def self.__saci_assoc_kinds : Hash(String, Symbol)
        {} of String => Symbol
      end

      # Preloads one association (by `__saci_assoc_kinds` name) for already
      # loaded records. Each association macro prepends its own branch and
      # delegates the rest via `previous_def`.
      def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
        raise ArgumentError.new("includes() cannot preload '#{assoc_name}' on #{self.name} (unknown association)")
      end

      # Symbol-form `joins(:assoc)` fragment for one association, or nil when
      # unknown (each association macro prepends its branch via previous_def).
      def self.__saci_join_sql(assoc_name : String) : String?
        nil
      end

      # Resets a `counter_cache` column for one `has_many` association.
      # Returns true when handled, false to delegate via `previous_def`.
      def self.__saci_reset_counter(id : Value, assoc_name : String) : Bool
        false
      end

      def __saci_apply_defaults : Nil
      end

      @new_record : Bool = true
      @destroyed : Bool = false
      # Errors, extra columns, dirty snapshots and strict loading.
      @__saci_state : RecordState? = nil
      # Eager-loaded associations (`includes`), keyed by association name.
      @__saci_assoc_cache : AssocCache? = nil

      private def write_state : RecordState
        @__saci_state ||= RecordState.new
      end

      private def dirty_changes : Hash(String, Array(Value))?
        @__saci_state.try(&.dirty_changes)
      end

      private def previous_changes_map : Hash(String, Array(Value))?
        @__saci_state.try(&.previous_changes)
      end

      def __saci_validation_context : Symbol
        @__saci_state.try(&.validation_context) || :create
      end

      def initialize
        __saci_ensure_column_types
        __saci_apply_defaults
        __saci_dirty_reset!
        __saci_sti_assign_type
      end

      def initialize(attrs : NamedTuple)
        __saci_ensure_column_types
        __saci_apply_defaults
        __saci_dirty_reset!
        __saci_sti_assign_type
        assign(attrs)
      end

      def initialize(**attrs : Object)
        __saci_ensure_column_types
        __saci_apply_defaults
        __saci_dirty_reset!
        __saci_sti_assign_type
        assign(attrs)
      end

      # STI subclasses stamp their class name into the inheritance column
      # (a change, so the INSERT writes it). The base class leaves it nil.
      private def __saci_sti_assign_type : Nil
        return unless self.class.__saci_sti_child?
        return unless col = self.class.__saci_inheritance_column
        __saci_set_attr(col, self.class.sti_name) if __saci_get_attr(col).nil?
      end

      def assign(attrs : NamedTuple) : Nil
        attrs.each do |key, value|
          if value.is_a?(Saci::Record::Value)
            next if __saci_set_attr(key.to_s, value)
          elsif Saci::Record.registered_value?(value)
            next if __saci_set_attr(key.to_s, Saci::Record.to_value(value, self.class.__saci_adapter))
          end
          # Nested attributes (`comments_attributes: [...]`) are not part of
          # the `Value` union; the generated setter hook handles them.
          next if __saci_set_nested_attributes(key.to_s, value)
          raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
        end
      end

      def assign(**attrs : Object) : Nil
        assign(attrs)
      end

      def new_record? : Bool
        @new_record
      end

      def persisted? : Bool
        !@new_record && !@destroyed
      end

      def destroyed? : Bool
        @destroyed
      end

      def errors : Errors
        state = write_state
        state.errors ||= Errors.new
      end

      # Raw-SQL `select` expressions (`SELECT COUNT(*) AS n`) are readable
      # here (model columns take precedence when names collide).
      def read_attribute(name : String | Symbol) : Value
        key = name.to_s
        if state = @__saci_state
          if extra = state.extra
            if extra.has_key?(key)
              return extra[key]
            end
          end
        end
        __saci_get_attr(key)
      end

      # Shorthand for `read_attribute`.
      def [](name : String | Symbol) : Value
        read_attribute(name)
      end

      # Stores one raw-`select` extra column (called by `Query#to_a`).
      def __saci_push_extra(name : String, value : Value) : Nil
        state = write_state
        (state.extra ||= {} of String => Value)[name] = value
      end

      # Eager-loaded association cache (used by association getters).
      def __saci_assoc_cache : AssocCache
        @__saci_assoc_cache ||= AssocCache.new
      end

      # Assigns one eager-loaded association (called by preloaders).
      def __saci_set_assoc(key : String, value : Base | Array(Base) | Nil) : Nil
        __saci_assoc_cache[key] = value
      end

      # Caches a missing association as nil, remembering the foreign key or
      # polymorphic identity it was missing for.
      def __saci_set_assoc_nil(key : String, identity : Value? = nil) : Nil
        cache = __saci_assoc_cache
        cache[key] = nil
        cache.set_nil_identity(key, identity) unless identity.nil?
      end

      def save : Bool
        __saci_check_writable!
        return false unless valid?
        __saci_persist_record
      end

      def save! : self
        unless save
          raise RecordNotSaved.new("Failed to save the record: a callback halted the save") if @__saci_halted
          raise RecordInvalid.new(errors)
        end
        self
      end

      # True when the last `save` or `destroy` was halted by a callback
      # (`throw_abort`, or an `around_*` callback that did not yield).
      def halted? : Bool
        @__saci_halted
      end

      # Persists the record without running validations (callbacks and
      # timestamp maintenance still run). Used by `update_attribute`,
      # `increment!`, `decrement!` and `toggle!` (G294).
      #
      # When an association has `autosave: true` or nested attributes have
      # pending children (G19/G240), the owner write and the child writes
      # share one transaction. `belongs_to` children are written before the
      # owner, `has_many`/`has_one` children after it (they need the owner's
      # generated primary key).
      #
      # Callback order (Rails): `before_save`, `around_save`,
      # `before_create`/`before_update`, `around_create`/`around_update`,
      # the write, `after_create`/`after_update`, the rest of `around_save`,
      # `after_save`, then `after_commit`. `throw_abort` in a `before_*` or
      # `around_*` callback (before it yields), or an `around_*` callback
      # that never yields, halts the save: nothing is written and the
      # method returns false.
      private def __saci_persist_record : Bool
        __saci_check_writable!
        @__saci_halted = false
        was_new = new_record?
        written = false
        begin
          __saci_before_save
          __saci_around_save do
            if was_new
              __saci_before_create
              __saci_around_create do
                __saci_write_record(was_new)
                written = true
              end
              __saci_after_create if written
            else
              __saci_before_update
              __saci_around_update do
                __saci_write_record(was_new)
                written = true
              end
              __saci_after_update if written
            end
          end
        rescue ex : CallbackAbort
          raise ex if written
          @__saci_halted = true
          return false
        end
        unless written
          @__saci_halted = true
          return false
        end
        __saci_after_save
        __saci_fire_after_commit(was_new ? :create : :update)
        true
      end

      # The write itself: timestamps, the INSERT/UPDATE and autosaved
      # associations, then the dirty-state commit (so `after_*` callbacks
      # can read `saved_changes`).
      private def __saci_write_record(was_new : Bool) : Nil
        touch_timestamps
        # Baseline for `previous_changes`: dirty changes captured after
        # before_* callbacks/timestamps. DB-generated writes during the SQL
        # step track into the same map.
        pre_changes = __saci_changes_reference
        begin
          if __saci_assoc_writes_pending?
            conn = self.class.connection
            Record.transaction_on(conn) do |_tx|
              __saci_assoc_write_before
              was_new ? insert_record : update_record
              __saci_assoc_write_after
            end
          else
            __saci_assoc_write_before
            was_new ? insert_record : update_record
            __saci_assoc_write_after
          end
        rescue ex
          # A failed child write rolls the owner INSERT back; restore the
          # in-memory new-record flag so a retry behaves like Rails.
          @new_record = true if was_new && !@new_record
          raise ex
        end
        # Commit dirty state before after_* callbacks so they can read
        # `previous_changes` / `saved_changes` (ActiveModel semantics).
        __saci_dirty_commit!(pre_changes, was_new)
        self.__saci_reencrypt_columns = nil if self.class.__saci_encrypts?
      end

      def update(attrs : NamedTuple) : Bool
        assign(attrs)
        save
      end

      def update(**attrs : Object) : Bool
        update(attrs)
      end

      def update!(attrs : NamedTuple) : self
        assign(attrs)
        save!
      end

      def update!(**attrs : Object) : self
        update!(attrs)
      end

      # `update_columns(name: "x")` — writes the given columns directly,
      # skipping validations and callbacks (like Rails). Timestamps are not
      # touched. Raises on new records, unknown attributes and primary keys.
      def update_columns(attrs : NamedTuple) : Bool
        raise RecordNotSaved.new("Cannot update_columns on a new #{self.class} record") if new_record?
        return true if attrs.empty?
        pairs = [] of Tuple(String, Value)
        attrs.each do |k, v|
          key = k.to_s
          unless self.class.__saci_column_names.any? { |(n, _)| n == key }
            raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
          end
          if key == self.class.__saci_primary_key
            raise ArgumentError.new("update_columns cannot update the primary key '#{key}'")
          end
          pairs << {key, Saci::Record.to_value(v, self.class.__saci_adapter)}
        end
        return true if pairs.empty?
        __saci_update_pairs(pairs)
      end

      def update_columns(**attrs : Object) : Bool
        update_columns(attrs)
      end

      def update_columns : Bool
        true
      end

      # Rails `update_attribute(name, value)`: assigns one attribute and
      # saves, skipping validations while running the normal callbacks and
      # timestamp maintenance (G294).
      def update_attribute(name : String | Symbol, value : Saci::Record::Value) : Bool
        key = name.to_s
        unless self.class.__saci_column_names.any? { |(n, _)| n == key }
          raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
        end
        __saci_set_attr(key, value)
        __saci_persist_record
      end

      # Rails `update_column(name, value)`: writes one column directly to
      # the database, skipping validations and callbacks. The in-memory
      # attribute and its dirty snapshot are updated to match the database
      # (the column is clean afterwards). Raises on new records and the
      # primary key.
      def update_column(name : String | Symbol, value : Saci::Record::Value) : Bool
        key = name.to_s
        raise RecordNotSaved.new("Cannot update_column on a new #{self.class} record") if new_record?
        raise RecordNotSaved.new("Cannot update_column on a destroyed #{self.class} record") if destroyed?
        unless self.class.__saci_column_names.any? { |(n, _)| n == key }
          raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
        end
        if key == self.class.__saci_primary_key
          raise ArgumentError.new("update_column cannot update the primary key '#{key}'")
        end
        __saci_update_pairs([{key, value}])
      end

      # `increment!(:views, 2)` — adds to a numeric column and persists.
      # Validations are skipped; callbacks and timestamps run (unlike
      # Rails' counter helpers, which write only the counter column).
      # Returns self.
      def increment!(attribute : String | Symbol, by : Int = 1) : self
        __saci_adjust_counter(attribute, by.to_i64)
        self
      end

      # `decrement!(:stock)` — subtracts from a numeric column and persists.
      def decrement!(attribute : String | Symbol, by : Int = 1) : self
        __saci_adjust_counter(attribute, -by.to_i64)
        self
      end

      private def __saci_adjust_counter(attribute : String | Symbol, delta : Int64) : Nil
        key = attribute.to_s
        unless self.class.__saci_column_names.any? { |(n, _)| n == key }
          raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
        end
        old = __saci_get_attr(key)
        new_value : Value = case old
        when Nil        then delta
        when BigDecimal then old + BigDecimal.new(delta)
        when Int16      then (old.to_i64 + delta).to_i16
        when Int32      then (old.to_i64 + delta).to_i32
        when Int64      then old + delta
        when Float32    then (old.to_f64 + delta).to_f32
        when Float64    then old + delta.to_f64
        else
          raise ArgumentError.new("increment!/decrement! requires a numeric attribute '#{key}' (got #{old.class})")
        end
        __saci_set_attr(key, new_value)
        __saci_persist_record
      end

      # `toggle!(:admin)` — flips a boolean column (nil => true) and saves.
      def toggle!(attribute : String | Symbol) : self
        key = attribute.to_s
        unless self.class.__saci_column_names.any? { |(n, _)| n == key }
          raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
        end
        old = __saci_get_attr(key)
        __saci_set_attr(key, !(old.is_a?(Bool) && old))
        __saci_persist_record
        self
      end

      # Rails `destroy!`: like `destroy` but raises `RecordNotDestroyed`
      # instead of returning false.
      def destroy! : self
        destroy || raise RecordNotDestroyed.new("Failed to destroy #{self.class}##{__saci_get_attr(self.class.__saci_primary_key)}")
        self
      end

      # `touch` — sets `updated_at` (plus any given columns) to now and
      # persists, skipping validations and callbacks. Returns `false` for
      # new records.
      def touch : Bool
        __saci_touch([] of String)
      end

      def touch(*cols : String | Symbol) : Bool
        __saci_touch(cols.to_a.map(&.to_s))
      end

      private def __saci_touch(keys : Array(String)) : Bool
        return false if new_record?
        __saci_check_writable!
        # G238: `Saci::Record.no_touching { ... }` suppresses timestamp bumps.
        return true if Saci::Record.no_touching?
        now = Time.utc
        pairs = [] of Tuple(String, Value)
        if self.class.__saci_timestamps?
          pairs << {"updated_at", now}
        end
        keys.each do |key|
          unless self.class.__saci_column_names.any? { |(n, _)| n == key }
            raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self.class}")
          end
          pairs << {key, now} unless key == "updated_at"
        end
        return true if pairs.empty?
        __saci_update_pairs(pairs)
      end

      private def cached_write_sql(key : String, & : -> String) : String
        unless Saci::Record.sql_cache_enabled
          return yield
        end
        cache = self.class.__saci_sql_cache
        if sql = cache.fetch(key)
          return sql
        end
        sql = yield
        cache.store(key, sql)
        sql
      end

      private def cached_write_sql(key : SqlCache::WriteKey, & : -> String) : String
        unless Saci::Record.sql_cache_enabled
          return yield
        end
        cache = self.class.__saci_sql_cache
        if sql = cache.fetch_write(key)
          return sql
        end
        sql = yield
        cache.store_write(key, sql)
        sql
      end

      # Direct column write shared by `update_columns` and `touch`.
      # Pairs carry native values (encoded per adapter for SQL only, so
      # in-memory attributes keep their declared types).
      private def __saci_update_pairs(pairs : Array(Tuple(String, Value))) : Bool
        __saci_check_writable!
        pk = self.class.__saci_primary_key
        pk_val = __saci_get_attr(pk)
        raise RecordNotSaved.new("Cannot update #{self.class} without primary key") if pk_val.nil?
        __saci_tenant_check_update!(pairs)
        conn = self.class.connection
        ad = Record.adapter_of(conn)
        key = String.build do |io|
          io << 'P' << Record.adapter_cache_code(ad) << pk.bytesize << ':' << pk
          io << pairs.size << ';'
          pairs.each { |(n, _)| io << n.bytesize << ':' << n << ';' }
        end
        sql = cached_write_sql(key) do
          cap = 7 + Record.quoted_identifier_size(self.class.table_name, ad) + 5 + 7 + Record.quoted_identifier_size(pk, ad) + 4
          pairs.each_with_index do |(n, _), i|
            cap += (i > 0 ? 2 : 0) + Record.quoted_identifier_size(n, ad) + 4
          end
          String.build(cap) do |io|
            io << "UPDATE "
            Record.quote_into(io, self.class.table_name, ad)
            io << " SET "
            first = true
            pairs.each do |(n, _)|
              io << ", " unless first
              first = false
              Record.quote_into(io, n, ad)
              io << " = ?"
            end
            io << " WHERE "
            Record.quote_into(io, pk, ad)
            io << " = ?"
          end
        end
        vals = Array(Value).new(pairs.size + 1)
        pairs.each do |(n, v)|
          vals << Record.to_db(self.class.__saci_encode_column(n, v), ad)
        end
        vals << Record.to_db(pk_val, ad)
        Record.exec_compat(conn, sql, vals)
        pairs.each do |(n, v)|
          __saci_set_attr(n, v)
          # Direct writes bypass validations/callbacks but the database is
          # now in sync: reflect the new value in the dirty snapshot.
          __saci_mark_attribute_clean(n)
        end
        true
      end

      def destroy : Bool
        __saci_check_writable!
        return false if new_record? || destroyed?
        pk = self.class.__saci_primary_key
        pk_val = __saci_get_attr(pk)
        return false if pk_val.nil?
        # `before_destroy` runs before `dependent:` cleanup, so a
        # `throw_abort` there leaves the children in place.
        @__saci_halted = false
        deleted = false
        begin
          __saci_before_destroy
          __saci_around_destroy do
            __saci_run_dependents
            conn = self.class.connection
            ad = Record.adapter_of(conn)
            key = String.build do |io|
              io << 'D' << Record.adapter_cache_code(ad) << pk.bytesize << ':' << pk
            end
            sql = cached_write_sql(key) do
              "DELETE FROM #{Record.quote(self.class.table_name, ad)} WHERE #{Record.quote(pk, ad)} = ?"
            end
            Record.exec_compat(conn, sql, [Record.to_db(pk_val, ad)] of Value)
            @destroyed = true
            deleted = true
          end
        rescue ex : CallbackAbort
          raise ex if deleted
          @__saci_halted = true
          return false
        end
        unless deleted
          @__saci_halted = true
          return false
        end
        __saci_after_destroy
        __saci_fire_after_commit(:destroy)
        true
      end

      def reload : self
        pk = self.class.__saci_primary_key
        fresh = self.class.unscoped { self.class.find(__saci_get_attr(pk).as(Value)) }
        self.class.__saci_column_names.each do |(name, _)|
          __saci_set_attr(name, fresh.__saci_get_attr(name))
        end
        @new_record = false
        @destroyed = false
        self.__saci_reencrypt_columns = fresh.__saci_reencrypt_columns if self.class.__saci_encrypts?
        __saci_dirty_reset!
        @__saci_assoc_cache.try(&.clear)
        self
      end

      def valid?(context : Symbol? = nil) : Bool
        errors.clear
        write_state.validation_context = context || (new_record? ? :create : :update)
        @__saci_halted = false
        begin
          __saci_before_validation
          if __saci_validation_context == :create
            __saci_before_validation_on_create
          else
            __saci_before_validation_on_update
          end
        rescue CallbackAbort
          # `throw_abort` in before_validation: invalid, no validators run.
          @__saci_halted = true
          return false
        end
        run_validations(errors)
        __saci_assoc_validate(errors)
        errors.empty?
      end

      # Fires `after_commit` chains immediately, or defers them to the
      # outermost transaction's commit (discarded on rollback) — Rails
      # `after_commit` semantics.
      #
      # *action* is `:create`, `:update` or `:destroy` and picks the
      # `after_commit on:` chain that runs after the unconditional one.
      private def __saci_fire_after_commit(action : Symbol) : Nil
        conn = self.class.connection
        if conn.is_a?(DB::Connection)
          if db = Record.tx_database_for(conn)
            Record.defer_after_commit(db) { __saci_run_after_commit(action) }
            return
          end
        end
        __saci_run_after_commit(action)
      end

      private def __saci_run_after_commit(action : Symbol) : Nil
        __saci_after_commit
        case action
        when :create then __saci_after_create_commit
        when :update then __saci_after_update_commit
        else              __saci_after_destroy_commit
        end
      end

      private def touch_timestamps : Nil
        return unless self.class.__saci_timestamps?
        now = Time.utc
        if new_record?
          # G299: preserve explicitly assigned timestamps on create; only
          # fill missing/nil values (Rails behavior).
          __saci_set_attr("created_at", now) if __saci_get_attr("created_at").nil?
          __saci_set_attr("updated_at", now) if __saci_get_attr("updated_at").nil?
        else
          # On update, bump updated_at unless the caller assigned it
          # during this save (explicit assignment wins).
          unless @__saci_assigned_updated_at
            __saci_set_attr("updated_at", now)
          end
        end
      end

      private def insert_record : Nil
        pk = self.class.__saci_primary_key
        pk_type = self.class.__saci_column_type(pk) || "Int64"
        conn = self.class.connection
        ad = Record.adapter_of(conn)
        if pk_type == "UUID" && ad != :postgres && __saci_get_attr(pk).nil?
          __saci_set_attr(pk, UUID.v4)
        end
        pk_val = __saci_get_attr(pk)
        # Optimistic locking (G20): a new record starts at version 0 unless
        # the caller assigned one explicitly.
        if __saci_lock_column && __saci_get_attr("lock_version").nil?
          __saci_set_attr("lock_version", 0)
        end
        cols = self.class.__saci_column_names
        if cols.size > 128
          insert_record_legacy
          return
        end
        mask_lo = 0_u64
        mask_hi = 0_u64
        count = 0
        i = 0
        cols.each do |(n, _)|
          selected = n == pk ? !pk_val.nil? : !__saci_get_attr(n).nil?
          if selected
            count += 1
            if i < 64
              mask_lo |= 1_u64 << i
            else
              mask_hi |= 1_u64 << (i - 64)
            end
          end
          i += 1
        end
        shape = SqlCache::WriteKey.new('I', Record.adapter_cache_code(ad), mask_lo, mask_hi)
        sql = cached_write_sql(shape) do
          build_insert_sql(ad, pk, cols, mask_lo, mask_hi, count)
        end
        if count == 0
          if ad == :postgres
            new_id : Value = nil
            Record.query_compat(conn, sql) do |rs|
              rs.each { new_id = Record.read_typed(rs, pk_type, ad) }
            end
            __saci_set_attr(pk, new_id) if pk_val.nil?
          else
            res = Record.exec_compat(conn, sql)
            __saci_set_attr(pk, res.last_insert_id) if pk_val.nil?
          end
        else
          values = Array(Value).new(count)
          i = 0
          cols.each do |(n, _)|
            selected = i < 64 ? (mask_lo & (1_u64 << i)) != 0 : (mask_hi & (1_u64 << (i - 64))) != 0
            if selected
              values << Record.to_db(self.class.__saci_encode_column(n, __saci_get_attr(n)), ad)
            end
            i += 1
          end
          if ad == :postgres
            new_id = nil
            Record.query_compat(conn, sql, values) do |rs|
              rs.each { new_id = Record.read_typed(rs, pk_type, ad) }
            end
            __saci_set_attr(pk, new_id) if pk_val.nil?
          else
            res = Record.exec_compat(conn, sql, values)
            __saci_set_attr(pk, res.last_insert_id) if pk_val.nil?
          end
        end
        @new_record = false
      end

      private def build_insert_sql(ad : Adapter, pk : String, cols : Array(Tuple(String, String)), mask_lo : UInt64, mask_hi : UInt64, count : Int32) : String
        if count == 0
          table = Record.quote(self.class.table_name, ad)
          if ad == :postgres
            return "INSERT INTO #{table} DEFAULT VALUES RETURNING #{Record.quote(pk, ad)}"
          elsif ad == :mysql
            return "INSERT INTO #{table} () VALUES ()"
          else
            return "INSERT INTO #{table} DEFAULT VALUES"
          end
        end
        String.build do |io|
          io << "INSERT INTO "
          Record.quote_into(io, self.class.table_name, ad)
          io << " ("
          first = true
          i = 0
          cols.each do |(n, _)|
            selected = i < 64 ? (mask_lo & (1_u64 << i)) != 0 : (mask_hi & (1_u64 << (i - 64))) != 0
            if selected
              io << ", " unless first
              first = false
              Record.quote_into(io, n, ad)
            end
            i += 1
          end
          io << ") VALUES ("
          j = 0
          while j < count
            io << ", " if j > 0
            io << '?'
            j += 1
          end
          io << ')'
          if ad == :postgres
            io << " RETURNING "
            Record.quote_into(io, pk, ad)
          end
        end
      end

      private def update_record : Nil
        pk = self.class.__saci_primary_key
        pk_val = __saci_get_attr(pk)
        raise RecordNotSaved.new("Cannot update #{self.class} without primary key") if pk_val.nil?
        conn = self.class.connection
        ad = Record.adapter_of(conn)
        lock_col = __saci_lock_column
        lock_val = lock_col ? __saci_get_attr(lock_col) : nil
        if lock_col && lock_val.nil?
          raise StaleObjectError.new("#{self.class} has a nil #{lock_col}; cannot update with optimistic locking")
        end
        # Partial UPDATE: only dirty columns are sent to the database, plus
        # encrypted columns still sealed with a rotated previous key.
        changed = dirty_changes
        reencrypt = __saci_reencrypt_columns
        cols = self.class.__saci_column_names
        if cols.size > 128
          update_record_legacy
          return
        end
        mask_lo = 0_u64
        mask_hi = 0_u64
        count = 0
        i = 0
        cols.each do |(n, _)|
          if n != pk && n != lock_col
            if (changed && changed.has_key?(n)) || (reencrypt && reencrypt.includes?(n))
              count += 1
              if i < 64
                mask_lo |= 1_u64 << i
              else
                mask_hi |= 1_u64 << (i - 64)
              end
            end
          end
          i += 1
        end
        return if count == 0 && lock_col.nil?
        shape = SqlCache::WriteKey.new('U', Record.adapter_cache_code(ad), mask_lo, mask_hi)
        sql = cached_write_sql(shape) do
          build_update_sql(ad, pk, lock_col, cols, mask_lo, mask_hi, count)
        end
        values = Array(Value).new(count + (lock_col ? 2 : 0) + 1)
        i = 0
        cols.each do |(n, _)|
          selected = i < 64 ? (mask_lo & (1_u64 << i)) != 0 : (mask_hi & (1_u64 << (i - 64))) != 0
          if selected
            values << Record.to_db(self.class.__saci_encode_column(n, __saci_get_attr(n)), ad)
          end
          i += 1
        end
        if lock_col
          new_lock = (Record.to_i64(lock_val) || 0_i64) + 1
          values << new_lock
        end
        values << Record.to_db(pk_val, ad)
        values << Record.to_db(lock_val, ad) if lock_col
        res = Record.exec_compat(conn, sql, values)
        if lock_col
          if res.rows_affected == 0
            raise StaleObjectError.new("Attempted to update a stale object: #{self.class}##{pk_val}")
          end
          # Reflect the bumped version in memory; the dirty commit after the
          # write records it in `previous_changes` like any other attribute.
          __saci_set_attr(lock_col, (Record.to_i64(lock_val) || 0_i64) + 1)
        end
      end

      private def build_update_sql(ad : Adapter, pk : String, lock_col : String?, cols : Array(Tuple(String, String)), mask_lo : UInt64, mask_hi : UInt64, count : Int32) : String
        String.build do |io|
          io << "UPDATE "
          Record.quote_into(io, self.class.table_name, ad)
          io << " SET "
          first = true
          i = 0
          cols.each do |(n, _)|
            selected = i < 64 ? (mask_lo & (1_u64 << i)) != 0 : (mask_hi & (1_u64 << (i - 64))) != 0
            if selected
              io << ", " unless first
              first = false
              Record.quote_into(io, n, ad)
              io << " = ?"
            end
            i += 1
          end
          if lc = lock_col
            io << ", " unless first
            Record.quote_into(io, lc, ad)
            io << " = ?"
          end
          io << " WHERE "
          Record.quote_into(io, pk, ad)
          io << " = ?"
          if lc = lock_col
            io << " AND "
            Record.quote_into(io, lc, ad)
            io << " = ?"
          end
        end
      end

      private def insert_record_legacy : Nil
        pk = self.class.__saci_primary_key
        pk_type = self.class.__saci_column_type(pk) || "Int64"
        conn = self.class.connection
        ad = Record.adapter_of(conn)
        if pk_type == "UUID" && ad != :postgres && __saci_get_attr(pk).nil?
          __saci_set_attr(pk, UUID.v4)
        end
        pk_val = __saci_get_attr(pk)
        # Optimistic locking (G20): a new record starts at version 0 unless
        # the caller assigned one explicitly.
        if __saci_lock_column && __saci_get_attr("lock_version").nil?
          __saci_set_attr("lock_version", 0)
        end
        cols = self.class.__saci_column_names
        # Skip the nil primary key (autoincrement) and nil-valued columns so
        # DB-level DEFAULTs apply — Rails inserts only set attributes.
        use_cols = cols.reject do |(n, _)|
          (n == pk && pk_val.nil?) || (n != pk && __saci_get_attr(n).nil?)
        end
        key = String.build do |io|
          io << 'I' << Record.adapter_cache_code(ad) << pk.bytesize << ':' << pk
          io << use_cols.size << ';'
          use_cols.each { |(n, _)| io << n.bytesize << ':' << n << ';' }
        end
        sql = cached_write_sql(key) do
          table = Record.quote(self.class.table_name, ad)
          if use_cols.empty?
            if ad == :postgres
              "INSERT INTO #{table} DEFAULT VALUES RETURNING #{Record.quote(pk, ad)}"
            elsif ad == :mysql
              "INSERT INTO #{table} () VALUES ()"
            else
              "INSERT INTO #{table} DEFAULT VALUES"
            end
          else
            names = use_cols.map { |(n, _)| Record.quote(n, ad) }
            placeholders = use_cols.map { "?" }.join(", ")
            if ad == :postgres
              "INSERT INTO #{table} (#{names.join(", ")}) VALUES (#{placeholders}) RETURNING #{Record.quote(pk, ad)}"
            else
              "INSERT INTO #{table} (#{names.join(", ")}) VALUES (#{placeholders})"
            end
          end
        end
        if use_cols.empty?
          if ad == :postgres
            new_id : Value = nil
            Record.query_compat(conn, sql) do |rs|
              rs.each { new_id = Record.read_typed(rs, pk_type, ad) }
            end
            __saci_set_attr(pk, new_id) if pk_val.nil?
          else
            # NOTE: the id is read from the insert's own ExecResult (same
            # pooled connection) — never via a separate query. MySQL has no
            # `DEFAULT VALUES` syntax (`INSERT INTO t () VALUES ()` instead).
            res = Record.exec_compat(conn, sql)
            if pk_val.nil?
              __saci_set_attr(pk, res.last_insert_id)
            end
          end
        else
          values = use_cols.map { |(n, _)| Record.to_db(self.class.__saci_encode_column(n, __saci_get_attr(n)), ad) }
          if ad == :postgres
            # crystal-pg has no `last_insert_id` — RETURNING instead.
            new_id = nil
            Record.query_compat(conn, sql, values) do |rs|
              rs.each { new_id = Record.read_typed(rs, pk_type, ad) }
            end
            __saci_set_attr(pk, new_id) if pk_val.nil?
          else
            res = Record.exec_compat(conn, sql, values)
            if pk_val.nil?
              __saci_set_attr(pk, res.last_insert_id)
            end
          end
        end
        @new_record = false
      end

      private def update_record_legacy : Nil
        pk = self.class.__saci_primary_key
        pk_val = __saci_get_attr(pk)
        raise RecordNotSaved.new("Cannot update #{self.class} without primary key") if pk_val.nil?
        conn = self.class.connection
        ad = Record.adapter_of(conn)
        lock_col = __saci_lock_column
        lock_val = lock_col ? __saci_get_attr(lock_col) : nil
        if lock_col && lock_val.nil?
          raise StaleObjectError.new("#{self.class} has a nil #{lock_col}; cannot update with optimistic locking")
        end
        # Partial UPDATE: only dirty columns are sent to the database, plus
        # encrypted columns still sealed with a rotated previous key.
        changed = dirty_changes
        reencrypt = __saci_reencrypt_columns
        update_cols = [] of String
        self.class.__saci_column_names.each do |(n, _)|
          next if n == pk || n == lock_col
          update_cols << n if (changed && changed.has_key?(n)) || (reencrypt && reencrypt.includes?(n))
        end
        return if update_cols.empty? && lock_col.nil?
        key = String.build do |io|
          io << 'U' << Record.adapter_cache_code(ad) << pk.bytesize << ':' << pk
          if lc = lock_col
            io << 'L' << lc.bytesize << ':' << lc
          else
            io << 'N'
          end
          io << update_cols.size << ';'
          update_cols.each { |n| io << n.bytesize << ':' << n << ';' }
        end
        sql = cached_write_sql(key) do
          cap = 7 + Record.quoted_identifier_size(self.class.table_name, ad) + 5 + 7 + Record.quoted_identifier_size(pk, ad) + 4
          update_cols.each_with_index do |n, i|
            cap += (i > 0 ? 2 : 0) + Record.quoted_identifier_size(n, ad) + 4
          end
          if lc = lock_col
            cap += (update_cols.empty? ? 0 : 2) + Record.quoted_identifier_size(lc, ad) + 4
            cap += 5 + Record.quoted_identifier_size(lc, ad) + 4
          end
          String.build(cap) do |io|
            io << "UPDATE "
            Record.quote_into(io, self.class.table_name, ad)
            io << " SET "
            first = true
            update_cols.each do |n|
              io << ", " unless first
              first = false
              Record.quote_into(io, n, ad)
              io << " = ?"
            end
            if lc = lock_col
              io << ", " unless first
              Record.quote_into(io, lc, ad)
              io << " = ?"
            end
            io << " WHERE "
            Record.quote_into(io, pk, ad)
            io << " = ?"
            if lc = lock_col
              io << " AND "
              Record.quote_into(io, lc, ad)
              io << " = ?"
            end
          end
        end
        values = Array(Value).new(update_cols.size + 2)
        update_cols.each do |n|
          values << Record.to_db(self.class.__saci_encode_column(n, __saci_get_attr(n)), ad)
        end
        if lock_col
          new_lock = (Record.to_i64(lock_val) || 0_i64) + 1
          values << new_lock
        end
        values << Record.to_db(pk_val, ad)
        values << Record.to_db(lock_val, ad) if lock_col
        res = Record.exec_compat(conn, sql, values)
        if lock_col
          if res.rows_affected == 0
            raise StaleObjectError.new("Attempted to update a stale object: #{self.class}##{pk_val}")
          end
          # Reflect the bumped version in memory; the dirty commit after the
          # write records it in `previous_changes` like any other attribute.
          __saci_set_attr(lock_col, (Record.to_i64(lock_val) || 0_i64) + 1)
        end
      end

      # Name of the optimistic-locking column, or nil when the model does not
      # declare one (`column lock_version : Int32`). G20.
      private def __saci_lock_column : String?
        self.class.__saci_column_names.each do |(n, _)|
          return n if n == "lock_version"
        end
        nil
      end

      def self.load_row(rs : DB::ResultSet, adapter : Adapter = :sqlite) : self
        obj = new
        obj.__saci_begin_load!
        __saci_column_names.each do |(col_name, col_type)|
          obj.__saci_set_attr(col_name, Record.read_typed(rs, col_type, adapter))
        end
        obj.__saci_decrypt_loaded!
        obj.__saci_mark_persisted!
        obj
      end

      def __saci_mark_persisted! : Nil
        @new_record = false
        # Loaded records start clean and have no `previous_changes`
        # (a fresh instance fetched from the database, not a save).
        __saci_dirty_reset!
      end

      def self.all : Query(self)
        __saci_apply_default_scope(__saci_base_query)
      end

      # The query without this model's `default_scope` (Rails `unscoped`).
      def self.unscoped : Query(self)
        __saci_base_query
      end

      # The starting relation for every query on the model, before any
      # `default_scope`. Conditions that `unscoped` must keep belong here:
      # STI subclasses add `type IN (<class and its subclasses>)`.
      def self.__saci_base_query : Query(self)
        query = Query(self).new(self)
        return query unless __saci_sti_child?
        return query unless col = __saci_inheritance_column
        names = sti_names
        ad = Record.adapter_of(connection)
        column = "#{Record.quote(table_name, ad)}.#{Record.quote(col, ad)}"
        if names.size == 1
          query.where("#{column} = ?", names.first)
        else
          query.where("#{column} IN (#{Array(String).new(names.size, "?").join(", ")})", names.map(&.as(Value)))
        end
      end

      # `Post.unscoped { Post.find(id) }` — inside the block (and on the
      # current fiber only), queries on this model skip its `default_scope`.
      # Other models keep theirs. Returns the block's value.
      def self.unscoped(&block : -> T) : T forall T
        Saci::Record.without_default_scope(self.name) { block.call }
      end

      # The whole table, without the STI type filter (uniqueness checks
      # cover every row, like Rails' `base_class`). Rows load as `self`
      # whatever their `type`, so use it for `exists?`/`count`, not to
      # hand records to app code.
      def self.__saci_table_query : Query(self)
        Query(self).new(self).__saci_without_sti_dispatch
      end

      # Default-scope chain: the identity here, extended by `default_scope`
      # (parents first, then each `default_scope` in declaration order).
      def self.__saci_apply_default_scope(q)
        q
      end

      # Rails `default_scope`: conditions (or order, etc.) applied to every
      # query on the model, including `find`, `count`, `where` chains and
      # association queries.
      #
      # ```
      # class Post < ApplicationRecord
      #   default_scope { where(deleted_at: nil) }
      #   default_scope { order(created_at: :desc) }
      # end
      #
      # Post.unscoped.count # every row
      # Post.unscoped { Post.find(id) }
      # Post.all.unscope(:where) # drops the conditions, keeps the order
      # ```
      #
      # The block runs with the query as its default receiver, like a
      # `scope` body; it must not call `all` (that would recurse). Several
      # `default_scope`s combine, and subclasses inherit them. Unlike
      # Rails, `new` does not copy the scope's `where` values into the new
      # record. Uniqueness validations and `reload` ignore the default
      # scope.
      macro default_scope(&block)
        {% unless block %}
          {% raise "default_scope needs a block: default_scope { where(...) }" %}
        {% end %}
        def self.__saci_has_default_scope? : Bool
          true
        end

        def self.__saci_apply_default_scope(q)
          __saci_q = previous_def(q)
          return __saci_q if Saci::Record.default_scope_skipped?(self.name)
          __saci_r = __saci_q.__saci_within_scope do
            {{block.body}}
          end
          __saci_r || __saci_q
        end
      end

      # Rails `scope`: a named, chainable query.
      #
      # ```
      # class Post < ApplicationRecord
      #   scope :published, -> { where(published: true) }
      #   scope :recent, -> { order(created_at: :desc).limit(10) }
      #   scope :by_author, ->(id : Int64) { where(author_id: id) }
      # end
      #
      # Post.published.recent
      # Post.where(draft: false).by_author(user.id)
      # author.posts.published
      # ```
      #
      # The lambda runs with the current query as its default receiver, so
      # scopes compose with each other and with any `Query` method.
      # Arguments need type restrictions. A body that returns `nil`
      # returns the query unchanged (Rails returns `all`). A scope cannot
      # reuse the name of a `Query` method (`order`, `count`, ...).
      macro scope(name, body)
        {% unless body.is_a?(ProcLiteral) %}
          {% raise "scope :#{name.id} expects a lambda: scope :#{name.id}, -> { where(...) }" %}
        {% end %}
        {% sname = name.id %}
        {% for m in ::Saci::Record::Query.methods %}
          {% if m.name == sname && !m.annotation(::Saci::Record::ScopeForwarder) %}
            {% raise "scope :#{sname} would shadow Saci::Record::Query##{sname}; pick another name" %}
          {% end %}
        {% end %}

        def self.{{sname}}({{body.args.splat}}) : ::Saci::Record::Query(self)
          __saci_scope_{{sname}}(all{% for a in body.args %}, {{a.name.id}}{% end %})
        end

        def self.__saci_scope_{{sname}}(__saci_q : ::Saci::Record::Query(self){% for a in body.args %}, {{a}}{% end %}) : ::Saci::Record::Query(self)
          __saci_r = __saci_q.__saci_within_scope do
            {{body.body}}
          end
          __saci_r || __saci_q
        end

        class ::Saci::Record::Query(T)
          @[::Saci::Record::ScopeForwarder]
          def {{sname}}(*args, **opts) : ::Saci::Record::Query(T)
            T.__saci_scope_{{sname}}(self, *args, **opts)
          end
        end
      end

      # Bare query when no default_scope or STI filter needs to be applied,
      # so class-level chain entry points avoid allocating an intermediate
      # base relation before their first clause.
      private def self.__saci_bare_query : Query(self)?
        return nil if __saci_has_default_scope? || __saci_sti_child?
        Query(self).new(self)
      end

      def self.where(**conds : Object) : Query(self)
        if q = __saci_bare_query
          q.__saci_init_where(conds)
        else
          all.where(**conds)
        end
      end

      def self.where(sql : String, *args : Object) : Query(self)
        if q = __saci_bare_query
          q.__saci_init_where_sql(sql, *args)
        else
          all.where(sql, *args)
        end
      end

      def self.where(sql : String) : Query(self)
        if q = __saci_bare_query
          q.__saci_init_where_sql(sql)
        else
          all.where(sql)
        end
      end

      def self.where(sql : String, args : Array(Value)) : Query(self)
        if q = __saci_bare_query
          q.__saci_init_where_sql(sql, args)
        else
          all.where(sql, args)
        end
      end

      # :nodoc:
      def self.__saci_where_sql_owned(sql : String, args : Array(Value)) : Query(self)
        all.__saci_init_where_sql_owned(sql, args)
      end

      def self.order(field : Symbol | String, dir : Symbol = :asc) : Query(self)
        all.order(field, dir)
      end

      def self.order(**opts : Object) : Query(self)
        all.order(**opts)
      end

      def self.limit(n : Int) : Query(self)
        all.limit(n)
      end

      def self.offset(n : Int) : Query(self)
        all.offset(n)
      end

      def self.first : self?
        all.first
      end

      def self.count : Int64
        all.count
      end

      def self.exists?(**conds : Object) : Bool
        where(**conds).exists?
      end

      def self.exists?(sql : String, *args : Object) : Bool
        where(sql, *args).exists?
      end

      private def self.__saci_fast_lookup? : Bool
        !__saci_has_default_scope? && !__saci_sti? && __saci_tenant_column.nil?
      end

      # Direct single-row lookup by one equality column: reuses cached SQL
      # (keyed by adapter + column) and decodes one row without allocating a
      # Query relation or result array. Only called when no default scope,
      # STI or tenant filter applies.
      private def self.__saci_find_by_column(column : String, db_value : Value) : self?
        conn = connection
        ad = Record.adapter_of(conn)
        cache = __saci_sql_cache
        cache_enabled = Saci::Record.sql_cache_enabled
        key = SqlCache::ShapeKey.new('f', Record.adapter_cache_code(ad), 0_u8, nil, nil, nil,
          QueryExtras::EMPTY_STRINGS, QueryExtras::EMPTY_STRINGS, QueryExtras::EMPTY_STRINGS,
          QueryExtras::EMPTY_STRINGS, QueryExtras::EMPTY_STRINGS, QueryExtras::EMPTY_STRINGS,
          nil, nil, nil, nil, nil, column)
        if cache_enabled
          if cached = cache.fetch_shape(key)
            sql = cached
          else
            built = Query(self).new(self).__saci_where_eq(column, db_value)
            sql = built.__saci_find_sql(ad)
            cache.store_shape(key, sql)
          end
        else
          built = Query(self).new(self).__saci_where_eq(column, db_value)
          sql = built.__saci_find_sql(ad)
        end
        columns = __saci_column_names
        record = nil
        args = Fiber.current.__saci_record_lookup_args
        if args.nil?
          args = Array(Value).new(1)
          Fiber.current.__saci_record_lookup_args = args
        end
        if args.empty?
          args << db_value
        else
          args[0] = db_value
        end
        Record.query_compat(conn, sql, args) do |rs|
          if rs.move_next
            obj = new
            obj.__saci_begin_load!
            columns.each do |(name, t)|
              obj.__saci_set_attr(name, Record.read_typed(rs, t, ad))
            end
            obj.__saci_decrypt_loaded!
            obj.__saci_mark_persisted!
            record = obj
          end
        end
        if Record.load_events?
          loaded = [] of Saci::Record::Base
          if r = record
            loaded << r
          end
          Record.notify_records_loaded(self, loaded)
        end
        record
      end

      def self.find(id : Value) : self
        pk = __saci_primary_key
        ad = Record.adapter_of(connection)
        db_value = Record.to_db(__saci_coerce_column(pk, id, adapter: ad), ad)
        if __saci_fast_lookup?
          return __saci_find_by_column(pk, db_value) ||
            raise RecordNotFound.new("Couldn't find #{self.name} with '#{pk}'=#{id}")
        end
        all.__saci_where_eq(pk, db_value).first ||
          raise RecordNotFound.new("Couldn't find #{self.name} with '#{pk}'=#{id}")
      end

      # Like `find`, but returns nil instead of raising `RecordNotFound`.
      def self.find?(id : Value) : self?
        pk = __saci_primary_key
        ad = Record.adapter_of(connection)
        db_value = Record.to_db(__saci_coerce_column(pk, id, adapter: ad), ad)
        if __saci_fast_lookup?
          return __saci_find_by_column(pk, db_value)
        end
        all.__saci_where_eq(pk, db_value).first
      end

      def self.find_by(**conds : Object) : self?
        if __saci_fast_lookup? && conds.size == 1
          conds.each do |key, value|
            name = key.to_s
            unless value.nil? || value.is_a?(Array) || value.is_a?(Range) || __saci_blind_index_column(name)
              ad = Record.adapter_of(connection)
              db_value = Record.to_db(__saci_query_value(name, value, adapter: ad), ad)
              return __saci_find_by_column(name, db_value)
            end
          end
        end
        where(**conds).first
      end

      def self.find_by!(**conds : Object) : self
        if __saci_fast_lookup? && conds.size == 1
          conds.each do |key, value|
            name = key.to_s
            unless value.nil? || value.is_a?(Array) || value.is_a?(Range) || __saci_blind_index_column(name)
              ad = Record.adapter_of(connection)
              db_value = Record.to_db(__saci_query_value(name, value, adapter: ad), ad)
              return __saci_find_by_column(name, db_value) ||
                raise RecordNotFound.new("Couldn't find #{self.name}")
            end
          end
        end
        where(**conds).first! rescue raise RecordNotFound.new("Couldn't find #{self.name}")
      end

      def self.create(attrs : NamedTuple) : self
        obj = new(attrs)
        obj.save
        obj
      end

      def self.create(**attrs : Object) : self
        create(attrs)
      end

      def self.create!(attrs : NamedTuple) : self
        obj = new(attrs)
        obj.save!
        obj
      end

      def self.create!(**attrs : Object) : self
        create!(attrs)
      end

      def self.pluck(col : String | Symbol) : Array(Value)
        all.pluck(col)
      end

      def self.select(*cols : String | Symbol) : Query(self)
        all.select(*cols)
      end

      def self.distinct : Query(self)
        all.distinct
      end

      def self.group(*cols : String | Symbol) : GroupedQuery(self)
        all.group(*cols)
      end

      def self.joins(sql : String) : Query(self)
        all.joins(sql)
      end

      def self.joins(*names : Symbol) : Query(self)
        all.joins(*names)
      end

      def self.includes(*names : Symbol) : Query(self)
        all.includes(*names)
      end

      def self.includes(**nested) : Query(self)
        all.includes(**nested)
      end

      def self.sum(col : String | Symbol) : Float64
        all.sum(col)
      end

      def self.average(col : String | Symbol) : Float64?
        all.average(col)
      end

      def self.avg(col : String | Symbol) : Float64?
        all.avg(col)
      end

      def self.minimum(col : String | Symbol) : Value
        all.minimum(col)
      end

      def self.maximum(col : String | Symbol) : Value
        all.maximum(col)
      end

      def self.delete_all : Int64
        all.delete_all
      end

      # `upsert({id: 1, name: "x"})` — INSERT ... ON CONFLICT(pk) DO UPDATE
      # (SQLite/PostgreSQL) or ON DUPLICATE KEY UPDATE (MySQL). Skips
      # validations and callbacks, like Rails. Timestamps are maintained
      # (`created_at` set on insert and preserved on conflict, `updated_at`
      # always bumped). Returns `true` on success.
      def self.upsert(attrs : NamedTuple) : Bool
        conn = connection
        ad = Record.adapter_of(conn)
        cols_meta = __saci_column_names
        pairs = [] of Tuple(String, Value)
        attrs.each do |k, v|
          key = k.to_s
          unless cols_meta.any? { |(n, _)| n == key }
            raise UnknownAttributeError.new("unknown attribute '#{key}' for #{self}")
          end
          pairs << {key, Record.to_db(v, ad)}
        end
        return true if pairs.empty?
        pk = __saci_primary_key
        stamp = __saci_timestamps?
        if stamp
          now = Record.to_db(Time.utc, ad)
          pairs << {"created_at", now} unless pairs.any? { |(n, _)| n == "created_at" }
          pairs << {"updated_at", now} unless pairs.any? { |(n, _)| n == "updated_at" }
        end
        table = Record.quote(table_name, ad)
        names = pairs.map { |(n, _)| Record.quote(n, ad) }
        placeholders = pairs.map { "?" }.join(", ")
        vals = pairs.map { |(_, v)| v }
        rest = stamp ? pairs.reject { |(n, _)| n == pk || n == "created_at" } : pairs.reject { |(n, _)| n == pk }
        if rest.empty?
          Record.exec_compat(conn,
            "INSERT INTO #{table} (#{names.join(", ")}) VALUES (#{placeholders}) ON CONFLICT(#{Record.quote(pk, ad)}) DO NOTHING",
            vals)
        elsif ad == :mysql
          upd = rest.map { |(n, _)| "#{Record.quote(n, ad)} = VALUES(#{Record.quote(n, ad)})" }.join(", ")
          Record.exec_compat(conn,
            "INSERT INTO #{table} (#{names.join(", ")}) VALUES (#{placeholders}) ON DUPLICATE KEY UPDATE #{upd}",
            vals)
        else
          upd = rest.map { |(n, _)| "#{Record.quote(n, ad)} = excluded.#{Record.quote(n, ad)}" }.join(", ")
          Record.exec_compat(conn,
            "INSERT INTO #{table} (#{names.join(", ")}) VALUES (#{placeholders}) ON CONFLICT(#{Record.quote(pk, ad)}) DO UPDATE SET #{upd}",
            vals)
        end
        true
      end

      def self.upsert(**attrs : Object) : Bool
        upsert(attrs)
      end

      def self.upsert : Bool
        true
      end

      # `update_counter(id, :views, 1)` / `update_counters(id, {views: 1})` —
      # atomic `COALESCE(col,0) + delta` writes, skipping validations and
      # callbacks (like Rails). `update_counter` also exists on instances.
      def self.update_counter(id : Value, column : String | Symbol, delta : Int64 = 1_i64) : Bool
        col = column.to_s
        unless __saci_column_names.any? { |(n, _)| n == col }
          raise UnknownAttributeError.new("unknown attribute '#{col}' for #{self}")
        end
        Record.update_counter(connection, table_name, __saci_primary_key, id, col, delta)
        true
      end

      def self.update_counters(id : Value, counters : Hash(String | Symbol, Int)) : Bool
        counters.each do |col, delta|
          update_counter(id, col.to_s, delta.to_i64)
        end
        true
      end

      def self.update_counters(id : Value, counters : NamedTuple) : Bool
        counters.each do |col, delta|
          update_counter(id, col.to_s, delta.to_i64)
        end
        true
      end

      def self.update_counters(id : Value, **counters : Int) : Bool
        counters.each do |col, delta|
          update_counter(id, col.to_s, delta.to_i64)
        end
        true
      end

      def update_counter(column : String | Symbol, delta : Int64 = 1_i64) : Bool
        pk = __saci_get_attr(self.class.__saci_primary_key)
        raise RecordNotSaved.new("Cannot update_counter on a new #{self.class} record") if pk.nil?
        self.class.update_counter(pk, column, delta)
      end

      # `reset_counters(id, :orm_books)` — recounts each `has_many`
      # association and writes the `<child_table>_count` (or
      # `<assoc>_count` fallback) column. Raises `UnknownAttributeError`
      # when the association or counter column is unknown.
      def self.reset_counters(id : Value, *counters : String | Symbol) : Bool
        raise ArgumentError.new("reset_counters requires at least one association") if counters.empty?
        counters.each do |assoc|
          name = assoc.to_s
          unless __saci_assoc_kinds.has_key?(name)
            raise UnknownAttributeError.new("unknown association '#{name}' for #{self}")
          end
          handled = __saci_reset_counter(id, name)
          unless handled
            raise UnknownAttributeError.new("reset_counters: association '#{name}' on #{self} does not support counter reset (only has_many)")
          end
        end
        true
      end

      # `touch_all` — bumps `updated_at` (plus optional extra timestamp
      # columns) on every row, skipping validations and callbacks. Returns
      # the number of rows touched.
      def self.touch_all(*names, time : Time? = nil) : Int64
        all.touch_all(*names, time: time)
      end

      macro validates(col, presence = nil, min_length = nil, max_length = nil, length = nil, format = nil, uniqueness = nil, inclusion = nil, numericality = nil, allow_nil = nil, allow_blank = nil, on = nil, **_saci_cond)
        {% if on %}
          {% on_s = on.id.stringify %}
          {% unless on_s == "create" || on_s == "update" %}
            {% raise "validates: unsupported on: #{on} (expected :create or :update)" %}
          {% end %}
        {% end %}
        # length: {minimum:, maximum:, in:, within:, allow_nil:, allow_blank:}
        {% lmin = min_length %}
        {% lmax = max_length %}
        {% len_allow_nil = allow_nil == true %}
        {% len_allow_blank = allow_blank == true %}
        {% if length %}
          {% unless length.is_a?(NamedTupleLiteral) %}
            {% raise "validates #{col}: length: expects {minimum: .., maximum: .., in: .., within: ..} (got #{length})" %}
          {% end %}
          {% unless length[:minimum].is_a?(NilLiteral) %}
            {% lmin = length[:minimum] %}
          {% end %}
          {% unless length[:maximum].is_a?(NilLiteral) %}
            {% lmax = length[:maximum] %}
          {% end %}
          {% lrange = length[:in] %}
          {% if lrange.is_a?(NilLiteral) %}
            {% lrange = length[:within] %}
          {% end %}
          {% unless lrange.is_a?(NilLiteral) %}
            {% unless lrange.is_a?(RangeLiteral) %}
              {% raise "validates #{col}: length: in:/within: expects a Range (got #{lrange})" %}
            {% end %}
            {% lmin = lrange.begin %}
            {% lmax = lrange.end %}
          {% end %}
          {% if length[:allow_nil] == true %}
            {% len_allow_nil = true %}
          {% end %}
          {% if length[:allow_blank] == true %}
            {% len_allow_blank = true %}
          {% end %}
        {% end %}
        # uniqueness: true | :scope | [:scopes] |
        #   {scope: .., case_sensitive: false}
        {% u_scopes = [] of ASTNode %}
        {% u_case_insensitive = false %}
        {% if uniqueness %}
          {% if uniqueness.is_a?(NamedTupleLiteral) %}
            {% if uniqueness[:case_sensitive] == false %}
              {% u_case_insensitive = true %}
            {% end %}
            {% u_scope_raw = uniqueness[:scope] %}
            {% if u_scope_raw.is_a?(ArrayLiteral) %}
              {% u_scopes = u_scope_raw %}
            {% elsif u_scope_raw.is_a?(SymbolLiteral) %}
              {% u_scopes = [u_scope_raw] %}
            {% elsif u_scope_raw.is_a?(NilLiteral) %}
            {% else %}
              {% raise "validates #{col}: uniqueness: scope: expects a Symbol or Array (got #{u_scope_raw})" %}
            {% end %}
          {% elsif uniqueness.is_a?(ArrayLiteral) %}
            {% u_scopes = uniqueness %}
          {% elsif uniqueness.is_a?(SymbolLiteral) %}
            {% u_scopes = [uniqueness] %}
          {% end %}
        {% end %}
        # inclusion: {in: [...]} (or a bare Array/Tuple/Range)
        {% inc_set = nil %}
        {% inc_allow_nil = allow_nil == true %}
        {% inc_allow_blank = allow_blank == true %}
        {% if inclusion %}
          {% if inclusion.is_a?(NamedTupleLiteral) %}
            {% inc_set = inclusion[:in] %}
            {% if inclusion[:allow_nil] == true %}
              {% inc_allow_nil = true %}
            {% end %}
            {% if inclusion[:allow_blank] == true %}
              {% inc_allow_blank = true %}
            {% end %}
          {% else %}
            {% inc_set = inclusion %}
          {% end %}
          {% unless inc_set.is_a?(ArrayLiteral) || inc_set.is_a?(TupleLiteral) || inc_set.is_a?(RangeLiteral) %}
            {% raise "validates #{col}: inclusion: expects {in: [...]} or an Array/Tuple/Range (got #{inclusion})" %}
          {% end %}
        {% end %}
        # numericality: true | {only_integer:, greater_than:, ...}
        {% n_only_int = nil %}
        {% n_gt = nil %}
        {% n_gte = nil %}
        {% n_lt = nil %}
        {% n_lte = nil %}
        {% n_eq = nil %}
        {% num_allow_nil = allow_nil == true %}
        {% num_allow_blank = allow_blank == true %}
        {% if numericality %}
          {% if numericality.is_a?(NamedTupleLiteral) %}
            {% n_only_int = numericality[:only_integer] %}
            {% n_gt = numericality[:greater_than] %}
            {% n_gte = numericality[:greater_than_or_equal_to] %}
            {% n_lt = numericality[:less_than] %}
            {% n_lte = numericality[:less_than_or_equal_to] %}
            {% n_eq = numericality[:equal_to] %}
            {% if numericality[:allow_nil] == true %}
              {% num_allow_nil = true %}
            {% end %}
            {% if numericality[:allow_blank] == true %}
              {% num_allow_blank = true %}
            {% end %}
          {% end %}
        {% end %}
        {% check_int = false %}
        {% unless n_only_int.is_a?(NilLiteral) %}
          {% if n_only_int.stringify != "false" %}
            {% check_int = true %}
          {% end %}
        {% end %}
        def __saci_run_validations(errors : Saci::Record::Errors) : Nil
          previous_def
          {% if on %}
            if __saci_validation_context != {{on}}
              return
            end
          {% end %}
          {% _saci_if = _saci_cond[:if] %}
          {% _saci_unless = _saci_cond[:unless] %}
          {% unless _saci_if.is_a?(NilLiteral) %}
            {% if _saci_if.is_a?(SymbolLiteral) %}
              return unless self.{{_saci_if.id}}
            {% elsif _saci_if.is_a?(ProcLiteral) %}
              {% if _saci_if.args.size == 0 %}
                return unless ({{_saci_if}}).call
              {% else %}
                return unless ({{_saci_if}}).call(self)
              {% end %}
            {% else %}
              {% raise "validates #{col}: if: must be a Symbol or Proc (got #{_saci_if})" %}
            {% end %}
          {% end %}
          {% unless _saci_unless.is_a?(NilLiteral) %}
            {% if _saci_unless.is_a?(SymbolLiteral) %}
              return if self.{{_saci_unless.id}}
            {% elsif _saci_unless.is_a?(ProcLiteral) %}
              {% if _saci_unless.args.size == 0 %}
                return if ({{_saci_unless}}).call
              {% else %}
                return if ({{_saci_unless}}).call(self)
              {% end %}
            {% else %}
              {% raise "validates #{col}: unless: must be a Symbol or Proc (got #{_saci_unless})" %}
            {% end %}
          {% end %}
          {% if presence %}
            %present{{col.id}} = self.{{col.id}}
            if %present{{col.id}}.nil? || (%present{{col.id}}.is_a?(String) && %present{{col.id}}.as(String).strip.empty?)
              errors.add({{col.id.stringify}}, "can't be blank")
            end
          {% end %}
          {% if lmin || lmax %}
            %len_raw{{col.id}} = self.{{col.id}}
            {% if len_allow_blank %}
              %len_skip{{col.id}} = !%len_raw{{col.id}}.nil? && Saci::Record.blank?(%len_raw{{col.id}})
            {% else %}
              %len_skip{{col.id}} = false
            {% end %}
            unless %len_skip{{col.id}}
              %len_str{{col.id}} = %len_raw{{col.id}}.nil? ? nil : %len_raw{{col.id}}.to_s
              unless %len_str{{col.id}}.nil?
                {% unless lmin.is_a?(NilLiteral) %}
                  if %len_str{{col.id}}.not_nil!.size < {{lmin}}
                    errors.add({{col.id.stringify}}, "is too short (minimum is #{ {{lmin}} } characters)")
                  end
                {% end %}
                {% unless lmax.is_a?(NilLiteral) %}
                  if %len_str{{col.id}}.not_nil!.size > {{lmax}}
                    errors.add({{col.id.stringify}}, "is too long (maximum is #{ {{lmax}} } characters)")
                  end
                {% end %}
              end
            end
          {% end %}
          {% if format %}
            %fmt{{col.id}} = self.{{col.id}}
            {% if allow_blank == true %}
              %fmt_skip{{col.id}} = !%fmt{{col.id}}.nil? && Saci::Record.blank?(%fmt{{col.id}})
            {% else %}
              %fmt_skip{{col.id}} = false
            {% end %}
            if %fmt{{col.id}} && !%fmt_skip{{col.id}}
              if %fmt{{col.id}}.to_s !~ {{format}}
                errors.add({{col.id.stringify}}, "is invalid")
              end
            end
          {% end %}
          {% if uniqueness %}
            %uniq{{col.id}} = self.{{col.id}}
            {% if allow_blank == true %}
              %uniq_skip{{col.id}} = %uniq{{col.id}}.nil? || Saci::Record.blank?(%uniq{{col.id}})
            {% else %}
              %uniq_skip{{col.id}} = %uniq{{col.id}}.nil?
            {% end %}
            unless %uniq_skip{{col.id}}
              %uad{{col.id}} = Saci::Record.adapter_of(self.class.connection)
              {% if u_case_insensitive %}
                %uq_col{{col.id}} = Saci::Record.quote({{col.id.stringify}}, %uad{{col.id}})
                %uscope{{col.id}} = if %uad{{col.id}} == :sqlite
                  self.class.__saci_table_query.where(%uq_col{{col.id}} + " = ? COLLATE NOCASE", Saci::Record.to_db(%uniq{{col.id}}, %uad{{col.id}}))
                else
                  self.class.__saci_table_query.where("LOWER(" + %uq_col{{col.id}} + ") = LOWER(?)", Saci::Record.to_db(%uniq{{col.id}}, %uad{{col.id}}))
                end
              {% else %}
                %uscope{{col.id}} = self.class.__saci_table_query.where(Saci::Record.quote({{col.id.stringify}}, %uad{{col.id}}) + " = ?", Saci::Record.to_db(self.class.__saci_query_value({{col.id.stringify}}, %uniq{{col.id}}, enum_labels: false, adapter: %uad{{col.id}}), %uad{{col.id}}))
              {% end %}
              {% for s in u_scopes %}
                %scv{{col.id}}{{s.id}} = __saci_get_attr({{s.id.stringify}})
                %uscope{{col.id}} = %scv{{col.id}}{{s.id}}.nil? ? %uscope{{col.id}}.where(Saci::Record.quote({{s.id.stringify}}, %uad{{col.id}}) + " IS NULL") : %uscope{{col.id}}.where(Saci::Record.quote({{s.id.stringify}}, %uad{{col.id}}) + " = ?", Saci::Record.to_db(%scv{{col.id}}{{s.id}}, %uad{{col.id}}))
              {% end %}
              %upk{{col.id}} = __saci_get_attr(self.class.__saci_primary_key)
              unless %upk{{col.id}}.nil?
                %uscope{{col.id}} = %uscope{{col.id}}.where(Saci::Record.quote(self.class.__saci_primary_key, %uad{{col.id}}) + " != ?", Saci::Record.to_db(%upk{{col.id}}, %uad{{col.id}}))
              end
              if %uscope{{col.id}}.exists?
                errors.add({{col.id.stringify}}, "has already been taken")
              end
            end
          {% end %}
          {% if inclusion %}
            %inc_v{{col.id}} = self.{{col.id}}
            {% if inc_allow_blank %}
              %inc_skip{{col.id}} = Saci::Record.blank?(%inc_v{{col.id}})
            {% else %}
              %inc_skip{{col.id}} = false
            {% end %}
            if %inc_v{{col.id}}.nil?
              {% unless inc_allow_nil %}
                errors.add({{col.id.stringify}}, "is not included in the list") unless %inc_skip{{col.id}}
              {% end %}
            elsif !%inc_skip{{col.id}} && !({{inc_set}}).includes?(%inc_v{{col.id}})
              errors.add({{col.id.stringify}}, "is not included in the list")
            end
          {% end %}
          {% if numericality %}
            %num_raw{{col.id}} = self.{{col.id}}
            {% if num_allow_blank %}
              %num_skip{{col.id}} = Saci::Record.blank?(%num_raw{{col.id}})
            {% elsif num_allow_nil %}
              %num_skip{{col.id}} = %num_raw{{col.id}}.nil?
            {% else %}
              %num_skip{{col.id}} = false
            {% end %}
            unless %num_skip{{col.id}}
              if %num_raw{{col.id}}.nil?
                errors.add({{col.id.stringify}}, "is not a number")
              else
                %num_str{{col.id}} = %num_raw{{col.id}}.to_s
                %num_val{{col.id}} = %num_str{{col.id}}.to_f64?
                if %num_val{{col.id}}.nil?
                  errors.add({{col.id.stringify}}, "is not a number")
                else
                  {% if check_int %}
                    if %num_str{{col.id}} !~ /\A[+-]?\d+\z/
                      errors.add({{col.id.stringify}}, "must be an integer")
                    end
                  {% end %}
                  {% unless n_gt.is_a?(NilLiteral) %}
                    if %num_val{{col.id}} <= {{n_gt}}
                      errors.add({{col.id.stringify}}, "must be greater than #{ {{n_gt}} }")
                    end
                  {% end %}
                  {% unless n_gte.is_a?(NilLiteral) %}
                    if %num_val{{col.id}} < {{n_gte}}
                      errors.add({{col.id.stringify}}, "must be greater than or equal to #{ {{n_gte}} }")
                    end
                  {% end %}
                  {% unless n_lt.is_a?(NilLiteral) %}
                    if %num_val{{col.id}} >= {{n_lt}}
                      errors.add({{col.id.stringify}}, "must be less than #{ {{n_lt}} }")
                    end
                  {% end %}
                  {% unless n_lte.is_a?(NilLiteral) %}
                    if %num_val{{col.id}} > {{n_lte}}
                      errors.add({{col.id.stringify}}, "must be less than or equal to #{ {{n_lte}} }")
                    end
                  {% end %}
                  {% unless n_eq.is_a?(NilLiteral) %}
                    if %num_val{{col.id}} != {{n_eq}}
                      errors.add({{col.id.stringify}}, "must be equal to #{ {{n_eq}} }")
                    end
                  {% end %}
                end
              end
            end
          {% end %}
        end
      end

      # Custom validation method(s) (`validate :check_something`, multiple
      # names, optional `on:`) or a block (`validate { errors.add(...) }`,
      # `|record|` optional). Methods report via `errors.add`.
      # `if:`/`unless:` take a method name Symbol or a Proc (`->(r) { ... }`
      # with one arg receives the record, zero-arg is called bare).
      macro validate(*names, on = nil, **_saci_cond, &block)
        {% if on %}
          {% on_s = on.id.stringify %}
          {% unless on_s == "create" || on_s == "update" %}
            {% raise "validate: unsupported on: #{on} (expected :create or :update)" %}
          {% end %}
        {% end %}
        def __saci_run_validations(errors : Saci::Record::Errors) : Nil
          previous_def
          {% _saci_if = _saci_cond[:if] %}
          {% _saci_unless = _saci_cond[:unless] %}
          {% unless _saci_if.is_a?(NilLiteral) %}
            {% if _saci_if.is_a?(SymbolLiteral) %}
              return unless self.{{_saci_if.id}}
            {% elsif _saci_if.is_a?(ProcLiteral) %}
              {% if _saci_if.args.size == 0 %}
                return unless ({{_saci_if}}).call
              {% else %}
                return unless ({{_saci_if}}).call(self)
              {% end %}
            {% else %}
              {% raise "validate: if: must be a Symbol or Proc" %}
            {% end %}
          {% end %}
          {% unless _saci_unless.is_a?(NilLiteral) %}
            {% if _saci_unless.is_a?(SymbolLiteral) %}
              return if self.{{_saci_unless.id}}
            {% elsif _saci_unless.is_a?(ProcLiteral) %}
              {% if _saci_unless.args.size == 0 %}
                return if ({{_saci_unless}}).call
              {% else %}
                return if ({{_saci_unless}}).call(self)
              {% end %}
            {% else %}
              {% raise "validate: unless: must be a Symbol or Proc" %}
            {% end %}
          {% end %}
          {% if on %}
            if __saci_validation_context == {{on}}
              {% for n in names %}
                self.{{n.id}}
              {% end %}
              {% if block %}
                {% if block.args.size == 1 %}
                  {{block.args[0]}} = self
                {% elsif block.args.size > 1 %}
                  {% raise "validate blocks take at most one argument" %}
                {% end %}
                {{block.body}}
              {% end %}
            end
          {% else %}
            {% for n in names %}
              self.{{n.id}}
            {% end %}
            {% if block %}
              {% if block.args.size == 1 %}
                {{block.args[0]}} = self
              {% elsif block.args.size > 1 %}
                {% raise "validate blocks take at most one argument" %}
              {% end %}
              {{block.body}}
            {% end %}
          {% end %}
        end
      end

      # Rails-compatible callbacks: `before_validation` (with `on:`),
      # `before_save`/`after_save`, `before_create`/`after_create`,
      # `before_update`/`after_update`, `before_destroy`/`after_destroy`,
      # `after_commit` (with `on: :create | :update | :destroy`) and
      # `around_save`/`around_create`/`around_update`/`around_destroy`.
      # The non-around ones accept method names, inline lambdas
      # (`after_create -> { ... }`) and/or a block
      # (`before_save { |record| ... }`, `|record|` optional):
      #
      # ```
      # before_validation :normalize, on: :create
      # after_create :notify, :audit
      # after_commit :rebuild_cache, on: :create
      # before_save { |post| post.title = post.title.strip }
      # before_destroy { |post| post.throw_abort if post.locked? }
      # ```
      #
      # `around_*` takes method names that `yield` (the write happens at
      # the yield) or a `|record, proceed|` block that calls `proceed`:
      #
      # ```
      # around_save :measure
      # around_destroy { |post, proceed| Log.info { "bye" }; proceed.call }
      #
      # def measure(&)
      #   started = Time.instant
      #   yield
      #   Log.info { "saved in #{Time.instant - started}" }
      # end
      # ```
      #
      # `throw_abort` (Rails `throw :abort`) in a `before_*` callback, or
      # in an `around_*` one before it yields, halts the save or destroy:
      # nothing is written and `save`/`destroy` return false (`save!`
      # raises `RecordNotSaved`, `destroy!` `RecordNotDestroyed`). An
      # `around_*` callback that never yields halts the same way.
      # `before_destroy` runs before `dependent:` cleanup.
      #
      # Chains accumulate via `previous_def` (declaration order, parents
      # first). `after_commit` without `on:` fires after every save and
      # destroy; it is deferred to the outermost transaction's commit and
      # discarded on rollback. (Inside explicit transactions the callbacks
      # fire at commit time, not save time.)

      macro before_validation(*names, on = nil, &block)
        {% if on %}
          {% on_s = on.id.stringify %}
          {% if on_s == "create" %}
            {% chain = "__saci_before_validation_on_create".id %}
          {% elsif on_s == "update" %}
            {% chain = "__saci_before_validation_on_update".id %}
          {% else %}
            {% raise "before_validation: unsupported on: #{on} (expected :create or :update)" %}
          {% end %}
        {% else %}
          {% chain = "__saci_before_validation".id %}
        {% end %}
        def {{chain}} : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro before_save(*names, &block)
        def __saci_before_save : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro after_save(*names, &block)
        def __saci_after_save : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro after_create(*names, &block)
        def __saci_after_create : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro after_commit(*names, on = nil, &block)
        {% if on %}
          {% on_s = on.id.stringify %}
          {% if on_s == "create" %}
            {% chain = "__saci_after_create_commit".id %}
          {% elsif on_s == "update" %}
            {% chain = "__saci_after_update_commit".id %}
          {% elsif on_s == "destroy" %}
            {% chain = "__saci_after_destroy_commit".id %}
          {% else %}
            {% raise "after_commit: unsupported on: #{on} (expected :create, :update or :destroy)" %}
          {% end %}
        {% else %}
          {% chain = "__saci_after_commit".id %}
        {% end %}
        def {{chain}} : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro after_destroy(*names, &block)
        def __saci_after_destroy : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro before_create(*names, &block)
        def __saci_before_create : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro before_update(*names, &block)
        def __saci_before_update : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro after_update(*names, &block)
        def __saci_after_update : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro before_destroy(*names, &block)
        def __saci_before_destroy : Nil
          previous_def
          {% for n in names %}
            {% if n.is_a?(ProcLiteral) %}
              ({{n}}).call
            {% else %}
              self.{{n.id}}
            {% end %}
          {% end %}
          {% if block %}
            {% if block.args.size == 1 %}
              {{block.args[0]}} = self
            {% elsif block.args.size > 1 %}
              {% raise "callback blocks take at most one argument" %}
            {% end %}
            {{block.body}}
          {% end %}
        end
      end

      macro around_save(*names, &block)
        {% for n in names %}
          {% if n.is_a?(ProcLiteral) %}
            {% raise "around_save takes method names or a block (`around_save { |record, proceed| ...; proceed.call }`), not a lambda" %}
          {% end %}
          def __saci_around_save(&block : -> Nil) : Nil
            previous_def do
              self.{{n.id}} { block.call }
            end
          end
        {% end %}
        {% if block %}
          {% if block.args.size != 2 %}
            {% raise "around_save blocks take two arguments: |record, proceed|" %}
          {% end %}
          def __saci_around_save(&block : -> Nil) : Nil
            previous_def do
              {{block.args[0]}} = self
              {{block.args[1]}} = block
              {{block.body}}
            end
          end
        {% end %}
      end

      macro around_create(*names, &block)
        {% for n in names %}
          {% if n.is_a?(ProcLiteral) %}
            {% raise "around_create takes method names or a block (`around_create { |record, proceed| ...; proceed.call }`), not a lambda" %}
          {% end %}
          def __saci_around_create(&block : -> Nil) : Nil
            previous_def do
              self.{{n.id}} { block.call }
            end
          end
        {% end %}
        {% if block %}
          {% if block.args.size != 2 %}
            {% raise "around_create blocks take two arguments: |record, proceed|" %}
          {% end %}
          def __saci_around_create(&block : -> Nil) : Nil
            previous_def do
              {{block.args[0]}} = self
              {{block.args[1]}} = block
              {{block.body}}
            end
          end
        {% end %}
      end

      macro around_update(*names, &block)
        {% for n in names %}
          {% if n.is_a?(ProcLiteral) %}
            {% raise "around_update takes method names or a block (`around_update { |record, proceed| ...; proceed.call }`), not a lambda" %}
          {% end %}
          def __saci_around_update(&block : -> Nil) : Nil
            previous_def do
              self.{{n.id}} { block.call }
            end
          end
        {% end %}
        {% if block %}
          {% if block.args.size != 2 %}
            {% raise "around_update blocks take two arguments: |record, proceed|" %}
          {% end %}
          def __saci_around_update(&block : -> Nil) : Nil
            previous_def do
              {{block.args[0]}} = self
              {{block.args[1]}} = block
              {{block.body}}
            end
          end
        {% end %}
      end

      macro around_destroy(*names, &block)
        {% for n in names %}
          {% if n.is_a?(ProcLiteral) %}
            {% raise "around_destroy takes method names or a block (`around_destroy { |record, proceed| ...; proceed.call }`), not a lambda" %}
          {% end %}
          def __saci_around_destroy(&block : -> Nil) : Nil
            previous_def do
              self.{{n.id}} { block.call }
            end
          end
        {% end %}
        {% if block %}
          {% if block.args.size != 2 %}
            {% raise "around_destroy blocks take two arguments: |record, proceed|" %}
          {% end %}
          def __saci_around_destroy(&block : -> Nil) : Nil
            previous_def do
              {{block.args[0]}} = self
              {{block.args[1]}} = block
              {{block.body}}
            end
          end
        {% end %}
      end

      # Rails `encrypts`: stores the columns encrypted (AES-256-GCM) and
      # decrypts them on load; in memory they hold plaintext.
      #
      # ```
      # class User < ApplicationRecord
      #   column email : String
      #   column ssn : String
      #   encrypts :ssn
      #   encrypts :email, deterministic: true, downcase: true
      # end
      #
      # User.find_by(email: "Ana@Example.com") # deterministic: queryable
      # ```
      #
      # Each write of a non-deterministic column uses a fresh IV, so equal
      # values give different ciphertexts and cannot be queried.
      # `deterministic: true` derives the IV from the value, so equal
      # values encrypt the same way and `where`/`find_by`/uniqueness
      # validations work (with exact matches only, and at the cost of
      # revealing which rows share a value). `downcase: true` lowercases
      # the stored value. Only `String` columns can be encrypted; the
      # database column needs room for the envelope (about 4/3 of the
      # value plus 48 bytes). Keys and rotation: see
      # `Saci::Record::Encryption`. `update_all`, `insert_all` and raw SQL
      # bypass encryption.
      macro encrypts(*names, deterministic = false, downcase = false)
        @__saci_reencrypt_columns : Array(String)?

        def __saci_reencrypt_columns : Array(String)?
          @__saci_reencrypt_columns
        end

        def __saci_reencrypt_columns=(value : Array(String)?) : Array(String)?
          @__saci_reencrypt_columns = value
        end

        def self.__saci_encrypts? : Bool
          true
        end

        def self.__saci_encrypted_columns : Array({String, Bool, Bool})
          previous_def + [
            {% for n in names %}
              { {{n.id.stringify}}, {{deterministic}}, {{downcase}} },
            {% end %}
          ] of {String, Bool, Bool}
        end
      end

      # Rails `has_secure_password` (bcrypt). Requires a `password_digest`
      # column; adds virtual `password` / `password_confirmation` attributes
      # (digest computed on assignment) plus `authenticate`:
      #
      # ```
      # class User < ApplicationRecord
      #   column password_digest : String
      #   has_secure_password
      # end
      #
      # user.authenticate("secret") # => user or nil
      # ```
      macro has_secure_password(validations = true)
        @password : String?
        @password_confirmation : String?

        def password : String?
          @password
        end

        def password=(value : String?) : String?
          @password = value
          if digest_value = value
            self.password_digest = Saci::Record.bcrypt_digest(digest_value)
          else
            self.password_digest = nil
          end
          value
        end

        def password_confirmation : String?
          @password_confirmation
        end

        def password_confirmation=(value : String?) : String?
          @password_confirmation = value
        end

        # Virtual attributes participate in mass-assignment (`new`/`assign`).
        def __saci_set_attr(key : String, value : Saci::Record::Value) : Bool
          if key == "password"
            self.password = value.nil? ? nil : value.to_s
            return true
          elsif key == "password_confirmation"
            self.password_confirmation = value.nil? ? nil : value.to_s
            return true
          end
          previous_def
        end

        def authenticate(unencrypted_password : String) : self?
          digest = self.password_digest
          return nil if digest.nil? || digest.empty?
          Saci::Record.bcrypt_verify(digest, unencrypted_password) ? self : nil
        end

        def __saci_run_validations(errors : Saci::Record::Errors) : Nil
          previous_def
          {% if validations %}
            %pw_digest = self.password_digest
            if new_record? && (%pw_digest.nil? || %pw_digest.empty?) && (@password.nil? || @password == "")
              errors.add("password", "can't be blank")
            end
            unless @password.nil?
              if @password_confirmation && @password != @password_confirmation
                errors.add("password_confirmation", "doesn't match Password")
              end
              if @password.not_nil!.bytesize > 72
                errors.add("password", "is too long (maximum is 72 characters)")
              end
            end
          {% end %}
        end
      end

      # `belongs_to :user` reads `user_id` and returns the `User`
      # (nil when the foreign key is nil, raises `RecordNotFound` when
      # dangling — like Rails). Honors `includes` preloading.
      #
      # `counter_cache: true` maintains `<child_table>_count` on the parent
      # (a Symbol/String names the column explicitly); `touch: true` bumps
      # the parent's `updated_at` on save and destroy (`touch: :col` bumps
      # that column too).
      macro belongs_to(name, class_name = nil, foreign_key = nil, counter_cache = nil, touch = nil, polymorphic = nil, autosave = nil)
        {% if polymorphic %}
          {% type_col = "#{name.id}_type" %}
          {% id_col = "#{name.id}_id" %}
          # Polymorphic `belongs_to :notifiable, polymorphic: true` — reads
          # `<name>_type` (class name) + `<name>_id` and resolves through the
          # `Saci::Record` polymorphic registry (every model auto-registers).
          # Nil type/id → nil; dangling rows raise `RecordNotFound`.
          def {{name.id}} : Saci::Record::Base?
            t = __saci_get_attr({{type_col}})
            i = __saci_get_attr({{id_col}})
            if __saci_assoc_cache.has_key?({{name.id.stringify}})
              %cached = __saci_assoc_cache[{{name.id.stringify}}].as(Saci::Record::Base?)
              %valid = if %cached.nil?
                         (t.nil? || i.nil?) || __saci_assoc_cache.nil_identity_matches?({{name.id.stringify}}, "#{t}\u0000#{i}")
                       else
                         %cached.class.name == t.to_s && %cached.__saci_get_attr(%cached.class.__saci_primary_key) == i
                       end
              if %valid
                Saci::Record.notify_preloaded_read(self, {{name.id.stringify}})
                return %cached
              end
            end
            if t.nil? || i.nil?
              nil
            else
              Saci::Record.notify_lazy_load(self, {{name.id.stringify}})
              %loaded = Saci::Record.resolve_polymorphic(t.to_s, i)
              Saci::Record.inherit_strict_loading(self, %loaded)
              %loaded
            end
          end

          def {{name.id}}=(obj : Saci::Record::Base?) : Saci::Record::Base?
            if obj.nil?
              __saci_set_attr({{type_col}}, nil)
              __saci_set_attr({{id_col}}, nil)
            else
              __saci_set_attr({{type_col}}, obj.class.name)
              pk = obj.__saci_get_attr(obj.class.__saci_primary_key)
              __saci_set_attr({{id_col}}, pk)
            end
            obj
          end

          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            by_type = {} of String => Array(Saci::Record::Base)
            ids_by_type = {} of String => Array(Saci::Record::Value)
            records.each do |rec|
              t = rec.__saci_get_attr({{type_col}})
              i = rec.__saci_get_attr({{id_col}})
              next if t.nil? || i.nil?
              ts = t.to_s
              (by_type[ts] ||= [] of Saci::Record::Base) << rec
              (ids_by_type[ts] ||= [] of Saci::Record::Value) << i
            end
            ids_by_type.each do |ts, ids|
              found = Saci::Record.resolve_polymorphic_many(ts, ids)
              owners = by_type[ts]
              owners.each do |rec|
                iid = rec.__saci_get_attr({{id_col}})
                if iid.nil?
                  rec.__saci_set_assoc({{name.id.stringify}}, nil)
                elsif hit = found[iid]?
                  rec.__saci_set_assoc({{name.id.stringify}}, hit)
                end
              end
            end
            records.each do |rec|
              unless rec.__saci_assoc_cache.has_key?({{name.id.stringify}})
                t = rec.__saci_get_attr({{type_col}})
                i = rec.__saci_get_attr({{id_col}})
                if t.nil? || i.nil?
                  rec.__saci_set_assoc({{name.id.stringify}}, nil)
                end
              end
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{name.id.stringify}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{name.id.stringify}}] = :belongs_to
            %kinds
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{name.id.stringify}}
              raise ArgumentError.new("joins(:{{name.id}}) is not supported on polymorphic belongs_to (no single target table)")
            else
              previous_def
            end
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{name.id.stringify}}
              Saci::Record::AssocMeta.new(:belongs_to_polymorphic, "", {{id_col}})
            else
              previous_def
            end
          end

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{name.id.stringify}}
              if __saci_assoc_cache.has_key?({{name.id.stringify}})
                %cached = __saci_assoc_cache[{{name.id.stringify}}]
                return [%cached.as(Saci::Record::Base)] if %cached.is_a?(Saci::Record::Base)
              end
              if %cur = self.{{name.id}}
                [%cur]
              else
                [] of Saci::Record::Base
              end
            else
              previous_def
            end
          end
        {% else %}
        {% k = (class_name ? class_name.id.stringify : name.id.stringify.camelcase).id %}
        {% fk = (foreign_key ? foreign_key.id.stringify : "#{name.id}_id").id %}
        {% fk_str = (foreign_key ? foreign_key.id.stringify : "#{name.id}_id") %}
        def {{name.id}} : {{k}}?
          {% if autosave %}
            if %tracked = @__saci_belongs_to_{{name.id}}
              return %tracked
            end
          {% end %}
          if __saci_assoc_cache.has_key?({{name.id.stringify}})
            %cached = __saci_assoc_cache[{{name.id.stringify}}].as({{k}}?)
            %fk_now = __saci_get_attr({{fk_str}})
            %valid = if %cached.nil?
                       %fk_now.nil? || __saci_assoc_cache.nil_identity_matches?({{name.id.stringify}}, %fk_now)
                     else
                       %cached.__saci_get_attr({{k}}.__saci_primary_key) == %fk_now
                     end
            if %valid
              Saci::Record.notify_preloaded_read(self, {{name.id.stringify}})
              return %cached
            end
          end
          %fk_val = self.{{fk}}
          return nil if %fk_val.nil?
          Saci::Record.notify_lazy_load(self, {{name.id.stringify}})
          %loaded = {{k}}.find(%fk_val)
          Saci::Record.inherit_strict_loading(self, %loaded)
          %loaded
        end

        # Assignment (and `build_`/`create_` below) is available on every
        # `belongs_to`; `autosave: true` makes the parent save the assigned
        # record before itself (G240). Without autosave the caller must save
        # the target explicitly.
        {% if autosave %}
          @__saci_belongs_to_{{name.id}} : {{k}}? = nil
        {% end %}

        def {{name.id}}=(obj : {{k}}?) : {{k}}?
          if obj.nil?
            __saci_set_attr({{fk_str}}, nil)
            {% if autosave %}
              @__saci_belongs_to_{{name.id}} = nil
            {% end %}
          else
            if obj.persisted?
              __saci_set_attr({{fk_str}}, obj.__saci_get_attr({{k}}.__saci_primary_key))
            end
            {% if autosave %}
              @__saci_belongs_to_{{name.id}} = obj
            {% end %}
          end
          obj
        end

        {% if autosave %}
          def build_{{name.id}} : {{k}}
            %obj = {{k}}.new
            @__saci_belongs_to_{{name.id}} = %obj
            %obj
          end

          def build_{{name.id}}(attrs : NamedTuple) : {{k}}
            %obj = {{k}}.new(attrs)
            @__saci_belongs_to_{{name.id}} = %obj
            %obj
          end

          def build_{{name.id}}(**attrs : Object) : {{k}}
            %obj = {{k}}.new(attrs)
            @__saci_belongs_to_{{name.id}} = %obj
            %obj
          end

          def create_{{name.id}}(attrs : NamedTuple) : {{k}}
            %obj = build_{{name.id}}(attrs)
            %obj.save!
            self.{{name.id}} = %obj
            %obj
          end

          def create_{{name.id}}(**attrs : Object) : {{k}}
            create_{{name.id}}(attrs)
          end

          def __saci_assoc_writes_pending? : Bool
            previous_def || begin
              %t = @__saci_belongs_to_{{name.id}}
              !%t.nil? && (%t.new_record? || %t.changed?)
            end
          end

          def __saci_assoc_validate(errors : Saci::Record::Errors) : Nil
            previous_def
            if %t = @__saci_belongs_to_{{name.id}}
              if (%t.new_record? || %t.changed?) && !%t.valid?
                errors.add({{name.id.stringify}}, "is invalid")
              end
            end
          end

          def __saci_assoc_write_before : Nil
            previous_def
            if %t = @__saci_belongs_to_{{name.id}}
              if %t.new_record? || %t.changed?
                %t.save || raise Saci::Record::RecordNotSaved.new("Failed to save autosaved {{name.id}} record")
                %t_pk = %t.__saci_get_attr({{k}}.__saci_primary_key)
                __saci_set_attr({{fk_str}}, %t_pk) unless %t_pk.nil?
              end
            end
          end
        {% end %}

        def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
          if assoc_name == {{name.id.stringify}}
            if __saci_assoc_cache.has_key?({{name.id.stringify}})
              %cached = __saci_assoc_cache[{{name.id.stringify}}]
              return [%cached.as(Saci::Record::Base)] if %cached.is_a?(Saci::Record::Base)
            end
            {% if autosave %}
              if %tracked = @__saci_belongs_to_{{name.id}}
                return [%tracked.as(Saci::Record::Base)]
              end
            {% end %}
            if %cur = self.{{name.id}}
              [%cur.as(Saci::Record::Base)]
            else
              [] of Saci::Record::Base
            end
          else
            previous_def
          end
        end

        def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
          if assoc_name == {{name.id.stringify}}
            Saci::Record::AssocMeta.new(:belongs_to, {{k}}.table_name, {{fk_str}}, nil,
              -> { {{k}}.new.as(Saci::Record::Base) },
              ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) })
          else
            previous_def
          end
        end

        {% if counter_cache %}
          def self.__saci_counter_cache_column(assoc_name : String) : String?
            if assoc_name == {{name.id.stringify}}
              {% if counter_cache == true %}
                self.table_name + "_count"
              {% else %}
                {{counter_cache.id.stringify}}
              {% end %}
            else
              previous_def
            end
          end

          def __saci_after_create : Nil
            previous_def
            %cc_fk = __saci_get_attr({{fk_str}})
            unless %cc_fk.nil?
              {% if counter_cache == true %}
                %cc_col = self.class.table_name + "_count"
              {% else %}
                %cc_col = {{counter_cache.id.stringify}}
              {% end %}
              Saci::Record.update_counter({{k}}.connection, {{k}}.table_name, {{k}}.primary_key_name, %cc_fk, %cc_col, 1_i64)
            end
          end

          def __saci_after_destroy : Nil
            previous_def
            %cc_fk = __saci_get_attr({{fk_str}})
            unless %cc_fk.nil?
              {% if counter_cache == true %}
                %cc_col = self.class.table_name + "_count"
              {% else %}
                %cc_col = {{counter_cache.id.stringify}}
              {% end %}
              Saci::Record.update_counter({{k}}.connection, {{k}}.table_name, {{k}}.primary_key_name, %cc_fk, %cc_col, -1_i64)
            end
          end
        {% end %}

        {% if touch %}
          def __saci_after_save : Nil
            previous_def
            %t_fk = __saci_get_attr({{fk_str}})
            unless %t_fk.nil?
              %t_cols = [] of String
              {% unless touch == true %}
                %t_cols << {{touch.id.stringify}}
              {% end %}
              %t_cols << "updated_at" if {{k}}.__saci_timestamps? && !%t_cols.includes?("updated_at")
              Saci::Record.touch_row({{k}}.connection, {{k}}.table_name, {{k}}.primary_key_name, %t_fk, %t_cols) unless Saci::Record.no_touching?
            end
          end

          def __saci_after_destroy : Nil
            previous_def
            %t_fk = __saci_get_attr({{fk_str}})
            unless %t_fk.nil?
              %t_cols = [] of String
              {% unless touch == true %}
                %t_cols << {{touch.id.stringify}}
              {% end %}
              %t_cols << "updated_at" if {{k}}.__saci_timestamps? && !%t_cols.includes?("updated_at")
              Saci::Record.touch_row({{k}}.connection, {{k}}.table_name, {{k}}.primary_key_name, %t_fk, %t_cols) unless Saci::Record.no_touching?
            end
          end
        {% end %}

        def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
          %ids = [] of Saci::Record::Value
          records.each do |%rec|
            %pfk = %rec.__saci_get_attr({{fk_str}})
            %ids << %pfk unless %pfk.nil?
          end
          %pmap = {} of Saci::Record::Value => {{k}}
          unless %ids.empty?
            %puniq = %ids.uniq
            %pph = Array(String).new(%puniq.size, "?").join(", ")
            %phad = Saci::Record.adapter_of({{k}}.connection)
            {{k}}.where(Saci::Record.quote({{k}}.primary_key_name, %phad) + " IN (" + %pph + ")", %puniq).to_a.each do |%t|
              %pmap[%t.__saci_get_attr({{k}}.primary_key_name)] = %t
            end
          end
          records.each do |%rec|
            %pfk = %rec.__saci_get_attr({{fk_str}})
            if %pfk.nil?
              %rec.__saci_set_assoc({{name.id.stringify}}, nil)
            elsif %found = %pmap[%pfk]?
              %rec.__saci_set_assoc({{name.id.stringify}}, %found)
            end
          end
        end

        def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
          if assoc_name == {{name.id.stringify}}
            __saci_preload_{{name.id}}(records)
          else
            previous_def
          end
        end

        def self.__saci_assoc_kinds : Hash(String, Symbol)
          %kinds = previous_def.dup
          %kinds[{{name.id.stringify}}] = :belongs_to
          %kinds
        end

        def self.__saci_join_sql(assoc_name : String) : String?
          if assoc_name == {{name.id.stringify}}
            ad = Saci::Record.adapter_of(self.connection)
            base = Saci::Record.quote(self.table_name, ad)
            target = Saci::Record.quote({{k}}.table_name, ad)
            target_pk = Saci::Record.quote({{k}}.primary_key_name, ad)
            base_fk = Saci::Record.quote({{fk_str}}, ad)
            "INNER JOIN " + target + " ON " + target + "." + target_pk + " = " + base + "." + base_fk + {{k}}.__saci_tenant_join(target, ad)
          else
            previous_def
          end
        end
        {% end %}
      end

      # `has_many :posts` returns a chainable `Query`, Rails-relation-like:
      # `user.posts.where(published: true).to_a`.
      #
      # `has_many :tags, through: :taggings` traverses a join model
      # (e.g. Story -> tags through taggings): the join rows are fetched via
      # the `through` association, their `<source>_id` foreign keys are
      # collected (`source` defaults to the singular association name), and a
      # chainable `Query` on the target (`WHERE id IN (...)`) is returned.
      # Empty joins yield `Target.where("1 = 0")` (chainable, no rows).
      #
      # MACRO HYGIENE WARNING: `%fk_name` is bound from `{{...}}`, so it
      # must NEVER appear inside a `"#{}"` interpolation alongside a method
      # call — the interpreter folds it at expansion time and double-quotes
      # the value (`WHERE (""user_id"" = ?)`). String `+` keeps it runtime.
      # Likewise, bind macro strings with single `.stringify`, never
      # `.stringify.stringify` (the latter bakes quote chars into the value).
      macro has_many(name, class_name = nil, foreign_key = nil, through = nil, source = nil, source_type = nil, dependent = nil, **_saci_opts)
        {% n = name.id.stringify %}
        {% sing = n.ends_with?("ies") ? n[0...-3] + "y" : (n.ends_with?("s") ? n[0...-1] : n) %}
        {% k = (class_name ? class_name.id.stringify : sing.camelcase).id %}
        {% as_opt = _saci_opts[:as] %}
        {% auto = _saci_opts[:autosave] %}
        {% if as_opt %}
          {% iface = as_opt.id.stringify %}
          {% poly_fk = iface + "_id" %}
          {% poly_type = iface + "_type" %}
          def {{name.id}} : Saci::Record::Query({{k}})
            if __saci_assoc_cache.has_key?({{n}})
              Saci::Record.notify_preloaded_read(self, {{n}})
              cached = __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).map { |el| el.as({{k}}) }
              had = Saci::Record.adapter_of(self.class.connection)
              tval = self.class.name
              return {{k}}.where(Saci::Record.quote({{poly_fk}}, had) + " = ? AND " + Saci::Record.quote({{poly_type}}, had) + " = ?", __saci_get_attr(self.class.__saci_primary_key), tval).__saci_with_records(cached)
            end
            pkval = __saci_get_attr(self.class.__saci_primary_key)
            if pkval.nil?
              {{k}}.where("1 = 0")
            else
              had = Saci::Record.adapter_of(self.class.connection)
              tval = self.class.name
              {{k}}.where(Saci::Record.quote({{poly_fk}}, had) + " = ? AND " + Saci::Record.quote({{poly_type}}, had) + " = ?", pkval, tval).__saci_with_inverse(self, {{poly_fk}}).__saci_lazy_association(self, {{n}})
            end
          end

          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            grouped = {} of Saci::Record::Value => Array(Saci::Record::Base)
            owner_pks = [] of Saci::Record::Value
            records.each do |rec|
              opk = rec.__saci_get_attr(__saci_primary_key)
              owner_pks << opk unless opk.nil?
            end
            unless owner_pks.empty?
              puniq = owner_pks.uniq
              pph = Array(String).new(puniq.size, "?").join(", ")
              phad = Saci::Record.adapter_of({{k}}.connection)
              tname = self.name
              binds = puniq.dup
              binds << tname
              {{k}}.where(Saci::Record.quote({{poly_fk}}, phad) + " IN (" + pph + ") AND " + Saci::Record.quote({{poly_type}}, phad) + " = ?", binds).to_a.each do |t|
                tfk = t.__saci_get_attr({{poly_fk}})
                unless tfk.nil?
                  (grouped[tfk] ||= [] of Saci::Record::Base) << t
                end
              end
            end
            records.each do |rec|
              opk = rec.__saci_get_attr(__saci_primary_key)
              list = opk.nil? ? [] of Saci::Record::Base : (grouped[opk]? || [] of Saci::Record::Base)
              rec.__saci_set_assoc({{n}}, list)
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{n}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{n}}] = :has_many
            %kinds
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{n}}
              ad = Saci::Record.adapter_of(self.connection)
              base = Saci::Record.quote(self.table_name, ad)
              base_pk = Saci::Record.quote(self.__saci_primary_key, ad)
              target = Saci::Record.quote({{k}}.table_name, ad)
              fkq = Saci::Record.quote({{poly_fk}}, ad)
              typeq = Saci::Record.quote({{poly_type}}, ad)
              "INNER JOIN " + target + " ON " + target + "." + fkq + " = " + base + "." + base_pk + " AND " + target + "." + typeq + " = '" + self.name.gsub("'", "''") + "'" + {{k}}.__saci_tenant_join(target, ad)
            else
              previous_def
            end
          end

          def self.__saci_reset_counter(id : Saci::Record::Value, assoc_name : String) : Bool
            if assoc_name == {{n}}
              had = Saci::Record.adapter_of(self.connection)
              tname = self.name
              cnt = {{k}}.where(Saci::Record.quote({{poly_fk}}, had) + " = ? AND " + Saci::Record.quote({{poly_type}}, had) + " = ?", id, tname).count
              counter_col = {{k}}.table_name + "_count"
              unless __saci_column_names.any? { |(cname, _)| cname == counter_col }
                counter_col = {{n}} + "_count"
              end
              unless __saci_column_names.any? { |(cname, _)| cname == counter_col }
                raise Saci::Record::UnknownAttributeError.new("reset_counters: no counter column '#{counter_col}' on #{self.name}")
              end
              Saci::Record.exec_compat(connection, "UPDATE " + Saci::Record.quote(table_name, had) + " SET " + Saci::Record.quote(counter_col, had) + " = ? WHERE " + Saci::Record.quote(__saci_primary_key, had) + " = ?", [cnt] of Saci::Record::Value + [Saci::Record.to_db(id, had)] of Saci::Record::Value)
              true
            else
              previous_def
            end
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{n}}
              Saci::Record::AssocMeta.new(:has_many, {{k}}.table_name, {{poly_fk}}, nil,
                -> { {{k}}.new.as(Saci::Record::Base) },
                ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) }, {{iface}})
            else
              previous_def
            end
          end

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{n}}
              if __saci_assoc_cache.has_key?({{n}})
                __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).dup
              else
                self.{{name.id}}.to_a.map(&.as(Saci::Record::Base))
              end
            else
              previous_def
            end
          end
        {% elsif through %}
          {% through_call = through.id %}
          {% through_s = through.id.stringify %}
          {% src = (source ? source.id.stringify : sing) %}
          {% src_fk = src + "_id" %}
          {% src_type_col = src + "_type" %}
          def {{name.id}} : Saci::Record::Query({{k}})
            if __saci_assoc_cache.has_key?({{n}})
              Saci::Record.notify_preloaded_read(self, {{n}})
              %cached = __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).map { |%el| %el.as({{k}}) }
              return {{k}}.where("1 = 1").__saci_with_records(%cached)
            end
            Saci::Record.notify_lazy_load(self, {{n}})
            %join_rows = self.{{through_call}}.to_a
            # The source association can live on the join model in two
            # directions: `belongs_to` (classic join table — the FK is on the
            # join row) or `has_many`/`has_one` (nested through — the FK is on
            # the target and the join row's primary key is used).
            %jmeta = %join_rows.first?.try do |%jr|
              %jr.class.__saci_assoc_meta({{src}}) || %jr.class.__saci_assoc_meta({{n}})
            end
            %source_on_join = !%jmeta.nil? && (%jmeta.kind == :has_many || %jmeta.kind == :has_one)
            %keys = [] of Saci::Record::Value
            %join_rows.each do |%jr|
              {% if source_type %}
                next unless %jr.__saci_get_attr({{src_type_col}}).to_s == {{source_type.id.stringify}}
              {% end %}
              if %source_on_join
                %pk = %jr.__saci_get_attr(%jr.class.__saci_primary_key)
                %keys << %pk unless %pk.nil?
              else
                %fk = %jmeta.try(&.foreign_key) || {{src_fk}}
                %val = %jr.__saci_get_attr(%fk)
                %keys << %val unless %val.nil?
              end
            end
            %keys = %keys.uniq
            return {{k}}.where("1 = 0") if %keys.empty?
            %ph = Array(String).new(%keys.size, "?").join(", ")
            %had = Saci::Record.adapter_of({{k}}.connection)
            %join_rows_base = %join_rows.map(&.as(Saci::Record::Base))
            if %source_on_join
              %target_fk = %jmeta.not_nil!.foreign_key
              return {{k}}.where("1 = 0") if %target_fk.nil?
              {{k}}.where(Saci::Record.quote(%target_fk, %had) + " IN (" + %ph + ")", %keys).__saci_inherit_strict_loading(self).__saci_with_through_inverse(%join_rows_base, %target_fk, true)
            else
              {{k}}.where(Saci::Record.quote({{k}}.primary_key_name, %had) + " IN (" + %ph + ")", %keys).__saci_inherit_strict_loading(self).__saci_with_through_inverse(%join_rows_base, %jmeta.try(&.foreign_key) || {{src_fk}}, false)
            end
          end

          # Batched preloading (G187): one query for every owner's join rows
          # (delegated to the `through` association's own preloader, which
          # recurses for nested through chains), then one query for all
          # targets. `source:` chooses the join-model association and
          # `source_type:` filters polymorphic join rows.
          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            return if records.empty?
            __saci_preload_assoc(records, {{through_s}})
            Saci::Record.set_inverse_after_preload(self, records, {{through_s}})
            %owner_join_rows = {} of UInt64 => Array(Saci::Record::Base)
            %all_join_rows = [] of Saci::Record::Base
            records.each do |%rec|
              %cached = %rec.__saci_assoc_cache[{{through_s}}]?
              %join_rows = case %cached
                           when Array(Saci::Record::Base) then %cached
                           when Saci::Record::Base       then [%cached]
                           else                               [] of Saci::Record::Base
                           end
              %filtered = [] of Saci::Record::Base
              %join_rows.each do |%jr|
                {% if source_type %}
                  next unless %jr.__saci_get_attr({{src_type_col}}).to_s == {{source_type.id.stringify}}
                {% end %}
                %filtered << %jr
              end
              %owner_join_rows[%rec.object_id] = %filtered
              %all_join_rows.concat(%filtered)
            end
            %jmeta = %all_join_rows.first?.try do |%jr|
              %jr.class.__saci_assoc_meta({{src}}) || %jr.class.__saci_assoc_meta({{n}})
            end
            %source_on_join = !%jmeta.nil? && (%jmeta.kind == :has_many || %jmeta.kind == :has_one)
            %by_pk = {} of Saci::Record::Value => Saci::Record::Base
            %by_fk = {} of Saci::Record::Value => Array(Saci::Record::Base)
            if %source_on_join
              %keys = %all_join_rows.map { |%jr| %jr.__saci_get_attr(%jr.class.__saci_primary_key) }.select { |%v| !%v.nil? }.uniq
              %target_fk = %jmeta.not_nil!.foreign_key
              if !%target_fk.nil? && !%keys.empty?
                %ph = Array(String).new(%keys.size, "?").join(", ")
                %had = Saci::Record.adapter_of({{k}}.connection)
                {{k}}.where(Saci::Record.quote(%target_fk, %had) + " IN (" + %ph + ")", %keys).to_a.each do |%t|
                  %tfk = %t.__saci_get_attr(%target_fk)
                  unless %tfk.nil?
                    (%by_fk[%tfk] ||= [] of Saci::Record::Base) << %t
                  end
                end
              end
            else
              %fk = %jmeta.try(&.foreign_key) || {{src_fk}}
              %keys = %all_join_rows.map { |%jr| %jr.__saci_get_attr(%fk) }.select { |%v| !%v.nil? }.uniq
              unless %keys.empty?
                %ph = Array(String).new(%keys.size, "?").join(", ")
                %had = Saci::Record.adapter_of({{k}}.connection)
                {{k}}.where(Saci::Record.quote({{k}}.primary_key_name, %had) + " IN (" + %ph + ")", %keys).to_a.each do |%t|
                  %by_pk[%t.__saci_get_attr({{k}}.primary_key_name)] = %t
                end
              end
            end
            records.each do |%rec|
              %list = [] of Saci::Record::Base
              (%owner_join_rows[%rec.object_id]? || [] of Saci::Record::Base).each do |%jr|
                if %source_on_join
                  %jpk = %jr.__saci_get_attr(%jr.class.__saci_primary_key)
                  if !%jpk.nil? && (%hits = %by_fk[%jpk]?)
                    %hits.each do |%hit|
                      %list << %hit
                      if %target_fk = %jmeta.try(&.foreign_key)
                        Saci::Record.set_inverse(%hit, %jr, %target_fk)
                      end
                    end
                  end
                else
                  %fk = %jmeta.try(&.foreign_key) || {{src_fk}}
                  %val = %jr.__saci_get_attr(%fk)
                  if !%val.nil? && (%hit = %by_pk[%val]?)
                    %list << %hit
                    Saci::Record.set_inverse(%jr, %hit, %fk)
                  end
                end
              end
              %rec.__saci_set_assoc({{n}}, %list)
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{n}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{n}}] = :through
            %kinds
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{n}}
              Saci::Record::AssocMeta.new(:through, {{k}}.table_name, {{src_fk}}, {{through_s}},
                -> { {{k}}.new.as(Saci::Record::Base) },
                ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) })
            else
              previous_def
            end
          end

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{n}}
              if __saci_assoc_cache.has_key?({{n}})
                __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).dup
              else
                self.{{name.id}}.to_a.map(&.as(Saci::Record::Base))
              end
            else
              previous_def
            end
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{n}}
              raise ArgumentError.new("joins(:{{name.id}}) is not supported on has_many :through (preload the join instead)")
            else
              previous_def
            end
          end
        {% else %}
          def {{name.id}} : Saci::Record::Query({{k}})
            if __saci_assoc_cache.has_key?({{n}})
              Saci::Record.notify_preloaded_read(self, {{n}})
              %cached = __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).map { |%el| %el.as({{k}}) }
              {% if foreign_key %}
                %fk_name = {{foreign_key.id.stringify}}
              {% else %}
                %fk_name = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
              {% end %}
              %had = Saci::Record.adapter_of(self.class.connection)
              return {{k}}.where(Saci::Record.quote(%fk_name, %had) + " = ?", __saci_get_attr(self.class.__saci_primary_key)).__saci_with_records(%cached).__saci_with_owner(self, %fk_name, {{n}})
            end
            {% if auto %}
              if !@__saci_autosave_{{name.id}}.empty?
                return __saci_autosave_{{name.id}}_merged
              end
            {% end %}
            {% if foreign_key %}
              %fk_name = {{foreign_key.id.stringify}}
            {% else %}
              %fk_name = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
            {% end %}
            %had = Saci::Record.adapter_of(self.class.connection)
            {{k}}.where(Saci::Record.quote(%fk_name, %had) + " = ?", __saci_get_attr(self.class.__saci_primary_key)).__saci_with_owner(self, %fk_name, {{n}}).__saci_lazy_association(self, {{n}})
          end

          {% if auto %}
            @__saci_autosave_{{name.id}} : Array({{k}}) = [] of {{k}}

            def __saci_autosave_{{name.id}}_fk : String
              {% if foreign_key %}
                {{foreign_key.id.stringify}}
              {% else %}
                Saci::Record::Inflector.underscore(self.class.name.split("::").last) + "_id"
              {% end %}
            end

            # Pending `build` children are visible in the collection before
            # the owner is saved (Rails builds the target proxy immediately).
            def __saci_autosave_{{name.id}}_merged : Saci::Record::Query({{k}})
              %fk_name = __saci_autosave_{{name.id}}_fk
              %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
              %list = [] of Saci::Record::Base
              unless %owner_pk.nil?
                %ad = Saci::Record.adapter_of(self.class.connection)
                {{k}}.where(Saci::Record.quote(%fk_name, %ad) + " = ?", %owner_pk).to_a.each do |%persisted|
                  %list << %persisted.as(Saci::Record::Base)
                end
              end
              @__saci_autosave_{{name.id}}.each do |%child|
                %list << %child.as(Saci::Record::Base) unless %list.any? { |%e| %e.same?(%child) }
              end
              {{k}}.where("1 = 1").__saci_with_records(%list.map(&.as({{k}}))).__saci_with_owner(self, %fk_name, {{n}})
            end

            # `author.{{name.id}} = [...]` replaces the tracked collection;
            # the owner's save writes new/dirty children in the same
            # transaction (G240).
            def {{name.id}}=(children : Array({{k}})) : Array({{k}})
              %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
              children.each do |%child|
                %child.__saci_set_attr(__saci_autosave_{{name.id}}_fk, %owner_pk) unless %owner_pk.nil?
              end
              @__saci_autosave_{{name.id}} = children
              __saci_set_assoc({{n}}, children.map(&.as(Saci::Record::Base)))
              children
            end

            def build_{{name.id}} : {{k}}
              %child = {{k}}.new
              __saci_autosave_register({{n}}, %child)
              %child
            end

            def build_{{name.id}}(attrs : NamedTuple) : {{k}}
              %child = {{k}}.new(attrs)
              __saci_autosave_register({{n}}, %child)
              %child
            end

            def build_{{name.id}}(**attrs : Object) : {{k}}
              %child = {{k}}.new(attrs)
              __saci_autosave_register({{n}}, %child)
              %child
            end

            def create_{{name.id}}(attrs : NamedTuple) : {{k}}
              %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
              raise Saci::Record::RecordNotSaved.new("Cannot create {{name.id}} on an unsaved #{self.class}") if %owner_pk.nil?
              %child = {{k}}.new(attrs)
              %child.__saci_set_attr(__saci_autosave_{{name.id}}_fk, %owner_pk)
              %child.save!
              __saci_autosave_register({{n}}, %child)
              %child
            end

            def create_{{name.id}}(**attrs : Object) : {{k}}
              create_{{name.id}}(attrs)
            end

            def __saci_autosave_register(assoc_name : String, child : Saci::Record::Base) : Nil
              if assoc_name == {{n}}
                %typed = child.as({{k}})
                @__saci_autosave_{{name.id}} << %typed unless @__saci_autosave_{{name.id}}.any? { |%c| %c.same?(%typed) }
              else
                previous_def
              end
            end

            def __saci_autosave_{{name.id}}_children : Array({{k}})
              %list = @__saci_autosave_{{name.id}}.dup
              if %cached = __saci_assoc_cache[{{n}}]?
                %cached.as(Array(Saci::Record::Base)).each do |%c|
                  %typed = %c.as({{k}})
                  %list << %typed unless %list.any? { |%e| %e.same?(%typed) }
                end
              end
              %list
            end

            def __saci_assoc_writes_pending? : Bool
              previous_def || __saci_autosave_{{name.id}}_children.any? { |%c| %c.new_record? || %c.changed? }
            end

            def __saci_assoc_validate(errors : Saci::Record::Errors) : Nil
              previous_def
              %bad = false
              __saci_autosave_{{name.id}}_children.each do |%child|
                next unless %child.new_record? || %child.changed?
                %bad = true unless %child.valid?
              end
              errors.add({{n}}, "is invalid") if %bad
            end

            def __saci_assoc_write_after : Nil
              previous_def
              %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
              __saci_autosave_{{name.id}}_children.each do |%child|
                next unless %child.new_record? || %child.changed?
                %child.__saci_set_attr(__saci_autosave_{{name.id}}_fk, %owner_pk) unless %owner_pk.nil?
                %child.save || raise Saci::Record::RecordNotSaved.new("Failed to save autosaved {{name.id}} record")
              end
              @__saci_autosave_{{name.id}}.clear
            end
          {% end %}

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{n}}
              if __saci_assoc_cache.has_key?({{n}})
                __saci_assoc_cache[{{n}}].as(Array(Saci::Record::Base)).dup
              else
                self.{{name.id}}.to_a.map(&.as(Saci::Record::Base))
              end
            else
              previous_def
            end
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{n}}
              {% if foreign_key %}
                %fk = {{foreign_key.id.stringify}}
              {% else %}
                %fk = Saci::Record::Inflector.underscore(self.name.split("::").last) + "_id"
              {% end %}
              Saci::Record::AssocMeta.new(:has_many, {{k}}.table_name, %fk, nil,
                -> { {{k}}.new.as(Saci::Record::Base) },
                ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) })
            else
              previous_def
            end
          end

          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            %grouped = Hash(Saci::Record::Value, Array(Saci::Record::Base)).new(initial_capacity: records.size)
            %owner_pks = Array(Saci::Record::Value).new(records.size)
            records.each do |%rec|
              %opk = %rec.__saci_get_attr(__saci_primary_key)
              %owner_pks << %opk unless %opk.nil?
            end
            unless %owner_pks.empty?
              %phad = Saci::Record.adapter_of({{k}}.connection)
              {% if foreign_key %}
                %hfk = {{foreign_key.id.stringify}}
              {% else %}
                %hfk = "#{Saci::Record::Inflector.underscore(self.name.split("::").last)}_id"
              {% end %}
              %cond = String.build do |%io|
                %io << '('
                Saci::Record.quote_into(%io, %hfk, %phad)
                %io << " IN ("
                %i = 0
                while %i < %owner_pks.size
                  %io << ", " if %i > 0
                  %io << '?'
                  %i += 1
                end
                %io << "))"
              end
              %targets = {{k}}.__saci_where_sql_owned(%cond, %owner_pks).to_a
              %avg = %targets.size // records.size + 1
              %targets.each do |%t|
                %tfk = %t.__saci_get_attr(%hfk)
                unless %tfk.nil?
                  %list = %grouped[%tfk]?
                  unless %list
                    %list = Array(Saci::Record::Base).new(%avg)
                    %grouped[%tfk] = %list
                  end
                  %list << %t
                end
              end
            end
            records.each do |%rec|
              %opk = %rec.__saci_get_attr(__saci_primary_key)
              %list = %opk.nil? ? [] of Saci::Record::Base : (%grouped[%opk]? || [] of Saci::Record::Base)
              %rec.__saci_set_assoc({{n}}, %list)
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{n}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{n}}] = :has_many
            %kinds
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{n}}
              ad = Saci::Record.adapter_of(self.connection)
              base = Saci::Record.quote(self.table_name, ad)
              base_pk = Saci::Record.quote(self.__saci_primary_key, ad)
              target = Saci::Record.quote({{k}}.table_name, ad)
              {% if foreign_key %}
                fkq = Saci::Record.quote({{foreign_key.id.stringify}}, ad)
              {% else %}
                fkq = Saci::Record.quote(Saci::Record::Inflector.underscore(self.name.split("::").last) + "_id", ad)
              {% end %}
              "INNER JOIN " + target + " ON " + target + "." + fkq + " = " + base + "." + base_pk + {{k}}.__saci_tenant_join(target, ad)
            else
              previous_def
            end
          end

          def self.__saci_reset_counter(id : Saci::Record::Value, assoc_name : String) : Bool
            if assoc_name == {{n}}
              had = Saci::Record.adapter_of(self.connection)
              {% if foreign_key %}
                fkcol = {{foreign_key.id.stringify}}
              {% else %}
                fkcol = Saci::Record::Inflector.underscore(self.name.split("::").last) + "_id"
              {% end %}
              cnt = {{k}}.where(Saci::Record.quote(fkcol, had) + " = ?", id).count
              counter_col = {{k}}.table_name + "_count"
              unless __saci_column_names.any? { |(cname, _)| cname == counter_col }
                counter_col = {{n}} + "_count"
              end
              unless __saci_column_names.any? { |(cname, _)| cname == counter_col }
                raise Saci::Record::UnknownAttributeError.new("reset_counters: no counter column '#{counter_col}' on #{self.name}")
              end
              Saci::Record.exec_compat(connection, "UPDATE " + Saci::Record.quote(table_name, had) + " SET " + Saci::Record.quote(counter_col, had) + " = ? WHERE " + Saci::Record.quote(__saci_primary_key, had) + " = ?", [cnt] of Saci::Record::Value + [Saci::Record.to_db(id, had)] of Saci::Record::Value)
              true
            else
              previous_def
            end
          end
        {% end %}
        {% if dependent %}
          def __saci_run_dependents : Nil
            previous_def
            {% if as_opt %}
              {% if dependent.id.stringify == "destroy" %}
                self.{{name.id}}.to_a.each(&.destroy)
              {% elsif dependent.id.stringify == "delete_all" %}
                self.{{name.id}}.delete_all
              {% elsif dependent.id.stringify == "nullify" %}
                poly_pk = __saci_get_attr(self.class.__saci_primary_key)
                unless poly_pk.nil?
                  poly_had = Saci::Record.adapter_of(self.class.connection)
                  poly_tname = self.class.name
                  Saci::Record.exec_compat(
                    {{k}}.connection,
                    "UPDATE " + Saci::Record.quote({{k}}.table_name, poly_had) +
                      " SET " + Saci::Record.quote({{poly_fk}}, poly_had) + " = NULL, " + Saci::Record.quote({{poly_type}}, poly_had) + " = NULL" +
                      " WHERE " + Saci::Record.quote({{poly_fk}}, poly_had) + " = ? AND " + Saci::Record.quote({{poly_type}}, poly_had) + " = ?",
                    [Saci::Record.to_db(poly_pk, poly_had), poly_tname] of Saci::Record::Value)
                end
              {% elsif dependent.id.stringify == "restrict_with_exception" %}
                if self.{{name.id}}.exists?
                  raise Saci::Record::DeleteRestrictionError.new("Cannot delete #{self.class} because dependent {{name.id}} exist")
                end
              {% else %}
                raise Saci::Record::RecordNotSaved.new("Unsupported dependent option {{dependent}} on {{name.id}} (supported: :destroy, :delete_all, :nullify, :restrict_with_exception)")
              {% end %}
            {% elsif through %}
              %dep_q = self.{{through_call}}
              {% if dependent.id.stringify == "destroy" %}
                %dep_q.to_a.each(&.destroy)
              {% elsif dependent.id.stringify == "delete_all" %}
                %dep_q.delete_all
              {% elsif dependent.id.stringify == "nullify" %}
                raise Saci::Record::RecordNotSaved.new("dependent: :nullify is not supported on has_many :through ({{name.id}})")
              {% elsif dependent.id.stringify == "restrict_with_exception" %}
                if self.{{through_call}}.exists?
                  raise Saci::Record::DeleteRestrictionError.new("Cannot delete #{self.class} because dependent {{name.id}} exist")
                end
              {% else %}
                raise Saci::Record::RecordNotSaved.new("Unsupported dependent option {{dependent}} on {{name.id}} (supported: :destroy, :delete_all, :nullify, :restrict_with_exception)")
              {% end %}
            {% else %}
              {% if dependent.id.stringify == "destroy" %}
                self.{{name.id}}.to_a.each(&.destroy)
              {% elsif dependent.id.stringify == "delete_all" %}
                self.{{name.id}}.delete_all
              {% elsif dependent.id.stringify == "nullify" %}
                %pk_val = __saci_get_attr(self.class.__saci_primary_key)
                unless %pk_val.nil?
                  {% if foreign_key %}
                    %fk_col = {{foreign_key.id.stringify}}
                  {% else %}
                    %fk_col = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
                  {% end %}
                  %had = Saci::Record.adapter_of(self.class.connection)
                  Saci::Record.exec_compat(
                    {{k}}.connection,
                    "UPDATE " + Saci::Record.quote({{k}}.table_name, %had) +
                      " SET " + Saci::Record.quote(%fk_col, %had) + " = NULL" +
                      " WHERE " + Saci::Record.quote(%fk_col, %had) + " = ?",
                    [%pk_val] of Saci::Record::Value)
                end
              {% elsif dependent.id.stringify == "restrict_with_exception" %}
                if self.{{name.id}}.exists?
                  raise Saci::Record::DeleteRestrictionError.new("Cannot delete #{self.class} because dependent {{name.id}} exist")
                end
              {% else %}
                raise Saci::Record::RecordNotSaved.new("Unsupported dependent option {{dependent}} on {{name.id}} (supported: :destroy, :delete_all, :nullify, :restrict_with_exception)")
              {% end %}
            {% end %}
          end
        {% end %}
      end

      # `has_one :moderation` returns the first matching record or nil
      # (foreign key defaults to `<owner>_id` on the target, like `has_many`).
      # Honors `includes` preloading.
      #
      # `has_one :moderation, as: :moderatable` is the polymorphic form: the
      # target carries `<as>_id` and `<as>_type` and only matches rows whose
      # type is this model's name.
      macro has_one(name, class_name = nil, foreign_key = nil, dependent = nil, through = nil, source = nil, autosave = nil, **_saci_opts)
        {% n = name.id.stringify %}
        {% k = (class_name ? class_name.id.stringify : n.camelcase).id %}
        {% as_opt = _saci_opts[:as] %}
        {% if as_opt %}
          {% iface = as_opt.id.stringify %}
          {% poly_fk = iface + "_id" %}
          {% poly_type = iface + "_type" %}
          def {{name.id}} : {{k}}?
            if __saci_assoc_cache.has_key?({{n}})
              Saci::Record.notify_preloaded_read(self, {{n}})
              return __saci_assoc_cache[{{n}}].as({{k}}?)
            end
            pkval = __saci_get_attr(self.class.__saci_primary_key)
            return nil if pkval.nil?
            Saci::Record.notify_lazy_load(self, {{n}})
            had = Saci::Record.adapter_of(self.class.connection)
            tval = self.class.name
            found = {{k}}.where(Saci::Record.quote({{poly_fk}}, had) + " = ? AND " + Saci::Record.quote({{poly_type}}, had) + " = ?", pkval, tval).first
            if found
              Saci::Record.set_inverse(found, self, {{poly_fk}})
              Saci::Record.inherit_strict_loading(self, found)
            end
            found
          end

          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            grouped = {} of Saci::Record::Value => Array(Saci::Record::Base)
            owner_pks = [] of Saci::Record::Value
            records.each do |rec|
              opk = rec.__saci_get_attr(__saci_primary_key)
              owner_pks << opk unless opk.nil?
            end
            unless owner_pks.empty?
              puniq = owner_pks.uniq
              pph = Array(String).new(puniq.size, "?").join(", ")
              phad = Saci::Record.adapter_of({{k}}.connection)
              tname = self.name
              binds = puniq.dup
              binds << tname
              {{k}}.where(Saci::Record.quote({{poly_fk}}, phad) + " IN (" + pph + ") AND " + Saci::Record.quote({{poly_type}}, phad) + " = ?", binds).to_a.each do |t|
                tfk = t.__saci_get_attr({{poly_fk}})
                unless tfk.nil?
                  (grouped[tfk] ||= [] of Saci::Record::Base) << t
                end
              end
            end
            records.each do |rec|
              opk = rec.__saci_get_attr(__saci_primary_key)
              one = opk.nil? ? nil : grouped[opk]?.try(&.first?)
              rec.__saci_set_assoc({{n}}, one)
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{n}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{n}}] = :has_one
            %kinds
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{n}}
              Saci::Record::AssocMeta.new(:has_one, {{k}}.table_name, {{poly_fk}}, nil,
                -> { {{k}}.new.as(Saci::Record::Base) },
                ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) }, {{iface}})
            else
              previous_def
            end
          end

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{n}}
              if __saci_assoc_cache.has_key?({{n}})
                %cached = __saci_assoc_cache[{{n}}]
                return [%cached.as(Saci::Record::Base)] if %cached.is_a?(Saci::Record::Base)
                return [] of Saci::Record::Base
              end
              if %cur = self.{{name.id}}
                [%cur.as(Saci::Record::Base)]
              else
                [] of Saci::Record::Base
              end
            else
              previous_def
            end
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{n}}
              ad = Saci::Record.adapter_of(self.connection)
              base = Saci::Record.quote(self.table_name, ad)
              base_pk = Saci::Record.quote(self.__saci_primary_key, ad)
              target = Saci::Record.quote({{k}}.table_name, ad)
              fkq = Saci::Record.quote({{poly_fk}}, ad)
              typeq = Saci::Record.quote({{poly_type}}, ad)
              "INNER JOIN " + target + " ON " + target + "." + fkq + " = " + base + "." + base_pk + " AND " + target + "." + typeq + " = '" + self.name.gsub("'", "''") + "'" + {{k}}.__saci_tenant_join(target, ad)
            else
              previous_def
            end
          end
        {% elsif through %}
          {% through_call = through.id %}
          {% through_s = through.id.stringify %}
          {% src = (source ? source.id.stringify : n) %}
          def {{name.id}} : {{k}}?
            if __saci_assoc_cache.has_key?({{n}})
              Saci::Record.notify_preloaded_read(self, {{n}})
              return __saci_assoc_cache[{{n}}].as({{k}}?)
            end
            Saci::Record.notify_lazy_load(self, {{n}})
            %t = self.{{through_call}}
            return nil if %t.nil?
            %t.{{src.id}}
          end

          # Assigns the target through the intermediate record. The FK side
          # is resolved from the source association's metadata (`belongs_to`
          # keeps the FK on the through record, `has_one` keeps it on the
          # target).
          def {{name.id}}=(obj : {{k}}?) : {{k}}?
            %t = self.{{through_call}}
            if obj.nil?
              if %cur = self.{{name.id}}
                %cur.destroy
              end
              __saci_set_assoc({{n}}, nil)
              return nil
            end
            raise Saci::Record::RecordNotSaved.new("Cannot assign {{name.id}} without a {{through_call}} record") if %t.nil?
            # has_one assignment replaces the current target.
            if %existing = self.{{name.id}}
              %existing.destroy unless %existing.same?(obj)
            end
            %src_meta = {{k}}.__saci_assoc_meta({{src}})
            if %src_meta && %src_meta.kind == :belongs_to
              %fk = %src_meta.foreign_key
              raise Saci::Record::RecordNotSaved.new("Cannot assign {{name.id}}: #{ {{src}} } metadata has no foreign key") if %fk.nil?
              obj.save unless obj.persisted?
              %obj_pk = obj.__saci_get_attr({{k}}.__saci_primary_key)
              %t.__saci_set_attr(%fk, %obj_pk)
              %t.save || raise Saci::Record::RecordNotSaved.new("Failed to save {{through_call}} for {{name.id}}")
            else
              %fk = %src_meta.try(&.foreign_key) || "#{ {{through_s}} }_id"
              %t_pk = %t.__saci_get_attr(%t.class.__saci_primary_key)
              obj.__saci_set_attr(%fk, %t_pk)
              obj.save || raise Saci::Record::RecordNotSaved.new("Failed to save {{name.id}}")
            end
            __saci_set_assoc({{n}}, obj)
            obj
          end

          def build_{{name.id}} : {{k}}?
            %t = self.{{through_call}}
            return nil if %t.nil?
            %obj = {{k}}.new
            %src_meta = {{k}}.__saci_assoc_meta({{src}})
            if %src_meta && %src_meta.kind != :belongs_to
              %fk = %src_meta.foreign_key || "#{ {{through_s}} }_id"
              %t_pk = %t.__saci_get_attr(%t.class.__saci_primary_key)
              %obj.__saci_set_attr(%fk, %t_pk)
            end
            %obj
          end

          def create_{{name.id}} : {{k}}?
            %obj = build_{{name.id}}
            return nil if %obj.nil?
            %obj.save!
            self.{{name.id}} = %obj
            %obj
          end

          def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
            return if records.empty?
            __saci_preload_assoc(records, {{through_s}})
            Saci::Record.set_inverse_after_preload(self, records, {{through_s}})
            %owner_to_through = {} of UInt64 => Saci::Record::Value
            %through_rows = [] of Saci::Record::Base
            records.each do |%rec|
              %cached = %rec.__saci_assoc_cache[{{through_s}}]?
              %t = case %cached
                   when Saci::Record::Base then %cached
                   when Array(Saci::Record::Base) then %cached.first?
                   else nil
                   end
              next if %t.nil?
              %tpk = %t.__saci_get_attr(%t.class.__saci_primary_key)
              next if %tpk.nil?
              %owner_to_through[%rec.object_id] = %tpk
              %through_rows << %t
            end
            %src_meta = {{k}}.__saci_assoc_meta({{src}})
            %by_through = {} of Saci::Record::Value => Saci::Record::Base
            if %src_meta && %src_meta.kind == :belongs_to
              %fk = %src_meta.foreign_key
              if %fk
                %ids = %through_rows.map { |%t| %t.__saci_get_attr(%fk) }.select { |%v| !%v.nil? }.uniq
                unless %ids.empty?
                  %ph = Array(String).new(%ids.size, "?").join(", ")
                  %had = Saci::Record.adapter_of({{k}}.connection)
                  %targets = {} of Saci::Record::Value => Saci::Record::Base
                  {{k}}.where(Saci::Record.quote({{k}}.primary_key_name, %had) + " IN (" + %ph + ")", %ids).to_a.each do |%t|
                    %targets[%t.__saci_get_attr({{k}}.primary_key_name)] = %t
                  end
                  %through_rows.each do |%t|
                    %tval = %t.__saci_get_attr(%fk)
                    %tpk = %t.__saci_get_attr(%t.class.__saci_primary_key)
                    if !%tval.nil? && !%tpk.nil? && (%hit = %targets[%tval]?)
                      %by_through[%tpk] = %hit
                      Saci::Record.set_inverse(%t, %hit, %fk)
                    end
                  end
                end
              end
            else
              %fk = %src_meta.try(&.foreign_key) || "#{ {{through_s}} }_id"
              %tpks = %through_rows.map { |%t| %t.__saci_get_attr(%t.class.__saci_primary_key) }.select { |%v| !%v.nil? }.uniq
              %through_by_pk = {} of Saci::Record::Value => Saci::Record::Base
              %through_rows.each do |%t|
                %t_pk = %t.__saci_get_attr(%t.class.__saci_primary_key)
                %through_by_pk[%t_pk] = %t unless %t_pk.nil?
              end
              unless %tpks.empty?
                %ph = Array(String).new(%tpks.size, "?").join(", ")
                %had = Saci::Record.adapter_of({{k}}.connection)
                {{k}}.where(Saci::Record.quote(%fk, %had) + " IN (" + %ph + ")", %tpks).to_a.each do |%t|
                  %tfk = %t.__saci_get_attr(%fk)
                  unless %tfk.nil? || %by_through.has_key?(%tfk)
                    %by_through[%tfk] = %t
                    if %through_row = %through_by_pk[%tfk]?
                      Saci::Record.set_inverse(%t, %through_row, %fk)
                    end
                  end
                end
              end
            end
            records.each do |%rec|
              %tpk = %owner_to_through[%rec.object_id]?
              %rec.__saci_set_assoc({{n}}, %tpk.nil? ? nil : %by_through[%tpk]?)
            end
          end

          def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
            if assoc_name == {{n}}
              __saci_preload_{{name.id}}(records)
            else
              previous_def
            end
          end

          def self.__saci_assoc_kinds : Hash(String, Symbol)
            %kinds = previous_def.dup
            %kinds[{{n}}] = :has_one_through
            %kinds
          end

          def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
            if assoc_name == {{n}}
              Saci::Record::AssocMeta.new(:has_one_through, {{k}}.table_name, "#{ {{through_s}} }_id", {{through_s}},
                -> { {{k}}.new.as(Saci::Record::Base) },
                ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) })
            else
              previous_def
            end
          end

          def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
            if assoc_name == {{n}}
              if __saci_assoc_cache.has_key?({{n}})
                %cached = __saci_assoc_cache[{{n}}]
                return [%cached.as(Saci::Record::Base)] if %cached.is_a?(Saci::Record::Base)
                return [] of Saci::Record::Base
              end
              if %cur = self.{{name.id}}
                [%cur.as(Saci::Record::Base)]
              else
                [] of Saci::Record::Base
              end
            else
              previous_def
            end
          end

          def self.__saci_join_sql(assoc_name : String) : String?
            if assoc_name == {{n}}
              ad = Saci::Record.adapter_of(self.connection)
              base = Saci::Record.quote(self.table_name, ad)
              base_pk = Saci::Record.quote(self.__saci_primary_key, ad)
              through_meta = self.__saci_assoc_meta({{through_s}})
              raise ArgumentError.new("joins(:{{name.id}}) requires the #{ {{through_s}} } association to be defined with a macro") if through_meta.nil?
              through_tbl = Saci::Record.quote(through_meta.table, ad)
              through_pk = Saci::Record.quote("id", ad)
              first = if through_meta.kind == :belongs_to
                "INNER JOIN " + through_tbl + " ON " + through_tbl + "." + through_pk + " = " + base + "." + Saci::Record.quote(through_meta.foreign_key.not_nil!, ad)
              else
                "INNER JOIN " + through_tbl + " ON " + through_tbl + "." + Saci::Record.quote(through_meta.foreign_key.not_nil!, ad) + " = " + base + "." + base_pk
              end
              target = Saci::Record.quote({{k}}.table_name, ad)
              target_pk = Saci::Record.quote({{k}}.primary_key_name, ad)
              src_meta = {{k}}.__saci_assoc_meta({{src}})
              second = if src_meta && src_meta.kind == :belongs_to
                "INNER JOIN " + target + " ON " + target + "." + target_pk + " = " + through_tbl + "." + Saci::Record.quote(src_meta.foreign_key.not_nil!, ad) + {{k}}.__saci_tenant_join(target, ad)
              else
                %target_fk = src_meta.try(&.foreign_key) || "#{ {{through_s}} }_id"
                "INNER JOIN " + target + " ON " + target + "." + Saci::Record.quote(%target_fk, ad) + " = " + through_tbl + "." + through_pk + {{k}}.__saci_tenant_join(target, ad)
              end
              first + " " + second
            else
              previous_def
            end
          end
        {% else %}
        def {{name.id}} : {{k}}?
          {% if autosave %}
            if %tracked = @__saci_has_one_{{name.id}}
              return %tracked
            end
          {% end %}
          if __saci_assoc_cache.has_key?({{n}})
            Saci::Record.notify_preloaded_read(self, {{n}})
            return __saci_assoc_cache[{{n}}].as({{k}}?)
          end
          {% if foreign_key %}
            %fk_name = {{foreign_key.id.stringify}}
          {% else %}
            %fk_name = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
          {% end %}
          %pk_val = __saci_get_attr(self.class.__saci_primary_key)
          if %pk_val.nil?
            nil
          else
            Saci::Record.notify_lazy_load(self, {{n}})
            %had = Saci::Record.adapter_of(self.class.connection)
            %found = {{k}}.where(Saci::Record.quote(%fk_name, %had) + " = ?", %pk_val).first
            Saci::Record.set_inverse(%found, self, %fk_name) if %found
            Saci::Record.inherit_strict_loading(self, %found)
            %found
          end
        end

        {% if autosave %}
          @__saci_has_one_{{name.id}} : {{k}}? = nil

          def {{name.id}}=(obj : {{k}}?) : {{k}}?
            if obj.nil?
              {% if foreign_key %}
                %fk = {{foreign_key.id.stringify}}
              {% else %}
                %fk = Saci::Record::Inflector.underscore(self.class.name.split("::").last) + "_id"
              {% end %}
              %cur = self.{{name.id}}
              %cur.__saci_set_attr(%fk, nil) if %cur
              @__saci_has_one_{{name.id}} = nil
              return nil
            end
            %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
            {% if foreign_key %}
              %fk_name = {{foreign_key.id.stringify}}
            {% else %}
              %fk_name = Saci::Record::Inflector.underscore(self.class.name.split("::").last) + "_id"
            {% end %}
            obj.__saci_set_attr(%fk_name, %owner_pk) unless %owner_pk.nil?
            @__saci_has_one_{{name.id}} = obj
            obj
          end

          def build_{{name.id}} : {{k}}
            %obj = {{k}}.new
            @__saci_has_one_{{name.id}} = %obj
            %obj
          end

          def build_{{name.id}}(attrs : NamedTuple) : {{k}}
            %obj = {{k}}.new(attrs)
            @__saci_has_one_{{name.id}} = %obj
            %obj
          end

          def build_{{name.id}}(**attrs : Object) : {{k}}
            %obj = {{k}}.new(attrs)
            @__saci_has_one_{{name.id}} = %obj
            %obj
          end

          def create_{{name.id}}(attrs : NamedTuple) : {{k}}
            %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
            raise Saci::Record::RecordNotSaved.new("Cannot create {{name.id}} on an unsaved #{self.class}") if %owner_pk.nil?
            %obj = {{k}}.new(attrs)
            {% if foreign_key %}
              %obj.__saci_set_attr({{foreign_key.id.stringify}}, %owner_pk)
            {% else %}
              %obj.__saci_set_attr(Saci::Record::Inflector.underscore(self.class.name.split("::").last) + "_id", %owner_pk)
            {% end %}
            %obj.save!
            @__saci_has_one_{{name.id}} = %obj
            %obj
          end

          def create_{{name.id}}(**attrs : Object) : {{k}}
            create_{{name.id}}(attrs)
          end

          def __saci_has_one_{{name.id}}_child : {{k}}?
            if %tracked = @__saci_has_one_{{name.id}}
              return %tracked
            end
            if %cached = __saci_assoc_cache[{{n}}]?
              return %cached.as(Saci::Record::Base).as({{k}})
            end
            nil
          end

          def __saci_assoc_writes_pending? : Bool
            previous_def || (%c = __saci_has_one_{{name.id}}_child; !%c.nil? && (%c.new_record? || %c.changed?))
          end

          def __saci_assoc_validate(errors : Saci::Record::Errors) : Nil
            previous_def
            if %c = __saci_has_one_{{name.id}}_child
              if (%c.new_record? || %c.changed?) && !%c.valid?
                errors.add({{n}}, "is invalid")
              end
            end
          end

          def __saci_assoc_write_after : Nil
            previous_def
            if %c = __saci_has_one_{{name.id}}_child
              if %c.new_record? || %c.changed?
                %owner_pk = __saci_get_attr(self.class.__saci_primary_key)
                {% if foreign_key %}
                  %c.__saci_set_attr({{foreign_key.id.stringify}}, %owner_pk) unless %owner_pk.nil?
                {% else %}
                  %c.__saci_set_attr(Saci::Record::Inflector.underscore(self.class.name.split("::").last) + "_id", %owner_pk) unless %owner_pk.nil?
                {% end %}
                %c.save || raise Saci::Record::RecordNotSaved.new("Failed to save autosaved {{name.id}} record")
              end
            end
          end
        {% end %}

        def __saci_assoc_current(assoc_name : String) : Array(Saci::Record::Base)
          if assoc_name == {{n}}
            if __saci_assoc_cache.has_key?({{n}})
              %cached = __saci_assoc_cache[{{n}}]
              return [%cached.as(Saci::Record::Base)] if %cached.is_a?(Saci::Record::Base)
              return [] of Saci::Record::Base
            end
            {% if autosave %}
              if %tracked = @__saci_has_one_{{name.id}}
                return [%tracked.as(Saci::Record::Base)]
              end
            {% end %}
            if %cur = self.{{name.id}}
              [%cur.as(Saci::Record::Base)]
            else
              [] of Saci::Record::Base
            end
          else
            previous_def
          end
        end

        def self.__saci_assoc_meta(assoc_name : String) : Saci::Record::AssocMeta?
          if assoc_name == {{n}}
            {% if foreign_key %}
              %fk = {{foreign_key.id.stringify}}
            {% else %}
              %fk = Saci::Record::Inflector.underscore(self.name.split("::").last) + "_id"
            {% end %}
            Saci::Record::AssocMeta.new(:has_one, {{k}}.table_name, %fk, nil,
              -> { {{k}}.new.as(Saci::Record::Base) },
              ->(id : Saci::Record::Value) { {{k}}.find(id).as(Saci::Record::Base) })
          else
            previous_def
          end
        end

        def self.__saci_preload_{{name.id}}(records : Array(Saci::Record::Base)) : Nil
          %owner_pks = [] of Saci::Record::Value
          records.each do |%rec|
            %opk = %rec.__saci_get_attr(__saci_primary_key)
            %owner_pks << %opk unless %opk.nil?
          end
          %found = {} of Saci::Record::Value => {{k}}
          unless %owner_pks.empty?
            %puniq = %owner_pks.uniq
            %pph = Array(String).new(%puniq.size, "?").join(", ")
            %phad = Saci::Record.adapter_of({{k}}.connection)
            {% if foreign_key %}
              %hfk = {{foreign_key.id.stringify}}
            {% else %}
              %hfk = "#{Saci::Record::Inflector.underscore(self.name.split("::").last)}_id"
            {% end %}
            {{k}}.where(Saci::Record.quote(%hfk, %phad) + " IN (" + %pph + ")", %puniq).to_a.each do |%t|
              %tfk = %t.__saci_get_attr(%hfk)
              unless %tfk.nil?
                %found[%tfk] = %t unless %found.has_key?(%tfk)
              end
            end
          end
          records.each do |%rec|
            %opk = %rec.__saci_get_attr(__saci_primary_key)
            if %opk.nil?
              %rec.__saci_set_assoc({{n}}, nil)
            elsif %one = %found[%opk]?
              %rec.__saci_set_assoc({{n}}, %one)
            end
          end
        end

        def self.__saci_preload_assoc(records : Array(Saci::Record::Base), assoc_name : String) : Nil
          if assoc_name == {{n}}
            __saci_preload_{{name.id}}(records)
          else
            previous_def
          end
        end

        def self.__saci_assoc_kinds : Hash(String, Symbol)
          %kinds = previous_def.dup
          %kinds[{{n}}] = :has_one
          %kinds
        end

        def self.__saci_join_sql(assoc_name : String) : String?
          if assoc_name == {{n}}
            ad = Saci::Record.adapter_of(self.connection)
            base = Saci::Record.quote(self.table_name, ad)
            base_pk = Saci::Record.quote(self.__saci_primary_key, ad)
            target = Saci::Record.quote({{k}}.table_name, ad)
            {% if foreign_key %}
              fkq = Saci::Record.quote({{foreign_key.id.stringify}}, ad)
            {% else %}
              fkq = Saci::Record.quote(Saci::Record::Inflector.underscore(self.name.split("::").last) + "_id", ad)
            {% end %}
            "INNER JOIN " + target + " ON " + target + "." + fkq + " = " + base + "." + base_pk + {{k}}.__saci_tenant_join(target, ad)
          else
            previous_def
          end
        end
        {% if dependent %}
          def __saci_run_dependents : Nil
            previous_def
            {% if dependent.id.stringify == "destroy" %}
              if %one = self.{{name.id}}
                %one.destroy
              end
            {% elsif dependent.id.stringify == "delete_all" %}
              %pk_val = __saci_get_attr(self.class.__saci_primary_key)
              unless %pk_val.nil?
                {% if foreign_key %}
                  %fk_col = {{foreign_key.id.stringify}}
                {% else %}
                  %fk_col = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
                {% end %}
                %had = Saci::Record.adapter_of(self.class.connection)
                Saci::Record.exec_compat(
                  {{k}}.connection,
                  "DELETE FROM " + Saci::Record.quote({{k}}.table_name, %had) +
                    " WHERE " + Saci::Record.quote(%fk_col, %had) + " = ?",
                  [%pk_val] of Saci::Record::Value)
              end
            {% elsif dependent.id.stringify == "nullify" %}
              %pk_val = __saci_get_attr(self.class.__saci_primary_key)
              unless %pk_val.nil?
                {% if foreign_key %}
                  %fk_col = {{foreign_key.id.stringify}}
                {% else %}
                  %fk_col = "#{Saci::Record::Inflector.underscore(self.class.name.split("::").last)}_id"
                {% end %}
                %had = Saci::Record.adapter_of(self.class.connection)
                Saci::Record.exec_compat(
                  {{k}}.connection,
                  "UPDATE " + Saci::Record.quote({{k}}.table_name, %had) +
                    " SET " + Saci::Record.quote(%fk_col, %had) + " = NULL" +
                    " WHERE " + Saci::Record.quote(%fk_col, %had) + " = ?",
                  [%pk_val] of Saci::Record::Value)
              end
            {% elsif dependent.id.stringify == "restrict_with_exception" %}
              unless self.{{name.id}}.nil?
                raise Saci::Record::DeleteRestrictionError.new("Cannot delete #{self.class} because dependent {{name.id}} exists")
              end
            {% else %}
              raise Saci::Record::RecordNotSaved.new("Unsupported dependent option {{dependent}} on {{name.id}} (supported: :destroy, :delete_all, :nullify, :restrict_with_exception)")
            {% end %}
          end
        {% end %}
        {% end %}
      end
    end
  end
end

# Dirty tracking is a reopening of `Saci::Record::Base` (G10); kept in its
# own file to keep the core class readable and the diff reviewable.
require "./dirty"

require "./locking"

require "./nested_attributes"

require "./habtm"
