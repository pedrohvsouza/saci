module Saci
  module Record
    # A `PARTITION BY` key: method (`RANGE`, `LIST`, `HASH`) and its column
    # names or expressions, or a raw clause kept verbatim.
    struct PartitionKey
      METHODS = {"range", "list", "hash"}

      getter method : String
      getter columns : Array(String)
      getter raw : String?

      def initialize(@method : String, @columns : Array(String), @raw : String? = nil)
      end

      def to_sql(adapter : Adapter) : String
        if r = @raw
          return r
        end
        entries = @columns.map { |c| Migration.index_expression?(c) ? "(#{c})" : Record.quote(c, adapter) }
        "#{@method.upcase} (#{entries.join(", ")})"
      end

      # Plain partition columns (expressions excluded; all of them for a
      # raw clause, which is not parsed).
      def plain_columns : Array(String)
        @columns.reject { |c| Migration.index_expression?(c) }
      end

      def expressions? : Bool
        !@raw.nil? || @columns.any? { |c| Migration.index_expression?(c) }
      end
    end

    class Migration
      def self.partition_key(spec : Nil) : PartitionKey?
        nil
      end

      def self.partition_key(spec : String) : PartitionKey?
        clause = spec.strip
        method = clause.split(/[\s(]/, 2).first.downcase
        unless PartitionKey::METHODS.includes?(method)
          raise ArgumentError.new("partition_by: #{spec.inspect} must start with RANGE, LIST or HASH")
        end
        PartitionKey.new(method, [] of String, clause)
      end

      def self.partition_key(spec : NamedTuple) : PartitionKey?
        h = {} of String => Array(String)
        spec.each { |k, v| h[k.to_s] = partition_columns(v) }
        partition_key_from(h, spec.inspect)
      end

      def self.partition_key(spec : Hash) : PartitionKey?
        h = {} of String => Array(String)
        spec.each { |k, v| h[k.to_s] = partition_columns(v) }
        partition_key_from(h, spec.inspect)
      end

      private def self.partition_key_from(h : Hash(String, Array(String)), shown : String) : PartitionKey
        unless h.size == 1 && PartitionKey::METHODS.includes?(h.first_key)
          raise ArgumentError.new("partition_by: #{shown} must have exactly one of range:, list: or hash:")
        end
        method, cols = h.first
        raise ArgumentError.new("partition_by: #{shown} needs at least one column") if cols.empty?
        PartitionKey.new(method, cols)
      end

      private def self.partition_columns(v : String | Symbol) : Array(String)
        [v.to_s]
      end

      private def self.partition_columns(v : Array) : Array(String)
        v.map(&.to_s)
      end

      # Primary key of a partitioned table: the declared key plus the
      # partition columns (PostgreSQL requires them in every unique key).
      def self.partitioned_primary_key(table : String, pk : Array(String), key : PartitionKey) : Array(String)
        if key.expressions?
          raise ArgumentError.new("create_table #{table}: a table partitioned by an expression cannot have a primary key; pass id: false and add the unique keys you need")
        end
        (pk + key.plain_columns).uniq
      end

      def self.primary_key_clause(adapter : Adapter, columns : Array(String)) : String
        "PRIMARY KEY (#{columns.map { |c| Record.quote(c, adapter) }.join(", ")})"
      end

      # The `FOR VALUES ...` / `DEFAULT` clause of a partition. Give
      # `from:` and `to:` (range; the upper bound is exclusive), `in:`
      # (list), `modulus:` and `remainder:` (hash) or `default: true`.
      # Bounds may be `Time`, numbers, strings, `:minvalue`/`:maxvalue`,
      # or arrays of those for multi-column keys. A `Time` keeps its UTC
      # offset (a `timestamp` column ignores it and uses the wall clock).
      def self.partition_bound_sql(from = nil, to = nil, values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false) : String
        given = [!from.nil? || !to.nil?, !values.nil?, !modulus.nil? || !remainder.nil?, default].count(true)
        unless given == 1
          raise ArgumentError.new("partition bounds: give exactly one of from:/to:, in:, modulus:/remainder: or default: true")
        end
        return "DEFAULT" if default
        if !values.nil?
          list = partition_list(values)
          raise ArgumentError.new("partition bounds: in: needs at least one value") if list.empty?
          return "FOR VALUES IN (#{list.join(", ")})"
        end
        if m = modulus
          r = remainder || raise ArgumentError.new("partition bounds: modulus: needs remainder:")
          raise ArgumentError.new("partition bounds: need 0 <= remainder < modulus") unless m > 0 && 0 <= r < m
          return "FOR VALUES WITH (MODULUS #{m}, REMAINDER #{r})"
        end
        raise ArgumentError.new("partition bounds: remainder: needs modulus:") unless remainder.nil?
        if from.nil? || to.nil?
          raise ArgumentError.new("partition bounds: a range partition needs both from: and to:")
        end
        "FOR VALUES FROM (#{partition_list(from).join(", ")}) TO (#{partition_list(to).join(", ")})"
      end

      private def self.partition_list(v : Array) : Array(String)
        v.map { |x| partition_literal(x) }
      end

      private def self.partition_list(v) : Array(String)
        [partition_literal(v)]
      end

      def self.partition_literal(v : Symbol) : String
        case v
        when :minvalue then "MINVALUE"
        when :maxvalue then "MAXVALUE"
        else                raise ArgumentError.new("partition bounds: unknown symbol #{v.inspect} (expected :minvalue or :maxvalue)")
        end
      end

      def self.partition_literal(v : Time) : String
        "'#{v.to_s("%Y-%m-%d %H:%M:%S%:z")}'"
      end

      def self.partition_literal(v : Int | Float) : String
        v.to_s
      end

      def self.partition_literal(v : Bool) : String
        v ? "TRUE" : "FALSE"
      end

      def self.partition_literal(v : Nil) : String
        "NULL"
      end

      def self.partition_literal(v : String | UUID) : String
        "'#{v.to_s.gsub("'", "''")}'"
      end

      # A partition name without a schema goes to the parent's schema.
      def self.partition_name(parent : String | Symbol, name : String | Symbol) : String
        n = name.to_s
        return n if n.includes?('.')
        schema, _ = Record.split_qualified(parent)
        schema ? "#{schema}.#{n}" : n
      end

      def self.create_partition_sql(adapter : Adapter, parent : String | Symbol, name : String | Symbol, bound : String, if_not_exists : Bool = false, partition_by = nil) : String
        Record.ensure_partitioning!(adapter, "create_partition #{name}")
        sql = "CREATE TABLE#{if_not_exists ? " IF NOT EXISTS" : ""} #{Record.quote(partition_name(parent, name), adapter)} PARTITION OF #{Record.quote(parent, adapter)} #{bound}"
        if key = partition_key(partition_by)
          sql += " PARTITION BY #{key.to_sql(adapter)}"
        end
        sql
      end

      # `concurrently: true` (PostgreSQL 14+) detaches without blocking
      # queries on the parent; it cannot run inside a transaction.
      def self.detach_partition_sql(adapter : Adapter, parent : String | Symbol, name : String | Symbol, concurrently : Bool = false) : String
        Record.ensure_partitioning!(adapter, "detach_partition #{name}")
        "ALTER TABLE #{Record.quote(parent, adapter)} DETACH PARTITION #{Record.quote(partition_name(parent, name), adapter)}#{concurrently ? " CONCURRENTLY" : ""}"
      end

      def self.attach_partition_sql(adapter : Adapter, parent : String | Symbol, name : String | Symbol, bound : String) : String
        Record.ensure_partitioning!(adapter, "attach_partition #{name}")
        "ALTER TABLE #{Record.quote(parent, adapter)} ATTACH PARTITION #{Record.quote(partition_name(parent, name), adapter)} #{bound}"
      end

      # Creates a partition of a table made with `create_table ...,
      # partition_by:` (PostgreSQL only):
      #
      # ```
      # create_partition :readings, :readings_2026_12, from: Time.utc(2026, 12, 1), to: Time.utc(2027, 1, 1)
      # create_partition :events, :events_web, in: ["web", "app"]
      # create_partition :sessions, :sessions_p0, modulus: 4, remainder: 0
      # create_partition :readings, :readings_default, default: true
      # ```
      #
      # `partition_by:` sub-partitions it. Auto-inverts to `drop_table`.
      def create_partition(parent : String | Symbol, name : String | Symbol, *, from = nil, to = nil, in values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false, if_not_exists : Bool = false, partition_by = nil) : Nil
        ad = Record.adapter_of(@db)
        Record.ensure_partitioning!(ad, "create_partition #{name}")
        bound = Migration.partition_bound_sql(from, to, values, modulus, remainder, default)
        if @inverting
          drop_sql = Migration.drop_table_sql(ad, Migration.partition_name(parent, name), if_exists: true)
          @inverse_ops << -> { Record.exec_compat(@db, drop_sql); nil }
          return
        end
        Record.exec_compat(@db, Migration.create_partition_sql(ad, parent, name, bound, if_not_exists, partition_by))
      end

      # Detaches a partition into a standalone table (its rows stay; drop
      # or archive it afterwards). Reversible inside `change` when the
      # bounds are given again (`from:`/`to:`, `in:`, ...).
      def detach_partition(parent : String | Symbol, name : String | Symbol, *, concurrently : Bool = false, from = nil, to = nil, in values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false) : Nil
        ad = Record.adapter_of(@db)
        Record.ensure_partitioning!(ad, "detach_partition #{name}")
        if @inverting
          if from.nil? && to.nil? && values.nil? && modulus.nil? && !default
            raise IrreversibleMigration.new("Cannot auto-invert detach_partition #{name} without its bounds; pass from:/to:, in:, modulus:/remainder: or default: true, or define up/down.")
          end
          attach_sql = Migration.attach_partition_sql(ad, parent, name, Migration.partition_bound_sql(from, to, values, modulus, remainder, default))
          @inverse_ops << -> { Record.exec_compat(@db, attach_sql); nil }
          return
        end
        Record.exec_compat(@db, Migration.detach_partition_sql(ad, parent, name, concurrently))
      end

      # Attaches an existing table as a partition (PostgreSQL scans it to
      # check the bounds unless a matching CHECK constraint exists).
      # Auto-inverts to `detach_partition`.
      def attach_partition(parent : String | Symbol, name : String | Symbol, *, from = nil, to = nil, in values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false) : Nil
        ad = Record.adapter_of(@db)
        Record.ensure_partitioning!(ad, "attach_partition #{name}")
        bound = Migration.partition_bound_sql(from, to, values, modulus, remainder, default)
        if @inverting
          detach_sql = Migration.detach_partition_sql(ad, parent, name)
          @inverse_ops << -> { Record.exec_compat(@db, detach_sql); nil }
          return
        end
        Record.exec_compat(@db, Migration.attach_partition_sql(ad, parent, name, bound))
      end

      # Creates the current and next `ahead` time partitions (see
      # `Record.create_time_partitions`). Nothing to undo on rollback: the
      # partitions go with their table.
      def create_time_partitions(table : String | Symbol, *, every period : Symbol = :month, ahead : Int32 = 3, from : Time = Time.utc,
                                 time_zone : Time::Location = Time::Location::UTC) : Array(String)
        return [] of String if @inverting
        Record.create_time_partitions(table, every: period, ahead: ahead, from: from, time_zone: time_zone, db: @db)
      end

      # Drops (or with `detach: true` detaches) time partitions older than
      # `older_than` / `before` (see `Record.prune_time_partitions`).
      # Irreversible inside `change`: dropped data cannot be restored.
      def prune_time_partitions(table : String | Symbol, older_than : Time::Span | Time::MonthSpan | Nil = nil, *, before : Time? = nil,
                                now : Time = Time.utc, from : Time? = nil, dry_run : Bool = false, detach : Bool = false) : Array(String)
        if @inverting
          raise IrreversibleMigration.new("Cannot auto-invert prune_time_partitions #{table}; define up/down instead of change.")
        end
        Record.prune_time_partitions(table, older_than, before: before, now: now, from: from, dry_run: dry_run, detach: detach, db: @db)
      end

      def drop_time_partitions(table : String | Symbol, older_than : Time::Span | Time::MonthSpan | Nil = nil, *, before : Time? = nil,
                               now : Time = Time.utc, from : Time? = nil, dry_run : Bool = false, detach : Bool = false) : Array(String)
        prune_time_partitions(table, older_than, before: before, now: now, from: from, dry_run: dry_run, detach: detach)
      end

      # Turns a table into a TimescaleDB hypertable partitioned by
      # `time_column` (needs the `timescaledb` extension; raises otherwise).
      def create_hypertable(table : String | Symbol, time_column : String | Symbol, *, chunk_time_interval : Time::Span? = nil, if_not_exists : Bool = false, migrate_data : Bool = false) : Nil
        return if @inverting
        Record.create_hypertable(table, time_column, chunk_time_interval: chunk_time_interval, if_not_exists: if_not_exists, migrate_data: migrate_data, db: @db)
      end

      def self.create_hypertable_sql(table : String | Symbol, time_column : String | Symbol, chunk_time_interval : Time::Span? = nil, if_not_exists : Bool = false, migrate_data : Bool = false) : String
        args = ["#{partition_literal(Record.quote(table, :postgres))}::regclass", partition_literal(time_column.to_s)]
        if span = chunk_time_interval
          args << "chunk_time_interval => INTERVAL '#{span.total_seconds.to_i64} seconds'"
        end
        args << "if_not_exists => TRUE" if if_not_exists
        args << "migrate_data => TRUE" if migrate_data
        "SELECT create_hypertable(#{args.join(", ")})"
      end
    end

    module Introspection
      struct PartitionInfo
        getter name : String
        getter parent : String
        # `FOR VALUES ...` or `DEFAULT`.
        getter bound : String
        # Key of a sub-partitioned partition.
        getter partition_by : String?

        def initialize(@name : String, @parent : String, @bound : String, @partition_by : String? = nil)
        end
      end

      # The `PARTITION BY` clause of a partitioned table (`"RANGE
      # (measured_at)"`), nil for other tables and outside PostgreSQL.
      def self.partition_key(db : DB::Database | DB::Connection, table : String | Symbol) : String?
        return nil unless Record.adapter_of(db) == :postgres
        str(Record.scalar_compat(db, "SELECT pg_get_partkeydef(to_regclass(?))", [Record.quote(table, :postgres)] of Value))
      end

      def self.partitioned?(db : DB::Database | DB::Connection, table : String | Symbol) : Bool
        !partition_key(db, table).nil?
      end

      # Partitions of `table`, sub-partitions included (each listed after
      # its parent), sorted by name within a level. Names are unqualified
      # in the default schema.
      def self.partitions(db : DB::Database | DB::Connection, table : String | Symbol) : Array(PartitionInfo)
        found = [] of PartitionInfo
        return found unless Record.adapter_of(db) == :postgres
        default_schema = pg_default_schema(db)
        collect_partitions(db, pg_canonical_name(db, table.to_s, default_schema), default_schema, found)
        found
      end

      private def self.collect_partitions(db : DB::Database | DB::Connection, parent : String, default_schema : String, found : Array(PartitionInfo)) : Nil
        children = [] of PartitionInfo
        Record.query_compat(db, <<-SQL, [Record.quote(parent, :postgres)] of Value) do |rs|
          SELECT n.nspname::text, c.relname::text, pg_get_expr(c.relpartbound, c.oid), pg_get_partkeydef(c.oid)
          FROM pg_inherits h
          JOIN pg_class c ON c.oid = h.inhrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE h.inhparent = to_regclass(?) AND c.relispartition AND c.relkind IN ('r', 'p')
          ORDER BY 1, 2
          SQL
          rs.each do
            schema = str(rs.read) || next
            name = str(rs.read) || next
            bound = str(rs.read) || "DEFAULT"
            key = str(rs.read)
            children << PartitionInfo.new(pg_display_name(schema, name, default_schema), parent, bound, key)
          end
        end
        children.each do |child|
          found << child
          collect_partitions(db, child.name, default_schema, found) if child.partition_by
        end
      end

      # Indexes created on the partition itself (not cascaded from an
      # index of its parent).
      def self.partition_local_indexes(db : DB::Database | DB::Connection, partition : String | Symbol) : Array(IndexInfo)
        inherited = Set(String).new
        Record.query_compat(db, "SELECT i.relname::text FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid WHERE ix.indrelid = to_regclass(?) AND EXISTS (SELECT 1 FROM pg_inherits h WHERE h.inhrelid = ix.indexrelid)",
          [Record.quote(partition, :postgres)] of Value) do |rs|
          rs.each { inherited << (str(rs.read) || next) }
        end
        indexes(db, partition).reject { |ix| inherited.includes?(ix.name) }
      end
    end

    module Schema
      # Partitions of a partitioned table (each after its parent) with the
      # indexes created on the partition itself.
      def self.partitions(db : DB::Database | DB::Connection, table : String) : Array(PartitionInfo)
        Introspection.partitions(db, table).map do |p|
          idxs = Introspection.partition_local_indexes(db, p.name).map do |ix|
            IndexInfo.new(ix.name, ix.columns, ix.unique, using: ix.using, opclass: ix.opclass, include: ix.include, where: ix.where, with: ix.with)
          end
          PartitionInfo.new(p.name, p.parent, p.bound, partition_by: p.partition_by, indexes: idxs)
        end
      end

      def self.load_partitions(db : DB::Database | DB::Connection, partitions : Array(PartitionInfo)) : Nil
        ad = Record.adapter_of(db)
        partitions.each do |p|
          sql = "CREATE TABLE #{Record.quote(p.name, ad)} PARTITION OF #{Record.quote(p.parent, ad)} #{p.bound}"
          sql += " PARTITION BY #{p.partition_by}" if p.partition_by
          Record.exec_compat(db, sql)
          p.indexes.each do |ix|
            Record.exec_compat(db, Migration.create_index_sql(ad, p.name, ix.columns, ix.name, unique: ix.unique, where: ix.where,
              using: ix.using, opclass: ix.opclass, include: ix.include, with: ix.with))
          end
        end
      end
    end

    TIME_PARTITION_PERIODS = {:day, :week, :month, :year}

    def self.ensure_partitioning!(adapter : Adapter, what : String) : Nil
      unless adapter == :postgres
        raise ArgumentError.new("#{what}: table partitioning needs PostgreSQL (adapter: #{adapter})")
      end
    end

    def self.partitioned?(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.partitioned?(db, table)
    end

    def self.partition_key(table : String | Symbol, db : DB::Database | DB::Connection = connection) : String?
      Introspection.partition_key(db, table)
    end

    def self.partitions(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Array(Introspection::PartitionInfo)
      Introspection.partitions(db, table)
    end

    # Runtime counterparts of the migration helpers (for jobs and tasks).
    def self.create_partition(parent : String | Symbol, name : String | Symbol, *, from = nil, to = nil, in values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false, if_not_exists : Bool = false, partition_by = nil, db : DB::Database | DB::Connection = connection) : Nil
      ad = adapter_of(db)
      ensure_partitioning!(ad, "create_partition #{name}")
      bound = Migration.partition_bound_sql(from, to, values, modulus, remainder, default)
      exec_compat(db, Migration.create_partition_sql(ad, parent, name, bound, if_not_exists, partition_by))
    end

    def self.detach_partition(parent : String | Symbol, name : String | Symbol, *, concurrently : Bool = false, db : DB::Database | DB::Connection = connection) : Nil
      exec_compat(db, Migration.detach_partition_sql(adapter_of(db), parent, name, concurrently))
    end

    def self.attach_partition(parent : String | Symbol, name : String | Symbol, *, from = nil, to = nil, in values = nil, modulus : Int32? = nil, remainder : Int32? = nil, default : Bool = false, db : DB::Database | DB::Connection = connection) : Nil
      ad = adapter_of(db)
      ensure_partitioning!(ad, "attach_partition #{name}")
      exec_compat(db, Migration.attach_partition_sql(ad, parent, name, Migration.partition_bound_sql(from, to, values, modulus, remainder, default)))
    end

    # Start of the `period` (`:day`, `:week` (Monday), `:month`, `:year`)
    # containing `time`, in `location`.
    def self.partition_period_start(time : Time, period : Symbol, location : Time::Location = Time::Location::UTC) : Time
      t = time.in(location)
      case period
      when :day   then Time.local(t.year, t.month, t.day, location: location)
      when :week  then Time.local(t.year, t.month, t.day, location: location).shift(days: 1 - t.day_of_week.value)
      when :month then Time.local(t.year, t.month, 1, location: location)
      when :year  then Time.local(t.year, 1, 1, location: location)
      else             raise ArgumentError.new("partition period must be one of #{TIME_PARTITION_PERIODS.join(", ")} (got #{period.inspect})")
      end
    end

    # The partition name for the period starting at `start`:
    # `readings_2026_12` (month), `readings_2026_12_07` (day/week),
    # `readings_2026` (year).
    def self.time_partition_name(table : String | Symbol, start : Time, period : Symbol) : String
      _, base = split_qualified(table)
      suffix = case period
               when :year  then start.to_s("%Y")
               when :month then start.to_s("%Y_%m")
               else             start.to_s("%Y_%m_%d")
               end
      "#{base}_#{suffix}"
    end

    # Creates the range partitions of a time-partitioned table for the
    # period containing `from` (default now) and the `ahead` periods
    # after it, skipping those that exist. Returns the names created.
    # Run it from a recurring entry (`Recurring.maintain_partitions`) so
    # inserts never hit a missing partition:
    #
    # ```
    # Saci::Record.create_time_partitions(:readings, every: :month, ahead: 3)
    # # => ["readings_2026_12", "readings_2027_01", "readings_2027_02", "readings_2027_03"] (first run)
    # ```
    #
    # Periods start at midnight in `time_zone` (UTC by default); the
    # bounds carry that offset, so a `timestamptz` column splits at local
    # midnight. PostgreSQL only.
    def self.create_time_partitions(table : String | Symbol, *, every period : Symbol = :month, ahead : Int32 = 3, from : Time = Time.utc,
                                    time_zone : Time::Location = Time::Location::UTC, db : DB::Database | DB::Connection = connection) : Array(String)
      ad = adapter_of(db)
      ensure_partitioning!(ad, "create_time_partitions #{table}")
      raise ArgumentError.new("create_time_partitions: ahead must be >= 0") if ahead < 0
      unless partitioned?(table, db)
        raise ArgumentError.new("create_time_partitions: #{table} is not a partitioned table (create it with partition_by: {range: :column})")
      end
      existing = partitions(table, db).map { |p| split_qualified(p.name)[1] }.to_set
      created = [] of String
      start = partition_period_start(from, period, time_zone)
      (ahead + 1).times do
        finish = next_partition_period(start, period, time_zone)
        name = time_partition_name(table, start, period)
        unless existing.includes?(name)
          bound = Migration.partition_bound_sql(start, finish)
          exec_compat(db, Migration.create_partition_sql(ad, table, name, bound, if_not_exists: true))
          created << name
        end
        start = finish
      end
      created
    end

    # Removes time partitions of `table` whose range ends at or before
    # `older_than` ago (`Time::Span` like `90.days` or `Time::MonthSpan`
    # like `3.months`) or the `before:` instant: drops the table by default,
    # or detaches it into a standalone table with `detach: true`. With
    # `dry_run: true` nothing is altered and the names that would be
    # removed are returned. Partitions without a timestamp upper bound
    # (`DEFAULT`, list, hash) are left alone. PostgreSQL only.
    #
    # ```
    # Saci::Record.prune_time_partitions(:readings, older_than: 90.days)
    # Saci::Record.prune_time_partitions(:readings, before: Time.utc(2026, 1, 1), dry_run: true)
    # Saci::Record.prune_time_partitions(:readings, older_than: 6.months, detach: true)
    # ```
    def self.prune_time_partitions(table : String | Symbol, older_than : Time::Span | Time::MonthSpan | Nil = nil, *, before : Time? = nil,
                                   now : Time = Time.utc, from : Time? = nil, dry_run : Bool = false, detach : Bool = false,
                                   db : DB::Database | DB::Connection = connection) : Array(String)
      ad = adapter_of(db)
      ensure_partitioning!(ad, "prune_time_partitions #{table}")
      if older_than.nil? && before.nil?
        raise ArgumentError.new("prune_time_partitions #{table}: give older_than: (e.g. 90.days) or before:")
      end
      if !older_than.nil? && !before.nil?
        raise ArgumentError.new("prune_time_partitions #{table}: give either older_than: or before:, not both")
      end
      unless partitioned?(table, db)
        raise ArgumentError.new("prune_time_partitions: #{table} is not a partitioned table (create it with partition_by: {range: :column})")
      end
      cutoff = before || ((from || now) - older_than.not_nil!)
      victims = partitions(table, db).select do |p|
        if upper = partition_upper_bound(p.bound)
          upper <= cutoff
        else
          false
        end
      end
      names = victims.map(&.name)
      return names if dry_run
      victims.reverse_each do |p|
        if detach
          exec_compat(db, Migration.detach_partition_sql(ad, table, p.name))
        else
          exec_compat(db, Migration.drop_table_sql(ad, p.name, if_exists: true))
        end
      end
      names
    end

    # Alias for `prune_time_partitions`.
    def self.drop_time_partitions(table : String | Symbol, older_than : Time::Span | Time::MonthSpan | Nil = nil, *, before : Time? = nil,
                                  now : Time = Time.utc, from : Time? = nil, dry_run : Bool = false, detach : Bool = false,
                                  db : DB::Database | DB::Connection = connection) : Array(String)
      prune_time_partitions(table, older_than, before: before, now: now, from: from, dry_run: dry_run, detach: detach, db: db)
    end

    # Upper bound of a time range partition's `FOR VALUES ...` bound, or
    # nil for DEFAULT / list / hash / MAXVALUE bounds.
    private def self.partition_upper_bound(bound : String) : Time?
      m = bound.match(/\bTO \('([^']+)'\)\s*\z/) || return nil
      value = m[1].strip
      normalized = if tz = value.match(/\A(.*)([+-]\d{2})\z/)
                     "#{tz[1]}#{tz[2]}:00"
                   else
                     value
                   end
      try_partition_time(normalized) || try_partition_time(value)
    end

    private def self.try_partition_time(value : String) : Time?
      Time.parse(value, "%F %T%:z", Time::Location::UTC).to_utc
    rescue Time::Format::Error
      begin
        Time.parse(value, "%F %T.%N%:z", Time::Location::UTC).to_utc
      rescue Time::Format::Error
        begin
          Time.parse(value, "%F %T", Time::Location::UTC).to_utc
        rescue Time::Format::Error
          nil
        end
      end
    end

    private def self.next_partition_period(start : Time, period : Symbol, location : Time::Location) : Time
      t = start.in(location)
      case period
      when :day   then Time.local(t.year, t.month, t.day, location: location).shift(days: 1)
      when :week  then Time.local(t.year, t.month, t.day, location: location).shift(days: 7)
      when :month then Time.local(t.year, t.month, 1, location: location).shift(months: 1)
      else             Time.local(t.year, 1, 1, location: location).shift(years: 1)
      end
    end

    # True when the TimescaleDB extension is installed in the database.
    def self.timescaledb?(db : DB::Database | DB::Connection = connection) : Bool
      return false unless adapter_of(db) == :postgres
      !scalar_compat(db, "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'").nil?
    rescue DB::NoResultsError
      false
    end

    # TimescaleDB `create_hypertable` (see `Migration#create_hypertable`).
    # Raises `ArgumentError` when the extension is not installed.
    def self.create_hypertable(table : String | Symbol, time_column : String | Symbol, *, chunk_time_interval : Time::Span? = nil, if_not_exists : Bool = false, migrate_data : Bool = false, db : DB::Database | DB::Connection = connection) : Nil
      ad = adapter_of(db)
      unless ad == :postgres
        raise ArgumentError.new("create_hypertable #{table}: TimescaleDB needs PostgreSQL (adapter: #{ad})")
      end
      unless timescaledb?(db)
        raise ArgumentError.new("create_hypertable #{table}: the timescaledb extension is not installed (enable_extension \"timescaledb\" first)")
      end
      select_value(Migration.create_hypertable_sql(table, time_column, chunk_time_interval, if_not_exists, migrate_data), db: db)
    end
  end
end
