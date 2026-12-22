require "uuid"
require "uuid/json"
require "json"

module Saci
  module Record
    # Non-generic base of `Type(T)`, so converters for different Crystal
    # types can share one registry.
    abstract class TypeBase
      abstract def db_type(adapter : Adapter) : String

      # Converts an in-memory value of this converter's Crystal type to its
      # database form for *adapter*.
      def to_db_value(value : Object, adapter : Adapter) : Value
        raise NotImplementedError.new("#{self.class}#to_db_value")
      end

      # True when *value* is an instance of this converter's Crystal type.
      def accepts?(value : Object) : Bool
        false
      end

      # Distance from this converter's registered type to *name* (0 for the
      # registered type itself), or nil when this converter does not cover it.
      def type_depth_for(name : String) : Int32?
        nil
      end

      # Decodes a stored value into the converter's Crystal type.
      def from_db_value(raw : Value)
        raise NotImplementedError.new("#{self.class}#from_db_value")
      end

      # Decodes a stored value and renders it through `as_json`.
      def json_value(raw : Value) : JSON::Any
        return JSON::Any.new(nil) if raw.nil?
        value = from_db_value(raw)
        return JSON::Any.new(nil) if value.nil?
        json_for(value)
      end

      # Renders an in-memory value through `as_json`.
      def json_for(value : Object) : JSON::Any
        raise NotImplementedError.new("#{self.class}#json_for")
      end

      # Rebuilds a database-form value from its JSON representation (used
      # by audit restore).
      def from_json_value(json : JSON::Any, adapter : Adapter = :sqlite) : Value
        raw = json.raw
        value : Value = case raw
        when Nil     then nil
        when String  then raw
        when Bool    then raw
        when Int64   then raw
        when Int32   then raw
        when Float64 then raw
        when Array
          floats = [] of Float64
          numeric = true
          raw.each do |item|
            item_raw = item.raw
            case item_raw
            when Int64   then floats << item_raw.to_f64
            when Float64 then floats << item_raw
            else              numeric = false; break
            end
          end
          if numeric
            floats.as(Value)
          else
            raw.map { |item| item.raw.to_s }.as(Value)
          end
        when Hash
          json.to_json
        else
          raw.to_s
        end
        cast_value(value, adapter)
      end

      # Concrete (not abstract) on purpose: an abstract def here implemented
      # in the generic `Type(T)` fails to dispatch (compiler limitation).

      def read_value(rs : DB::ResultSet, adapter : Adapter) : Value
        raise NotImplementedError.new("#{self.class}#read_value")
      end

      def cast_value(raw : Value, adapter : Adapter = :sqlite) : Value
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
        value = read(rs, adapter)
        value.nil? ? nil : to_db(value, adapter)
      end

      def cast_value(raw : Value, adapter : Adapter = :sqlite) : Value
        return nil if raw.nil?
        value = from_db(raw)
        value.nil? ? nil : to_db(value, adapter)
      end

      def to_db_value(value : Object, adapter : Adapter) : Value
        if value.is_a?(T)
          to_db(value, adapter)
        else
          raise ArgumentError.new("Cannot encode #{value.inspect} (#{value.class}) as #{T}")
        end
      end

      def accepts?(value : Object) : Bool
        value.is_a?(T)
      end

      def type_depth_for(name : String) : Int32?
        {% begin %}
          case name
          when {{T.name.stringify}}
            0
          {% for sub in T.all_subclasses %}
          {% depth = 1 %}
          {% found = false %}
          {% for anc in sub.ancestors %}
            {% if !found %}
              {% if anc == T %}
                {% found = true %}
              {% else %}
                {% depth += 1 %}
              {% end %}
            {% end %}
          {% end %}
          when {{sub.name.stringify}}
            {{depth}}
          {% end %}
          else
            nil
          end
        {% end %}
      end

      def from_db_value(raw : Value)
        from_db(raw)
      end

      def json_for(value : Object) : JSON::Any
        if value.is_a?(T)
          as_json(value)
        else
          JSON::Any.new(value.to_s)
        end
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
      registry = @@type_registry.get(:acquire)
      if type = registry.types[name]?
        return type
      end
      best : TypeBase? = nil
      best_depth = Int32::MAX
      registry.types.each_value do |candidate|
        if depth = candidate.type_depth_for(name)
          if depth < best_depth
            best = candidate
            best_depth = depth
          end
        end
      end
      best
    end

    def self.registered_migration_type?(logical : Symbol) : TypeBase?
      @@type_registry.get(:acquire).logicals[logical]?
    end

    # The converter registered for *klass*, or its nearest registered
    # ancestor; raises when none is.
    def self.type_for(klass : T.class) : TypeBase forall T
      ensure_column_type_registered(klass)
      type = registered_type?(klass.name)
      unless type
        raise ArgumentError.new("No column type registered for #{klass}; call Saci::Record.register_type(#{klass}, ...) at boot")
      end
      type
    end

    # Decodes a stored or form value for *klass* back into `T`.
    def self.cast_custom(klass : T.class, value : Value) : T? forall T
      return nil if value.nil?
      converted = type_for(klass).from_db_value(value)
      converted.is_a?(T) ? converted : nil
    end

    # Encodes an in-memory value of *klass* into its database form for
    # *adapter*.
    def self.encode_custom(klass : T.class, value : T?, adapter : Adapter) : Value forall T
      return nil if value.nil?
      type_for(klass).to_db_value(value, adapter)
    end

    # The converter registered for the runtime type of *value*, if any.
    def self.custom_type_for(value : Object) : TypeBase?
      registry = @@type_registry.get(:acquire)
      if type = registry.types[value.class.name]?
        return type
      end
      if value.is_a?(Saci::Vector)
        register_vector_type!
        registry = @@type_registry.get(:acquire)
        if type = registry.types[value.class.name]?
          return type
        end
      end
      {% if @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Geo") %}
        if value.is_a?(Saci::Geo::Geometry)
          ensure_column_type_registered(Saci::Geo::Geometry)
          registry = @@type_registry.get(:acquire)
          if type = registry.types[value.class.name]?
            return type
          end
        end
      {% end %}
      registry.types.each_value do |candidate|
        return candidate if candidate.accepts?(value)
      end
      nil
    end

    # True when *value* is an instance of a type added with `register_type`
    # (or a built-in vector/geometry type).
    def self.registered_value?(value : Object) : Bool
      return false if value.is_a?(Value)
      !custom_type_for(value).nil?
    end

    # Converts any supported Crystal value into the `Value` union: built-in
    # values pass through, values of a registered type become their database
    # form for *adapter*.
    def self.to_value(value : Object, adapter : Adapter = :sqlite) : Value
      return value if value.is_a?(Value)
      if custom = custom_type_for(value)
        return custom.to_db_value(value, adapter)
      end
      raise ArgumentError.new("Unsupported attribute value #{value.inspect} (#{value.class}); register a column type for it with Saci::Record.register_type")
    end

    # JSON representation of *value* when its runtime type was added with
    # `register_type` (nil otherwise).
    def self.json_value_for(value : Object) : JSON::Any?
      return nil if value.is_a?(Value)
      if custom = custom_type_for(value)
        custom.json_for(value)
      end
    end

    # JSON representation of a stored/form value for the custom column type
    # *type_name* (nil when *type_name* is not a registered custom type).
    def self.custom_json(type_name : String?, value : Value) : JSON::Any?
      return nil unless type_name
      if custom = registered_type?(type_name)
        custom.json_value(value)
      end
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
