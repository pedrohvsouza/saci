module Saci
  module Record
    # Raw SQL that returns rows, without a model:
    #
    # ```
    # Saci::Record.select_all("SELECT id, name FROM schools WHERE city_id = ?", [city.id])
    # # => [{"id" => 1_i64, "name" => "EE Central"}, ...]
    # Saci::Record.select_value("SELECT count(*) FROM schools")      # => 42_i64
    # Saci::Record.select_rows("SELECT name, capacity FROM schools") # => [["EE Central", 300_i64], ...]
    # Saci::Record.select_rows("SELECT name, area FROM sectors", as: {String, Float64})
    # # => [{"Centro", 2.5}, ...]
    # Saci::Record.select_rows("SELECT name, area FROM sectors", as: {name: String, area: Float64?})
    # # => [{name: "Centro", area: 2.5}, ...]
    # ```
    #
    # Placeholders are written `?` on every adapter (rewritten to `$n` on
    # PostgreSQL), binds go through `Record.to_db`, statements run on the
    # current connection (so `connected_to` and open transactions apply) and
    # are published as `sql.saci` events like every ORM query. Pass `db:` to
    # target another handle, e.g. `db: Event.connection`.
    #
    # Bind values may be given as an array or as trailing arguments
    # (`select_value(sql, 1, "a")`). An array argument is always the bind
    # list: to bind a single `Array(String)` value, wrap it (`[["a", "b"]]`).
    #
    # Raw SQL is never tenant-scoped (`acts_as_tenant`): filter by
    # `Saci::Tenant.current` yourself.
    def self.select_all(sql : String, args : Array = [] of Value, *, db : DB::Database | DB::Connection = connection) : Array(Hash(String, Value))
      rows = [] of Hash(String, Value)
      query_compat(db, sql, bind_values(args, db)) do |rs|
        rs.each { rows << read_row_hash(rs) }
      end
      rows
    end

    def self.select_all(sql : String, *args, db : DB::Database | DB::Connection = connection) : Array(Hash(String, Value))
      select_all(sql, args.to_a, db: db)
    end

    # First column of the first row (`nil` when there are no rows).
    #
    # Exact decimals such as PostgreSQL `numeric` are returned as
    # `BigDecimal` (arbitrary precision, no Float64 round-trip), so money
    # aggregates keep every digit. Pass `as: Float64` when approximate
    # float arithmetic is wanted; it converts through Float64 and may lose
    # low-order or very large digits.
    def self.select_value(sql : String, args : Array = [] of Value, *, db : DB::Database | DB::Connection = connection) : Value
      value : Value = nil
      query_compat(db, sql, bind_values(args, db)) do |rs|
        if rs.move_next && rs.column_count > 0
          value = read_generic(rs)
        end
      end
      value
    end

    def self.select_value(sql : String, *args, db : DB::Database | DB::Connection = connection) : Value
      select_value(sql, args.to_a, db: db)
    end

    # First column of the first row converted to `as` (e.g. `as: Float64`,
    # `as: BigDecimal` or `as: String`). Numeric driver values convert to
    # numeric targets; `Float64` is lossy for high-precision decimals.
    def self.select_value(sql : String, args : Array = [] of Value, *, as type : T.class, db : DB::Database | DB::Connection = connection) : T? forall T
      value : T? = nil
      query_compat(db, sql, bind_values(args, db)) do |rs|
        if rs.move_next && rs.column_count > 0
          value = read_typed_column(rs, type)
        end
      end
      value
    end

    def self.select_value(sql : String, *args, as type : T.class, db : DB::Database | DB::Connection = connection) : T? forall T
      select_value(sql, args.to_a, as: type, db: db)
    end

    # First column of every row.
    def self.select_values(sql : String, args : Array = [] of Value, *, db : DB::Database | DB::Connection = connection) : Array(Value)
      values = [] of Value
      query_compat(db, sql, bind_values(args, db)) do |rs|
        rs.each { values << read_first_column(rs) }
      end
      values
    end

    def self.select_values(sql : String, *args, db : DB::Database | DB::Connection = connection) : Array(Value)
      select_values(sql, args.to_a, db: db)
    end

    # Every row as an array of generic values. Exact decimals (such as
    # PostgreSQL `numeric`) are returned as `BigDecimal`; convert with
    # `as:` when a typed row is wanted.
    def self.select_rows(sql : String, args : Array = [] of Value, *, db : DB::Database | DB::Connection = connection) : Array(Array(Value))
      rows = [] of Array(Value)
      query_compat(db, sql, bind_values(args, db)) do |rs|
        rs.each { rows << read_row_array(rs) }
      end
      rows
    end

    # Every row read with the given driver types, as tuples
    # (`as: {String, Float64?}`) or named tuples (`as: {name: String}`).
    # Types are read as-is (`DB::ResultSet#read`) except that `Float64` /
    # `Float32` also accept exact numeric driver values (`PG::Numeric`,
    # `BigDecimal`) with a lossy conversion. Cast in SQL when another
    # target type is needed, or use untyped `select_rows` to keep exact
    # decimals as `BigDecimal`.
    def self.select_rows(sql : String, args : Array = [] of Value, *, as types : Tuple(*T), db : DB::Database | DB::Connection = connection) forall T
      rows = [] of typeof(read_typed_row(Pointer(DB::ResultSet).null.value, types))
      query_compat(db, sql, bind_values(args, db)) do |rs|
        rs.each { rows << read_typed_row(rs, types) }
      end
      rows
    end

    def self.select_rows(sql : String, args : Array = [] of Value, *, as types : NamedTuple, db : DB::Database | DB::Connection = connection)
      rows = [] of typeof(read_typed_row(Pointer(DB::ResultSet).null.value, types))
      query_compat(db, sql, bind_values(args, db)) do |rs|
        rs.each { rows << read_typed_row(rs, types) }
      end
      rows
    end

    def self.select_rows(sql : String, *args, db : DB::Database | DB::Connection = connection) : Array(Array(Value))
      select_rows(sql, args.to_a, db: db)
    end

    # Binds for raw SQL helpers, encoded for the target adapter.
    def self.bind_values(args : Array, db : DB::Database | DB::Connection) : Array(Value)
      ad = adapter_of(db)
      args.map { |v| to_db(v, ad).as(Value) }
    end

    # Reads one typed column. Float targets also accept exact numeric driver
    # values (`PG::Numeric`, `BigDecimal`) and convert through Float64/
    # Float32 (lossy for high-precision decimals); other types delegate to
    # the driver's `read(type)`.
    private def self.read_typed_column(rs : DB::ResultSet, type : T.class) : T forall T
      {% if T == Float64 || T == Float64? || T == Float32 || T == Float32? %}
        index = rs.next_column_index
        raw = rs.read
        if raw.is_a?(T)
          return raw
        end
        {% if @top_level.has_constant?("PG") %}
          if raw.is_a?(PG::Numeric)
            {% if T == Float64 || T == Float64? %}
              return raw.to_f64.as(T)
            {% else %}
              return raw.to_f32.as(T)
            {% end %}
          end
        {% end %}
        case raw
        when BigDecimal
          {% if T == Float64 || T == Float64? %}
            return raw.to_f64.as(T)
          {% else %}
            return raw.to_f32.as(T)
          {% end %}
        when Number
          {% if T == Float64 || T == Float64? %}
            return raw.to_f64.as(T)
          {% else %}
            return raw.to_f32.as(T)
          {% end %}
        else
          raise DB::ColumnTypeMismatchError.new(
            context: "#{self.class}#read_typed_column",
            column_index: index,
            column_name: rs.column_name(index),
            column_type: raw.class.to_s,
            expected_type: T.to_s)
        end
      {% else %}
        rs.read(type)
      {% end %}
    end

    private def self.read_typed_row(rs : DB::ResultSet, types : Tuple(*T)) forall T
      {% begin %}
        Tuple.new(
          {% for type in T %}
            read_typed_column(rs, {{type.instance}}),
          {% end %}
        )
      {% end %}
    end

    private def self.read_typed_row(rs : DB::ResultSet, types : NamedTuple)
      rs.read(**types)
    end

    private def self.read_row_hash(rs : DB::ResultSet) : Hash(String, Value)
      row = {} of String => Value
      i = 0
      total = rs.column_count
      while i < total
        name = rs.column_name(i)
        value = read_generic(rs)
        row[name] = value unless row.has_key?(name)
        i += 1
      end
      row
    end

    private def self.read_row_array(rs : DB::ResultSet) : Array(Value)
      row = [] of Value
      i = 0
      total = rs.column_count
      while i < total
        row << read_generic(rs)
        i += 1
      end
      row
    end

    private def self.read_first_column(rs : DB::ResultSet) : Value
      read_generic(rs)
    end

    class Query(T)
      # Runs a full SELECT and loads every row as `T` (see
      # `Base.find_by_sql`).
      def __saci_find_by_sql(sql : String, args : Array(Value)) : Array(T)
        ad = adapter
        sti_column = sti_dispatch_column
        col_types : Hash(String, String)? = nil
        if sti_column
          merged = {} of String => String
          @klass.__saci_column_names.each { |(n, t)| merged[n] = t }
          @klass.sti_names.each do |sti_name|
            next unless entry = Record.sti_class(sti_name)
            entry.columns.call.each { |(n, t)| merged[n] ||= t }
          end
          col_types = merged
        end
        results = [] of T
        Record.query_compat(@klass.connection, sql, args) do |rs|
          layout : Array(LoadColumn)? = nil
          rs.each do
            row_layout = layout ||= build_load_columns(rs, col_types)
            results << (sti_column ? load_sti_row(rs, ad, row_layout, sti_column) : load_plan_row(rs, ad, row_layout))
          end
        end
        results
      end
    end

    class Base
      # Loads model instances from a hand-written SELECT (Rails
      # `find_by_sql`). Columns the model declares are read with their
      # declared types; any other selected column is kept as an extra
      # (`record["distance"]`). STI rows are instantiated as the class named
      # by their type column. No default scope is applied, and neither is
      # the `acts_as_tenant` condition: filter by `Saci::Tenant.current`
      # yourself.
      #
      # ```
      # Sector.find_by_sql("SELECT s.*, ST_Area(s.geom) AS area FROM sectors s WHERE s.city_id = ?", [city.id])
      # ```
      def self.find_by_sql(sql : String, args : Array = [] of Value) : Array(self)
        conn = connection
        Query(self).new(self).__saci_find_by_sql(sql, Record.bind_values(args, conn))
      end

      def self.find_by_sql(sql : String, *args) : Array(self)
        find_by_sql(sql, args.to_a)
      end
    end
  end
end

class DB::ResultSet
  private def __saci_read_float(index : Int32, value) : Float64
    case value
    when Float64
      value
    when BigDecimal
      value.to_f64
    when Number
      value.to_f64
    else
      {% if @top_level.has_constant?("PG") %}
        if value.is_a?(PG::Numeric)
          return value.to_f64
        end
      {% end %}
      raise DB::ColumnTypeMismatchError.new(
        context: "#{self.class}#read",
        column_index: index,
        column_name: column_name(index),
        column_type: value.class.to_s,
        expected_type: "Float64")
    end
  end

  # Reads a `Float64`, also accepting exact numeric driver values
  # (`PG::Numeric`, `BigDecimal`) through a lossy Float64 conversion.
  def read(type : Float64.class) : Float64
    index = next_column_index
    __saci_read_float(index, read)
  end

  # Reads a nullable `Float64` with the same numeric conversion.
  def read(type : Float64?.class) : Float64?
    index = next_column_index
    value = read
    value.nil? ? nil : __saci_read_float(index, value)
  end
end
