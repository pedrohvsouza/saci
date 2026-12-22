require "csv"

module Saci
  module Record
    COPY_FORMATS = {:csv, :text, :binary}

    # Bulk-loads rows into `table` (PostgreSQL `COPY ... FROM STDIN`).
    #
    # The source is either an `IO` in the given `format` (`:csv`, `:text`
    # or `:binary`, with optional `header:`, `delimiter:` and `null:`,
    # exactly like the `COPY` options) or an `Enumerable` of rows, each an
    # `Array`/`Tuple` of values in `columns` order. Rows are encoded as CSV
    # (`nil` is `NULL`, `Time` is sent in UTC, `Bytes` as `bytea` hex,
    # arrays as array literals). Rows may contain `Saci::Geo` geometries
    # when `saci/geo` is loaded: PostgreSQL receives EWKT using the
    # geometry's own SRID, then the `srid:` option, then the target column's
    # declared SRID; SQLite/MySQL stores EWKB bytes. Returns the number of
    # rows loaded.
    #
    # ```
    # File.open("sectors.csv") do |io|
    #   Saci::Record.copy_from("raw_sectors", [:code, :name, :population], io, header: true)
    # end
    # Saci::Record.copy_from(:raw_schools, %w[code name], [{"1", "EE Central"}, {"2", "EE Norte"}])
    # Saci::Record.copy_from("staging.edges", [:geom], [[line_string]], srid: 4674)
    # ```
    #
    # On SQLite and MySQL (no `COPY`) the rows are inserted with multi-row
    # `INSERT` statements of up to `batch_size` rows inside one
    # transaction. An IO source is parsed in Crystal there: values are
    # inserted as text (the column affinity converts them), an empty CSV
    # field (or the `null:` string) is `NULL` and `:binary` is not
    # supported. `Model.copy_from` converts values to the model's column
    # types first.
    #
    # Runs on the current connection (inside an open transaction when
    # there is one) and is logged as one `sql.saci` event. The `pg` driver
    # must be required by the app, as for any PostgreSQL connection.
    def self.copy_from(table : String | Symbol, columns : Array, source : IO, *, format : Symbol = :csv, header : Bool = false, delimiter : Char? = nil, null : String? = nil, batch_size : Int32 = 1000, db : DB::Database | DB::Connection = connection) : Int64
      cols = copy_columns(columns)
      check_copy_format!(format)
      ad = adapter_of(db)
      if ad == :postgres
        copy_in_compat(db, copy_sql(ad, table, cols, format, header, delimiter, null)) do |io|
          IO.copy(source, io)
        end
      else
        if format == :binary
          raise ArgumentError.new("copy_from format: :binary needs PostgreSQL (got #{ad})")
        end
        batcher = CopyBatcher.new(db, table, cols, batch_size)
        batcher.run do
          each_copy_row(source, format, header, delimiter, null) do |row|
            if row.size != cols.size
              raise ArgumentError.new("copy_from: row has #{row.size} fields, expected #{cols.size} (#{cols.join(", ")})")
            end
            batcher << row.map(&.as(Value))
          end
        end
      end
    end

    def self.copy_from(table : String | Symbol, columns : Array, rows : Enumerable, *, batch_size : Int32 = 1000, srid : Int32? = nil, db : DB::Database | DB::Connection = connection) : Int64
      cols = copy_columns(columns)
      ad = adapter_of(db)
      if ad == :postgres
        column_srids = copy_column_srids(db, table, cols, srid)
        copy_in_compat(db, copy_sql(ad, table, cols, :csv, false, nil, nil)) do |io|
          rows.each { |row| write_copy_csv_row(io, row, cols.size, srid: srid, column_srids: column_srids, columns: cols) }
        end
      else
        batcher = CopyBatcher.new(db, table, cols, batch_size)
        batcher.run do
          rows.each do |row|
            values = [] of Value
            copy_each_value(row, cols) { |v| values << copy_value(v, ad) }
            batcher << values
          end
        end
      end
    end

    # Bulk-loads hashes/named tuples using their keys as the columns.
    def self.copy_from(table : String | Symbol, rows : Enumerable, *, batch_size : Int32 = 1000, srid : Int32? = nil, db : DB::Database | DB::Connection = connection) : Int64
      unless rows.is_a?(Indexable)
        raise ArgumentError.new("copy_from: pass columns: when rows are not an Array")
      end
      cols = [] of String
      rows.each do |row|
        case row
        when Hash, NamedTuple
          row.each_key { |k| cols << k.to_s unless cols.includes?(k.to_s) }
        else
          raise ArgumentError.new("copy_from: pass columns: for positional rows (got #{row.class})")
        end
      end
      raise ArgumentError.new("copy_from needs at least one column") if cols.empty?
      copy_from(table, cols, rows, batch_size: batch_size, srid: srid, db: db)
    end

    # Yields one value per column from a positional row or a `Hash`/
    # `NamedTuple` keyed by column name.
    private def self.copy_each_value(row, cols : Array(String), &) : Nil
      case row
      when NamedTuple
        cols.each { |col| yield row[col]? }
      when Hash
        cols.each do |col|
          found = nil
          row.each do |k, v|
            if k.to_s == col
              found = v
              break
            end
          end
          yield found
        end
      when Indexable
        if row.size != cols.size
          raise ArgumentError.new("copy_from: row has #{row.size} values, expected #{cols.size} (#{cols.join(", ")})")
        end
        row.each { |v| yield v }
      else
        raise ArgumentError.new("copy_from rows must be Array, Tuple, Hash or NamedTuple (got #{row.class})")
      end
    end

    # Converts one bulk-load value for `adapter`; geometries become EWKT
    # (PostgreSQL) or EWKB bytes (other adapters).
    private def self.copy_value(v, adapter : Adapter) : Value
      {% if @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Geo") %}
        if v.is_a?(Saci::Geo::Geometry)
          return adapter == :postgres ? v.to_s : v.to_ewkb
        end
      {% end %}
      to_db(v, adapter)
    end

    # Declared SRIDs of `table`'s geometry columns (PostgreSQL), used as
    # the fallback when a geometry has no SRID and no `srid:` option was
    # given. Queries the catalog without publishing an extra `sql.saci`
    # event; empty when PostGIS is absent or the table has no geometry.
    def self.copy_column_srids(db : DB::Database | DB::Connection, table : String | Symbol, columns : Array(String), explicit_srid : Int32? = nil) : Hash(String, Int32)
      srids = {} of String => Int32
      return srids if explicit_srid || columns.empty? || adapter_of(db) != :postgres
      if db.is_a?(DB::Connection)
        copy_query_column_srids(db, table, srids)
      elsif tx = tx_for_database(db)
        copy_query_column_srids(tx, table, srids)
      else
        begin
          db.using_connection { |conn| copy_query_column_srids(conn, table, srids) }
        rescue
          srids.clear
        end
      end
      srids
    end

    private def self.copy_query_column_srids(conn : DB::Connection, table : String | Symbol, srids : Hash(String, Int32)) : Nil
      return if conn.scalar("SELECT to_regclass('geometry_columns')").nil?
      conn.query(
        "SELECT g.f_geometry_column::text, g.srid FROM geometry_columns g " \
        "WHERE to_regclass(quote_ident(g.f_table_schema) || '.' || quote_ident(g.f_table_name)) = to_regclass($1::text)",
        table.to_s
      ) do |rs|
        rs.each do
          col = rs.read(String)
          srid = rs.read(Int32)
          srids[col] = srid
          srids[col.downcase] = srid
        end
      end
    rescue
      srids.clear
    end

    # The `COPY ... FROM STDIN` statement for the given options.
    def self.copy_sql(adapter : Adapter, table : String | Symbol, columns : Array(String), format : Symbol = :csv, header : Bool = false, delimiter : Char? = nil, null : String? = nil) : String
      check_copy_format!(format)
      opts = ["FORMAT #{format}"]
      opts << "HEADER true" if header
      opts << "DELIMITER #{copy_literal(delimiter.to_s)}" if delimiter
      opts << "NULL #{copy_literal(null)}" if null
      cols = columns.map { |c| quote(c, adapter) }.join(", ")
      "COPY #{quote(table, adapter)} (#{cols}) FROM STDIN WITH (#{opts.join(", ")})"
    end

    # Runs a `COPY ... FROM STDIN` statement, yielding a buffered IO that
    # receives the data. Returns the server's row count. Raises when the
    # server rejects the data; if the block raises, the COPY is aborted
    # (nothing is loaded) and the error is re-raised.
    def self.copy_in_compat(db : DB::Database | DB::Connection, sql : String, &block : IO ->) : Int64
      if db.is_a?(DB::Connection)
        pg_copy_in(db, sql, block)
      elsif tx = tx_for_database(db)
        pg_copy_in(tx, sql, block)
      else
        count = 0_i64
        db.using_connection { |conn| count = pg_copy_in(conn, sql, block) }
        count
      end
    end

    private def self.pg_copy_in(conn : DB::Connection, sql : String, feed : Proc(IO, Nil)) : Int64
      {% if @top_level.has_constant?("PG") %}
        pg = conn.as?(PG::Connection) || raise ArgumentError.new("COPY needs a PostgreSQL connection (got #{conn.class})")
        copy = pg.exec_copy(sql)
        pq = pg.@connection
        writer = CopyBuffer.new(copy)
        begin
          feed.call(writer)
          writer.flush
        rescue ex
          abort_pg_copy(pq, ex)
          raise ex
        end
        pq.send_copy_done_message
        done = pq.expect_frame(PQ::Frame::CommandComplete)
        pq.expect_frame(PQ::Frame::ReadyForQuery)
        done.rows_affected
      {% else %}
        raise NotImplementedError.new("COPY needs the pg driver: add `require \"pg\"` to your app")
      {% end %}
    end

    # Sends `CopyFail` so the server discards the rows sent so far, then
    # drains its error so the connection stays usable.
    private def self.abort_pg_copy(pq, ex : Exception) : Nil
      msg = "COPY aborted by the client: #{ex.message}"
      soc = pq.soc
      soc.write_byte('f'.ord.to_u8)
      soc.write_bytes(msg.bytesize + 5, IO::ByteFormat::BigEndian)
      soc << msg
      soc.write_byte(0_u8)
      soc.flush
      pq.read
    rescue
    end

    private def self.copy_columns(columns : Array) : Array(String)
      cols = columns.map(&.to_s)
      raise ArgumentError.new("copy_from needs at least one column") if cols.empty?
      cols
    end

    private def self.check_copy_format!(format : Symbol) : Nil
      unless COPY_FORMATS.includes?(format)
        raise ArgumentError.new("Unknown copy_from format #{format.inspect} (expected :csv, :text or :binary)")
      end
    end

    private def self.copy_literal(s : String) : String
      "'#{s.gsub("'", "''")}'"
    end

    # Writes one row in PostgreSQL CSV form. Geometry values encode as
    # EWKT with their own SRID, else `srid:`, else their column's declared
    # SRID (`column_srids` keyed by `columns`).
    def self.write_copy_csv_row(io : IO, row, size : Int32, *, srid : Int32? = nil, column_srids : Hash(String, Int32)? = nil, columns : Array(String)? = nil) : Nil
      keyed = row.is_a?(Hash) || row.is_a?(NamedTuple)
      if keyed
        cols = columns || raise ArgumentError.new("copy_from: columns: are required for Hash/NamedTuple rows")
        unless cols.size == size
          raise ArgumentError.new("copy_from: row has #{cols.size} values, expected #{size}")
        end
      elsif row.size != size
        raise ArgumentError.new("copy_from: row has #{row.size} values, expected #{size}")
      end
      first = true
      index = 0
      if row.is_a?(Hash) || row.is_a?(NamedTuple)
        cols = columns.not_nil!
        copy_each_value(row, cols) do |v|
          io << ',' unless first
          first = false
          column_srid = nil.as(Int32?)
          col = cols[index]
          column_srid = column_srids.try(&.[col]?) || column_srids.try(&.[col.downcase]?)
          write_copy_csv_field(io, v, srid: srid, column_srid: column_srid)
          index += 1
        end
      else
        row.each do |v|
          io << ',' unless first
          first = false
          column_srid = nil.as(Int32?)
          if col = columns.try(&.[index]?)
            column_srid = column_srids.try(&.[col]?) || column_srids.try(&.[col.downcase]?)
          end
          write_copy_csv_field(io, v, srid: srid, column_srid: column_srid)
          index += 1
        end
      end
      io << '\n'
    end

    private def self.write_copy_csv_field(io : IO, v, *, srid : Int32? = nil, column_srid : Int32? = nil) : Nil
      case v
      when Nil
      when Bool then io << (v ? 't' : 'f')
      when Int  then io << v
      when Float
        io << (v.nan? ? "NaN" : v.infinite? ? (v > 0 ? "Infinity" : "-Infinity") : v.to_s)
      when BigDecimal then io << v.to_s
      when Time       then io << v.to_utc.to_s("%Y-%m-%d %H:%M:%S.%6N+00")
      when Bytes      then io << "\\x" << v.hexstring
      when Symbol     then copy_csv_quote(io, v.to_s)
      when String     then copy_csv_quote(io, v)
      when Array      then copy_csv_quote(io, pg_array_literal(v))
      when JSON::Any  then copy_csv_quote(io, v.to_json)
      else
        {% if @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Geo") %}
          if v.is_a?(Saci::Geo::Geometry)
            copy_csv_quote(io, copy_geometry_text(v, srid: srid, column_srid: column_srid))
          else
            copy_csv_quote(io, v.to_s)
          end
        {% else %}
          copy_csv_quote(io, v.to_s)
        {% end %}
      end
    end

    private def self.copy_geometry_text(geom, *, srid : Int32? = nil, column_srid : Int32? = nil) : String
      effective = geom.srid || srid || column_srid
      body = geom.to_wkt
      effective ? "SRID=#{effective};#{body}" : body
    end

    private def self.copy_csv_quote(io : IO, s : String) : Nil
      io << '"'
      s.each_char do |c|
        io << '"' if c == '"'
        io << c
      end
      io << '"'
    end

    private def self.pg_array_literal(values : Array) : String
      String.build do |s|
        s << '{'
        values.each_with_index do |v, i|
          s << ',' if i > 0
          case v
          when Nil then s << "NULL"
          when Int, Float, Bool
            s << v
          else
            s << '"'
            v.to_s.each_char do |c|
              s << '\\' if c == '"' || c == '\\'
              s << c
            end
            s << '"'
          end
        end
        s << '}'
      end
    end

    # Parses a COPY-formatted IO in Crystal (adapters without `COPY`).
    def self.each_copy_row(io : IO, format : Symbol, header : Bool, delimiter : Char?, null : String?, & : Array(String?) ->) : Nil
      null_string = null || (format == :text ? "\\N" : "")
      skip = header
      if format == :csv
        CSV::Parser.new(io, delimiter || ',').each_row do |fields|
          if skip
            skip = false
            next
          end
          next if fields.empty?
          yield fields.map { |f| f == null_string ? nil : f }
        end
      else
        sep = delimiter || '\t'
        io.each_line(chomp: true) do |line|
          if skip
            skip = false
            next
          end
          next if line.empty?
          break if line == "\\."
          yield line.split(sep).map { |f| f == null_string ? nil : unescape_copy_text(f) }
        end
      end
    end

    private def self.unescape_copy_text(s : String) : String
      return s unless s.includes?('\\')
      String.build do |buf|
        chars = s.chars
        i = 0
        while i < chars.size
          c = chars[i]
          if c == '\\' && (n = chars[i + 1]?)
            buf << case n
            when 'n' then '\n'
            when 't' then '\t'
            when 'r' then '\r'
            when 'b' then '\b'
            when 'f' then '\f'
            when 'v' then '\v'
            else          n
            end
            i += 2
          else
            buf << c
            i += 1
          end
        end
      end
    end

    # Write-only IO that hands the COPY stream large chunks (one CopyData
    # message per chunk instead of one per row).
    class CopyBuffer < IO
      def initialize(@target : IO, @capacity : Int32 = 65_536)
        @buffer = IO::Memory.new(@capacity)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("CopyBuffer is write-only")
      end

      def write(slice : Bytes) : Nil
        @buffer.write(slice)
        flush if @buffer.size >= @capacity
      end

      def flush : Nil
        return if @buffer.size == 0
        @target.write(@buffer.to_slice)
        @buffer.clear
      end
    end

    # Multi-row INSERT fallback for `copy_from` (one transaction, batches
    # capped by the adapter's bind-parameter limit).
    class CopyBatcher
      getter count : Int64 = 0_i64
      @per_statement : Int32
      @prefix : String
      @row_sql : String
      @pending : Array(Value)
      @pending_rows : Int32
      @conn : DB::Connection?

      def initialize(@db : DB::Database | DB::Connection, table : String | Symbol, @columns : Array(String), batch_size : Int32)
        ad = Record.adapter_of(@db)
        limit = ad == :sqlite ? 32_766 : 65_535
        @per_statement = Math.max(1, Math.min(Math.max(batch_size, 1), limit // @columns.size))
        @prefix = "INSERT INTO #{Record.quote(table, ad)} (#{@columns.map { |c| Record.quote(c, ad) }.join(", ")}) VALUES "
        @row_sql = "(" + Array.new(@columns.size, "?").join(", ") + ")"
        @pending = [] of Value
        @pending_rows = 0
        @conn = nil
      end

      def run(&block : ->) : Int64
        Record.transaction_on(@db) do |conn|
          @conn = conn
          block.call
          flush
        end
        @count
      end

      def <<(row : Array(Value)) : self
        @pending.concat(row)
        @pending_rows += 1
        flush if @pending_rows >= @per_statement
        self
      end

      private def flush : Nil
        return if @pending_rows == 0
        conn = @conn || raise "CopyBatcher used outside run"
        sql = @prefix + Array.new(@pending_rows, @row_sql).join(", ")
        Record.exec_compat(conn, sql, @pending)
        @count += @pending_rows
        @pending = [] of Value
        @pending_rows = 0
      end
    end

    # Rows of a COPY-formatted IO, parsed lazily (see `each_copy_row`).
    struct CopyIORows
      include Enumerable(Array(String?))

      def initialize(@io : IO, @format : Symbol, @header : Bool, @delimiter : Char?, @null : String?)
      end

      def each(& : Array(String?) ->) : Nil
        Record.each_copy_row(@io, @format, @header, @delimiter, @null) { |row| yield row }
      end
    end

    class Base
      # Bulk-loads rows into the model's table through `Record.copy_from`,
      # converting each value to the column's declared type first (strings
      # such as `"42"`, `"t"`, `"2024-05-01 10:00:00"` or `""` become
      # `Int64`, `Bool`, `Time` or `nil`), mapping `model_enum` labels to
      # their stored values, encrypting `encrypts` columns and filling
      # `created_at`/`updated_at` when the model has `timestamps`. A value
      # that cannot be converted raises `ArgumentError`. Validations and
      # callbacks are skipped, like `insert_all`.
      #
      # Rows are `Hash`es or `NamedTuple`s keyed by column (columns default
      # to the keys of an `Array` of rows) or `Array`/`Tuple` values in
      # `columns` order. Any `Enumerable` works, so rows can be streamed.
      # `Saci::Geo` geometries are accepted for geometry columns (see
      # `Record.copy_from`; `srid:` fills in geometries without an SRID).
      #
      # ```
      # School.copy_from([{code: "1", name: "EE Central", capacity: "300"}])
      # School.copy_from(rows_iterator, columns: [:code, :name, :capacity])
      # File.open("schools.csv") { |io| School.copy_from(io, header: true) }
      # ```
      def self.copy_from(rows : Enumerable, columns : Array? = nil, *, batch_size : Int32 = 1000, srid : Int32? = nil) : Int64
        cols = columns ? columns.map(&.to_s) : __saci_copy_columns_of(rows)
        __saci_copy_check_columns!(cols)
        stamps = __saci_timestamps? ? ["created_at", "updated_at"].reject { |c| cols.includes?(c) } : [] of String
        all_cols = cols + stamps
        types = all_cols.map { |c| __saci_column_names.find { |(n, _)| n == c }.not_nil![1] }
        now = Time.utc
        conn = connection
        ad = Record.adapter_of(conn)
        scratch = new
        if ad == :postgres
          column_srids = Record.copy_column_srids(conn, table_name, all_cols, srid)
          Record.copy_in_compat(conn, Record.copy_sql(ad, table_name, all_cols)) do |io|
            rows.each do |row|
              values = __saci_copy_values(scratch, row, cols, types, stamps.size, now, ad,
                pg_geo: true, srid: srid, column_srids: column_srids)
              Record.write_copy_csv_row(io, values, all_cols.size,
                srid: srid, column_srids: column_srids, columns: all_cols)
            end
          end
        else
          batcher = Record::CopyBatcher.new(conn, table_name, all_cols, batch_size)
          batcher.run do
            rows.each do |row|
              batcher << __saci_copy_values(scratch, row, cols, types, stamps.size, now, ad).map { |v| Record.to_db(v, ad) }
            end
          end
        end
      end

      # Loads a CSV/text IO into the model's table. With `header: true` and
      # no `columns:`, the header row names the columns. On PostgreSQL the
      # IO is streamed to `COPY` untouched when no conversion is needed (no
      # encrypted or enum columns and no missing timestamps); otherwise it
      # is parsed and converted like rows.
      def self.copy_from(io : IO, columns : Array? = nil, *, format : Symbol = :csv, header : Bool = false, delimiter : Char? = nil, null : String? = nil, batch_size : Int32 = 1000) : Int64
        cols = columns.try(&.map(&.to_s))
        if cols.nil?
          raise ArgumentError.new("#{name}.copy_from(io) needs columns: or header: true") unless header
          line = io.gets(chomp: true) || return 0_i64
          cols = if format == :csv
                   (CSV.parse(line, delimiter || ',').first? || [] of String).map(&.strip)
                 else
                   line.split(delimiter || '\t').map(&.strip)
                 end
          header = false
        end
        __saci_copy_check_columns!(cols)
        conn = connection
        raw = Record.adapter_of(conn) == :postgres &&
              !cols.any? { |c| __saci_encrypted_columns.any? { |(e, _, _)| e == c } || __saci_enums.has_key?(c) } &&
              (!__saci_timestamps? || (cols.includes?("created_at") && cols.includes?("updated_at")))
        if raw || format == :binary
          Record.copy_from(table_name, cols, io, format: format, header: header, delimiter: delimiter, null: null, batch_size: batch_size, db: conn)
        else
          copy_from(Record::CopyIORows.new(io, format, header, delimiter, null), cols, batch_size: batch_size)
        end
      end

      private def self.__saci_copy_columns_of(rows : Enumerable) : Array(String)
        unless rows.is_a?(Indexable)
          raise ArgumentError.new("#{name}.copy_from: pass columns: when rows are not an Array")
        end
        cols = [] of String
        rows.each do |row|
          case row
          when Hash, NamedTuple
            row.each_key { |k| cols << k.to_s unless cols.includes?(k.to_s) }
          else
            raise ArgumentError.new("#{name}.copy_from: pass columns: for positional rows (got #{row.class})")
          end
        end
        cols
      end

      private def self.__saci_copy_check_columns!(cols : Array(String)) : Nil
        raise ArgumentError.new("#{name}.copy_from needs at least one column") if cols.empty?
        cols.each do |c|
          unless __saci_column_names.any? { |(n, _)| n == c }
            raise UnknownAttributeError.new("unknown attribute '#{c}' for #{name}")
          end
        end
      end

      private def self.__saci_copy_values(scratch : Base, row, cols : Array(String), types : Array(String), stamps : Int32, now : Time, adapter : Adapter, *, pg_geo : Bool = false, srid : Int32? = nil, column_srids : Hash(String, Int32)? = nil) : Array(Value)
        values = Array(Value).new(cols.size + stamps)
        cols.each_with_index do |col, i|
          value = __saci_copy_cast(scratch, col, types[i], __saci_copy_fetch(row, col, i), adapter)
          {% if @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Geo") %}
            if pg_geo && types[i].starts_with?("Saci::Geo::") && !value.nil?
              if geom = Saci::Geo.cast(value)
                col_srid = column_srids.try(&.[col]?) || column_srids.try(&.[col.downcase]?)
                effective = geom.srid || srid || col_srid
                value = effective ? "SRID=#{effective};#{geom.to_wkt}" : geom.to_wkt
              end
            end
          {% end %}
          values << value
        end
        stamps.times { values << now }
        values
      end

      private def self.__saci_copy_fetch(row, col : String, index : Int32)
        case row
        when NamedTuple
          row[col]?
        when Hash
          found = nil
          row.each do |k, v|
            if k.to_s == col
              found = v
              break
            end
          end
          found
        when Indexable
          row[index]?
        else
          raise ArgumentError.new("#{name}.copy_from rows must be Hash, NamedTuple, Array or Tuple (got #{row.class})")
        end
      end

      private def self.__saci_copy_cast(scratch : Base, col : String, type : String, raw, adapter : Adapter) : Value
        {% if @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Geo") %}
          if raw.is_a?(Saci::Geo::Geometry)
            raw = raw.to_ewkb
          end
        {% end %}
        raw = __saci_enum_query_value(col, raw.is_a?(Symbol) ? raw.to_s : raw) if __saci_enums? && (raw.is_a?(String) || raw.is_a?(Symbol))
        value : Value = case raw
        when Value     then raw
        when Symbol    then raw.to_s
        when JSON::Any then raw.to_json
        else
          if Saci::Record.registered_value?(raw)
            Saci::Record.to_value(raw, adapter)
          else
            raw.to_s
          end
        end
        if value.is_a?(String) && type != "String"
          return nil if value.strip.empty?
          case type
          when "Time"
            value = Record.parse_copy_time(value) || raise ArgumentError.new("#{name}.copy_from: cannot convert #{value.inspect} to Time for column #{col}")
          when "Bytes"
            value = value.starts_with?("\\x") ? value[2..].hexbytes : value.to_slice
          end
        end
        scratch.__saci_set_attr(col, value)
        result = scratch.__saci_get_attr(col)
        if result.nil? && !value.nil?
          raise ArgumentError.new("#{name}.copy_from: cannot convert #{value.inspect} to #{type} for column #{col}")
        end
        __saci_encode_column(col, result)
      end
    end

    COPY_TIME_RE = /\A(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?)?\s*(Z|[+-]\d{2}(?::?\d{2})?)?\z/i

    # Parses the timestamp forms found in CSV exports: ISO 8601 / RFC 3339
    # and PostgreSQL's `YYYY-MM-DD HH:MM:SS[.frac][+zone]`, with or without
    # time and zone (UTC when no zone is given).
    def self.parse_copy_time(s : String) : Time?
      m = COPY_TIME_RE.match(s.strip) || return nil
      nanos = m[7]?.try { |f| f.ljust(9, '0').to_i } || 0
      location = Time::Location::UTC
      if zone = m[8]?
        unless zone.upcase == "Z"
          digits = zone[1..].delete(':')
          offset = digits[0, 2].to_i * 3600 + (digits.size >= 4 ? digits[2, 2].to_i * 60 : 0)
          location = Time::Location.fixed(zone[0] == '-' ? -offset : offset)
        end
      end
      Time.local(m[1].to_i, m[2].to_i, m[3].to_i, m[4]?.try(&.to_i) || 0, m[5]?.try(&.to_i) || 0,
        m[6]?.try(&.to_i) || 0, nanosecond: nanos, location: location).to_utc
    rescue ArgumentError
      nil
    end
  end
end
