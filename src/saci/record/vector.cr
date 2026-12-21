require "json"

module Saci
  # An embedding vector (pgvector `vector`), the model column type of
  # `t.vector` columns:
  #
  # ```
  # class Report < ApplicationRecord
  #   column embedding : Saci::Vector
  # end
  #
  # report.embedding = Saci::Vector.new([0.1, 0.2, 0.3])
  # Report.nearest_neighbors(:embedding, query, k: 10, distance: :cosine)
  # ```
  #
  # Stored as `vector(n)` on PostgreSQL and as its text form (`[1,2,3]`)
  # on SQLite and MySQL.
  struct Vector
    include Enumerable(Float32)

    # Distance name → pgvector operator.
    OPERATORS = {cosine: "<=>", l2: "<->", euclidean: "<->", inner_product: "<#>", l1: "<+>", taxicab: "<+>"}

    getter values : Array(Float32)

    def initialize(@values : Array(Float32))
      @values.each do |v|
        raise ArgumentError.new("Saci::Vector values must be finite (got #{v})") unless v.finite?
      end
    end

    def self.new(values : Enumerable(Number)) : self
      new(values.map(&.to_f32).to_a)
    end

    def self.new(vector : Vector) : self
      vector
    end

    # Parses the pgvector text form (`[1,2,3]`, also valid JSON); nil when
    # the text is not a list of numbers.
    def self.parse?(text : String) : Vector?
      s = text.strip
      return nil unless s.starts_with?('[') && s.ends_with?(']')
      inner = s[1...-1].strip
      return new([] of Float32) if inner.empty?
      nums = inner.split(',').map { |part| part.strip.to_f32? }
      return nil if nums.any?(&.nil?)
      values = nums.compact
      values.all?(&.finite?) ? new(values) : nil
    end

    # Decodes the pgvector binary wire format (`int16` dimensions, `int16`
    # unused, then big-endian `float4` values).
    def self.from_binary?(bytes : Bytes) : Vector?
      return nil if bytes.size < 4
      io = IO::Memory.new(bytes)
      dims = io.read_bytes(UInt16, IO::ByteFormat::NetworkEndian)
      io.read_bytes(UInt16, IO::ByteFormat::NetworkEndian)
      return nil unless bytes.size == 4 + dims.to_i32 * 4
      new(Array(Float32).new(dims.to_i32) { io.read_bytes(Float32, IO::ByteFormat::NetworkEndian) })
    end

    def self.operator(distance : Symbol) : String
      OPERATORS[distance]? || raise ArgumentError.new("Unknown vector distance #{distance.inspect} (expected one of #{OPERATORS.keys.join(", ")})")
    end

    # Operator class of an HNSW / IVFFlat index for `distance`
    # (`vector_cosine_ops`, `vector_l2_ops`, `vector_ip_ops`, `vector_l1_ops`).
    def self.opclass(distance : Symbol) : String
      case distance
      when :cosine             then "vector_cosine_ops"
      when :l2, :euclidean     then "vector_l2_ops"
      when :inner_product, :ip then "vector_ip_ops"
      when :l1, :taxicab       then "vector_l1_ops"
      else
        raise ArgumentError.new("Unknown vector distance #{distance.inspect} (expected :cosine, :l2, :inner_product or :l1)")
      end
    end

    def dimensions : Int32
      @values.size
    end

    def size : Int32
      @values.size
    end

    def [](index : Int) : Float32
      @values[index]
    end

    def each(& : Float32 ->) : Nil
      @values.each { |v| yield v }
    end

    def to_a : Array(Float32)
      @values.dup
    end

    def to_s(io : IO) : Nil
      io << '['
      @values.each_with_index do |v, i|
        io << ',' if i > 0
        io << v
      end
      io << ']'
    end

    def to_json(json : JSON::Builder) : Nil
      json.array { @values.each { |v| json.number(v) } }
    end

    def ==(other : Vector) : Bool
      @values == other.values
    end

    def hash(hasher)
      @values.hash(hasher)
    end
  end

  module Record
    # Value stored in the `Value` union for a vector column.
    class VectorValue < CustomValue
      getter value : Saci::Vector

      def initialize(@value : Saci::Vector)
      end

      def to_db(adapter : Adapter) : Value
        @value.to_s
      end

      def as_json : JSON::Any
        JSON::Any.new(@value.values.map { |v| JSON::Any.new(v.to_f64) })
      end

      def to_s(io : IO) : Nil
        @value.to_s(io)
      end

      def ==(other : VectorValue) : Bool
        @value == other.value
      end

      def ==(other) : Bool
        false
      end

      def hash(hasher)
        @value.hash(hasher)
      end
    end

    # Column type of `Saci::Vector`.
    class VectorType < TypeBase
      def db_type(adapter : Adapter) : String
        adapter == :postgres ? "vector" : "TEXT"
      end

      def to_db(value : Saci::Vector, adapter : Adapter) : Value
        value.to_s
      end

      def from_db(raw : Value) : Saci::Vector?
        case raw = raw.as(Value)
        when String         then Saci::Vector.parse?(raw)
        when Bytes          then Saci::Vector.from_binary?(raw) || Saci::Vector.parse?(String.new(raw))
        when Array(Float64) then Saci::Vector.new(raw)
        when Array(Int32)   then Saci::Vector.new(raw)
        when Array(Int64)   then Saci::Vector.new(raw)
        when VectorValue    then raw.value
        else                     nil
        end
      rescue ArgumentError
        nil
      end

      def read(rs : DB::ResultSet, adapter : Adapter) : Saci::Vector?
        case raw = rs.read
        when Nil    then nil
        when Bytes  then Saci::Vector.from_binary?(raw) || Saci::Vector.parse?(String.new(raw))
        when String then Saci::Vector.parse?(raw)
        else             Saci::Vector.parse?(raw.to_s)
        end
      end

      def read_value(rs : DB::ResultSet, adapter : Adapter) : Value
        value = read(rs, adapter)
        value.nil? ? nil : VectorValue.new(value)
      end

      def cast_value(raw : Value) : Value
        value = raw.nil? ? nil : from_db(raw)
        value.nil? ? nil : VectorValue.new(value)
      end

      def as_json(value : Saci::Vector) : JSON::Any
        JSON::Any.new(value.values.map { |v| JSON::Any.new(v.to_f64) })
      end
    end

    def self.register_vector_type! : Nil
      unless registered_type?(Saci::Vector.name)
        register_builtin_type(Saci::Vector.name, VectorType.new)
      end
    end

    def self.type_for(klass : Saci::Vector.class) : VectorType
      register_vector_type!
      type = registered_type?(Saci::Vector.name) || raise ArgumentError.new(
        "No column type registered for #{klass}; call Saci::Record.register_type(#{klass}, ...) at boot")
      type.as(VectorType)
    end

    def self.cast_custom(klass : Saci::Vector.class, value : Value) : Saci::Vector?
      converted = type_for(klass).cast_value(value)
      converted.is_a?(VectorValue) ? converted.value : nil
    end

    def self.wrap_custom(value : Saci::Vector?, type : TypeBase) : Value
      value.nil? ? nil : VectorValue.new(value)
    end

    # SQL of a nearest-neighbor search: `{distance expression, ORDER BY
    # expression}`. `distance` is `:cosine`, `:l2` (`:euclidean`),
    # `:inner_product` or `:l1` (`:taxicab`). The inner-product distance is
    # reported as the inner product itself (pgvector's `<#>` is its
    # negation, which is what the ordering uses).
    def self.nearest_neighbors_sql(column_sql : String, vector : Saci::Vector, distance : Symbol) : Tuple(String, String)
      op = Saci::Vector.operator(distance)
      raise ArgumentError.new("nearest_neighbors: the query vector is empty") if vector.dimensions == 0
      order = "#{column_sql} #{op} '#{vector}'"
      dist = distance == :inner_product ? "((#{order}) * -1)::float8" : "(#{order})::float8"
      {dist, order}
    end

    class Query(T)
      # k-nearest-neighbor search over a pgvector column, closest first,
      # selecting the distance as `neighbor_distance`
      # (`record.neighbor_distance`). Rows with a NULL vector are skipped;
      # `k:` limits the result. PostgreSQL only.
      #
      # ```
      # Report.where(status: "open").nearest_neighbors(:embedding, vec, k: 10, distance: :cosine)
      # ```
      def nearest_neighbors(column : Symbol | String, vector, k : Int? = nil, distance : Symbol = :l2) : Query(T)
        ad = adapter
        unless ad == :postgres
          raise ArgumentError.new("nearest_neighbors needs PostgreSQL with pgvector (adapter: #{ad})")
        end
        col = qualified(column)
        dist, order = Record.nearest_neighbors_sql(col, Saci::Vector.new(vector), distance)
        q = where("#{col} IS NOT NULL").__saci_select_append(["#{dist} AS neighbor_distance"]).order_raw(order)
        k ? q.limit(k) : q
      end
    end

    class Base
      def self.nearest_neighbors(column : Symbol | String, vector, k : Int? = nil, distance : Symbol = :l2) : Query(self)
        all.nearest_neighbors(column, vector, k: k, distance: distance)
      end

      # Distance to the query vector of a record loaded through
      # `nearest_neighbors`, nil otherwise.
      def neighbor_distance : Float64?
        case v = read_attribute("neighbor_distance")
        when Float64 then v
        when Number  then v.to_f64
        when String  then v.to_f64?
        else              nil
        end
      end
    end

    class TableDefinition
      # pgvector column: `t.vector :embedding, dimensions: 1024` renders
      # `VECTOR(1024)` on PostgreSQL (after `enable_extension :vector`) and
      # `TEXT` elsewhere. Index it with
      # `t.index :embedding, using: :hnsw, opclass: :vector_cosine_ops`.
      def vector(name : String | Symbol, dimensions : Int32? = nil, null : Bool = true)
        @columns << ColumnDef.new(name.to_s, :vector, null, nil, false, size: dimensions)
      end
    end
  end
end
