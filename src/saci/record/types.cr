require "uuid"
require "uuid/json"
require "json"

module Saci
  module Record
    # Non-generic base of `Type(T)`, so converters for different Crystal
    # types can share one registry.
    abstract class TypeBase
      abstract def db_type(adapter : Adapter) : String

      # Concrete (not abstract) on purpose: an abstract def here implemented
      # in the generic `Type(T)` fails to dispatch (compiler limitation).

      def read_value(rs : DB::ResultSet, adapter : Adapter) : Value
        raise NotImplementedError.new("#{self.class}#read_value")
      end

      def cast_value(raw : Value) : Value
        raise NotImplementedError.new("#{self.class}#cast_value")
      end
    end

    # Converter for a custom model column type. Subclass it for the Crystal
    # type `T`, then register it once at boot:
    #
    # ```
    # record Money, cents : Int64
    #
    # class MoneyType < Saci::Record::Type(Money)
    #   def db_type(adapter : Saci::Record::Adapter) : String
    #     adapter == :postgres ? "BIGINT" : "INTEGER"
    #   end
    #
    #   def to_db(value : Money, adapter : Saci::Record::Adapter) : Saci::Record::Value
    #     value.cents
    #   end
    #
    #   def from_db(raw : Saci::Record::Value) : Money?
    #     Saci::Record.to_i64(raw).try { |cents| Money.new(cents) }
    #   end
    # end
    #
    # Saci::Record.register_type(Money, MoneyType.new, migration_type: :money_cents)
    #
    # class Product < ApplicationRecord
    #   column id : Int64, primary: true
    #   column price : Money
    # end
    # ```
    #
    # `to_db` must return a built-in `Value` (never another custom value).
    # `from_db` receives whatever the driver or the caller supplied (a
    # stored value, a form string, a fixture value) and returns nil when
    # it cannot be converted. Override `read` to decode a driver-specific
    # object, and `as_json` to control serialization (default: `to_s`).
    abstract class Type(T) < TypeBase
      abstract def to_db(value : T, adapter : Adapter) : Value
      abstract def from_db(raw : Value) : T?

      def read(rs : DB::ResultSet, adapter : Adapter) : T?
        raw = Record.read_generic(rs)
        raw.nil? ? nil : from_db(raw)
      end

      def as_json(value : T) : JSON::Any
        JSON::Any.new(value.to_s)
      end

      def read_value(rs : DB::ResultSet, adapter : Adapter) : Value
        Record.wrap_custom(read(rs, adapter), self)
      end

      def cast_value(raw : Value) : Value
        value = raw.is_a?(TypedValue(T)) ? raw.value : (raw.nil? ? nil : from_db(raw))
        Record.wrap_custom(value, self)
      end
    end

    # A custom-typed attribute as it travels through the `Value` union
    # (dirty tracking, `read_attribute`, `where` binds, serializers).
    abstract class CustomValue
      abstract def to_db(adapter : Adapter) : Value
      abstract def as_json : JSON::Any
    end

    class TypedValue(T) < CustomValue
      getter value : T
      getter type : Type(T)

      def initialize(@value : T, @type : Type(T))
      end

      def to_db(adapter : Adapter) : Value
        @type.to_db(@value, adapter)
      end

      def as_json : JSON::Any
        @type.as_json(@value)
      end

      def to_s(io : IO) : Nil
        @value.to_s(io)
      end

      def ==(other : TypedValue(T)) : Bool
        @value == other.value
      end

      def ==(other) : Bool
        false
      end

      def hash(hasher)
        @value.hash(hasher)
      end
    end

    # Immutable snapshot of the registered custom column types. Writes
    # copy both maps under `@@types_mutex` and publish a new snapshot;
    # reads are lock-free and see a consistent pair.
    class TypeRegistry
      getter types : Hash(String, TypeBase)
      getter logicals : Hash(Symbol, TypeBase)

      def initialize(@types : Hash(String, TypeBase), @logicals : Hash(Symbol, TypeBase))
      end
    end

    @@type_registry = Atomic(TypeRegistry).new(TypeRegistry.new({} of String => TypeBase, {} of Symbol => TypeBase))
    @@types_present = Atomic(Bool).new(false)
    @@types_mutex = Mutex.new

    # Registers the converter of built-in custom column types (Vector, Geo)
    # when a model declares or reads one. Other custom types are registered
    # explicitly at boot.
    def self.ensure_column_type_registered(klass : T.class) : Nil forall T
      {% begin %}
        {% tn = T.name(generic_args: false).stringify %}
        {% if tn == "Saci::Vector" %}
          register_vector_type!
        {% elsif tn.starts_with?("Saci::Geo::") %}
          ensure_geo_column_type({{tn}})
        {% end %}
      {% end %}
    end

    # Registers a built-in converter (Vector, Geo) that does not use the
    # generic `Type(T)` hierarchy.
    def self.register_builtin_type(name : String, type : TypeBase) : Nil
      @@types_mutex.synchronize do
        current = @@type_registry.get(:relaxed)
        updated = current.types.dup
        updated[name] = type
        @@type_registry.set(TypeRegistry.new(updated, current.logicals), :release)
        @@types_present.set(true, :release)
      end
    end

    # Registers a converter for the Crystal type *klass*, making
    # `column name : Klass` available to every model. `migration_type:`
    # also makes the type usable in migrations (`t.column :price,
    # :money_cents`), rendered through `Type#db_type`.
    def self.register_type(klass : T.class, type : Type(T), migration_type : Symbol? = nil) : Nil forall T
      if (logical = migration_type) && builtin_logical?(logical)
        raise ArgumentError.new("register_type #{klass}: :#{logical} is a built-in column type")
      end
      @@types_mutex.synchronize do
        current = @@type_registry.get(:relaxed)
        updated_types = current.types.dup
        updated_types[klass.name] = type
        updated_logicals = if logical
                             loc = current.logicals.dup
                             loc[logical] = type
                             loc
                           else
                             current.logicals
                           end
        @@type_registry.set(TypeRegistry.new(updated_types, updated_logicals), :release)
        @@types_present.set(true, :release)
      end
    end

    def self.types_registered? : Bool
      @@types_present.get(:acquire)
    end

    def self.registered_type?(name : String) : TypeBase?
      @@type_registry.get(:acquire).types[name]?
    end

    def self.registered_migration_type?(logical : Symbol) : TypeBase?
      @@type_registry.get(:acquire).logicals[logical]?
    end

    # The converter registered for *klass*; raises when none is.
    def self.type_for(klass : T.class) : Type(T) forall T
      ensure_column_type_registered(klass)
      type = registered_type?(klass.name)
      unless type
        raise ArgumentError.new("No column type registered for #{klass}; call Saci::Record.register_type(#{klass}, ...) at boot")
      end
      type.as(Type(T))
    end

    # `T` comes from the converter alone: for a type registered on an
    # abstract base class the value is a subclass instance (a virtual type).
    def self.wrap_custom(value, type : Type(T)) : Value forall T
      value.nil? ? nil : TypedValue(T).new(value, type)
    end

    # Converts any value assigned to a custom column into `T`.
    def self.cast_custom(klass : T.class, value : Value) : T? forall T
      case value
      when Nil           then nil
      when TypedValue(T) then value.value
      else                    type_for(klass).from_db(value)
      end
    end

    # Converts any supported Crystal value into the `Value` union: built-in
    # values pass through, values of a registered type are wrapped.
    def self.to_value(v) : Value
      return v if v.is_a?(Value)
      custom_value?(v) || raise ArgumentError.new("Unsupported attribute value #{v.inspect} (#{v.class}); register a column type for it with Saci::Record.register_type")
    end

    # Wraps *v* when its type was added with `register_type`.
    def self.custom_value?(v) : CustomValue?
      return nil if v.is_a?(Value)
      registered_wrap(v)
    end

    private def self.registered_wrap(v : T) : CustomValue? forall T
      {% begin %}
        {% tn = T.name(generic_args: false).stringify %}
        {% if tn == "Saci::Vector" %}
          registered_type?(T.name) ? VectorValue.new(v) : nil
        {% elsif tn.starts_with?("Saci::Geo::") %}
          registered_type?(T.name) ? Saci::Geo::GeoValue.new(v) : nil
        {% else %}
          if type = registered_type?(T.name)
            TypedValue(T).new(v, type.as(Type(T)))
          end
        {% end %}
      {% end %}
    end

    BUILTIN_LOGICALS = {
      :string, :text, :integer, :bigint, :smallint, :float, :real, :decimal,
      :date, :json, :boolean, :datetime, :enum, :string_array, :integer_array,
      :bigint_array, :float_array, :serial,
    }

    def self.builtin_logical?(logical : Symbol) : Bool
      BUILTIN_LOGICALS.includes?(logical) || NativeTypes.extended?(logical)
    end

    def self.to_uuid(v : Value) : UUID?
      case v
      when Nil    then nil
      when UUID   then v
      when String then UUID.parse?(v.strip)
      when Bytes
        if v.size == 16
          UUID.new(v)
        else
          UUID.parse?(String.new(v).strip)
        end
      else nil
      end
    end

    def self.to_i16(v : Value) : Int16?
      case v
      when Nil    then nil
      when Number then v.to_i16
      when String then v.strip.to_i16?
      when Bool   then v ? 1_i16 : 0_i16
      else             nil
      end
    rescue OverflowError
      nil
    end

    def self.to_f32(v : Value) : Float32?
      case v
      when Nil    then nil
      when Number then v.to_f32
      when String then v.strip.to_f32?
      when Bool   then v ? 1.0_f32 : 0.0_f32
      else             nil
      end
    end

    def self.to_int32_array(v : Value) : Array(Int32)?
      json_elements(v).try { |els| int32_elements(els) }
    end

    def self.to_int64_array(v : Value) : Array(Int64)?
      json_elements(v).try { |els| int64_elements(els) }
    end

    def self.to_float64_array(v : Value) : Array(Float64)?
      json_elements(v).try { |els| float64_elements(els) }
    end

    def self.int32_elements(els : Array(JSON::Any)) : Array(Int32)?
      els.compact_map { |e| e.as_i64?.try(&.to_i32) || e.as_f?.try(&.to_i32) || e.as_s?.try(&.strip.to_i32?) }
    rescue OverflowError
      nil
    end

    def self.int64_elements(els : Array(JSON::Any)) : Array(Int64)?
      els.compact_map { |e| e.as_i64? || e.as_f?.try(&.to_i64) || e.as_s?.try(&.strip.to_i64?) }
    rescue OverflowError
      nil
    end

    def self.float64_elements(els : Array(JSON::Any)) : Array(Float64)
      els.compact_map { |e| e.as_f? || e.as_i64?.try(&.to_f64) || e.as_s?.try(&.strip.to_f64?) }
    end

    private def self.json_elements(v : Value) : Array(JSON::Any)?
      case v
      when Nil            then nil
      when Array(Int32)   then v.map { |e| JSON::Any.new(e.to_i64) }
      when Array(Int64)   then v.map { |e| JSON::Any.new(e) }
      when Array(Float64) then v.map { |e| JSON::Any.new(e) }
      when Array(String)  then v.map { |e| JSON::Any.new(e) }
      when String         then parse_json_array(v)
      when Bytes          then parse_json_array(String.new(v))
      else                     nil
      end
    end

    def self.parse_json_array(s : String) : Array(JSON::Any)?
      return nil if s.strip.empty?
      JSON.parse(s).as_a?
    rescue JSON::ParseException
      nil
    end

    # Flattens a driver array (crystal-pg decodes `int4[]` and friends into
    # recursive array aliases) into JSON scalars; NULL elements are dropped.
    def self.driver_array_elements(arr : Array) : Array(JSON::Any)
      out = [] of JSON::Any
      arr.each do |e|
        case e
        when Int    then out << JSON::Any.new(e.to_i64)
        when Float  then out << JSON::Any.new(e.to_f64)
        when String then out << JSON::Any.new(e)
        end
      end
      out
    end

    def self.to_string_hash(v : Value) : Hash(String, String)?
      case v
      when Nil                  then nil
      when Hash(String, String) then v
      when String               then parse_string_hash?(v)
      when Bytes                then parse_string_hash?(String.new(v))
      else                           nil
      end
    end

    def self.parse_string_hash?(s : String) : Hash(String, String)?
      return nil if s.strip.empty?
      obj = JSON.parse(s).as_h?
      return nil unless obj
      h = {} of String => String
      obj.each { |k, val| h[k] = val.as_s? || val.to_json unless val.raw.nil? }
      h
    rescue JSON::ParseException
      nil
    end

    # `hstore` text literal: `"a"=>"1", "b"=>"2"`.
    def self.hstore_literal(h : Hash(String, String)) : String
      String.build do |io|
        h.each_with_index do |(k, val), i|
          io << ", " if i > 0
          io << '"' << hstore_escape(k) << "\"=>\"" << hstore_escape(val) << '"'
        end
      end
    end

    private def self.hstore_escape(s : String) : String
      s.gsub('\\', "\\\\").gsub('"', "\\\"")
    end

    # Decodes the binary `hstore` wire format (crystal-pg hands unknown
    # extension types over as raw bytes). NULL values are dropped.
    def self.decode_hstore_binary(bytes : Bytes) : Hash(String, String)?
      io = IO::Memory.new(bytes)
      count = io.read_bytes(Int32, IO::ByteFormat::NetworkEndian)
      h = {} of String => String
      count.times do
        klen = io.read_bytes(Int32, IO::ByteFormat::NetworkEndian)
        key = io.read_string(klen)
        vlen = io.read_bytes(Int32, IO::ByteFormat::NetworkEndian)
        h[key] = io.read_string(vlen) unless vlen < 0
      end
      h
    rescue IO::EOFError
      nil
    end
  end
end
