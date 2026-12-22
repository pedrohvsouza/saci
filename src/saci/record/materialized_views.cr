module Saci
  module Record
    class Migration
      # `CREATE MATERIALIZED VIEW name AS sql WITH [NO] DATA`
      # (PostgreSQL only).
      def self.create_materialized_view_sql(adapter : Adapter, name : String | Symbol, sql : String, with_data : Bool = true, if_not_exists : Bool = false) : String
        Record.ensure_materialized_views!(adapter)
        "CREATE MATERIALIZED VIEW#{if_not_exists ? " IF NOT EXISTS" : ""} #{Record.quote(name, adapter)} AS #{sql.strip.rchop(';')} WITH#{with_data ? "" : " NO"} DATA"
      end

      def self.drop_materialized_view_sql(adapter : Adapter, name : String | Symbol, if_exists : Bool = false, cascade : Bool = false) : String
        Record.ensure_materialized_views!(adapter)
        "DROP MATERIALIZED VIEW#{if_exists ? " IF EXISTS" : ""} #{Record.quote(name, adapter)}#{cascade ? " CASCADE" : ""}"
      end

      def self.refresh_materialized_view_sql(adapter : Adapter, name : String | Symbol, concurrently : Bool = false, with_data : Bool = true) : String
        Record.ensure_materialized_views!(adapter)
        if concurrently && !with_data
          raise ArgumentError.new("refresh_materialized_view: concurrently cannot be combined with with_data: false")
        end
        "REFRESH MATERIALIZED VIEW#{concurrently ? " CONCURRENTLY" : ""} #{Record.quote(name, adapter)}#{with_data ? "" : " WITH NO DATA"}"
      end

      # Creates a PostgreSQL materialized view from a SELECT body. With
      # `with_data: false` it starts unpopulated (querying it raises until
      # the first `refresh_materialized_view`). Add indexes with `add_index`
      # (a unique index is required for `concurrently: true` refreshes).
      # Auto-inverts to `drop_materialized_view`. Raises on SQLite/MySQL.
      def create_materialized_view(name : String | Symbol, sql : String, with_data : Bool = true, if_not_exists : Bool = false) : Nil
        ad = Record.adapter_of(@db)
        Record.ensure_materialized_views!(ad)
        view = name.to_s
        if @inverting
          @inverse_ops << -> {
            Record.exec_compat(@db, Migration.drop_materialized_view_sql(ad, view, if_exists: true))
            nil
          }
          return
        end
        Record.exec_compat(@db, Migration.create_materialized_view_sql(ad, view, sql, with_data, if_not_exists))
      end

      def drop_materialized_view(name : String | Symbol, if_exists : Bool = false, cascade : Bool = false) : Nil
        if @inverting
          raise IrreversibleMigration.new("Cannot auto-invert drop_materialized_view #{name}; define up/down instead of change.")
        end
        Record.exec_compat(@db, Migration.drop_materialized_view_sql(Record.adapter_of(@db), name, if_exists, cascade))
      end

      # Repopulates a materialized view (no-op while reverting `change`).
      def refresh_materialized_view(name : String | Symbol, concurrently : Bool = false, with_data : Bool = true) : Nil
        return if @inverting
        Record.exec_compat(@db, Migration.refresh_materialized_view_sql(Record.adapter_of(@db), name, concurrently, with_data))
      end

      def materialized_view_exists?(name : String | Symbol) : Bool
        Introspection.materialized_view_exists?(@db, name)
      end
    end

    module Introspection
      struct MaterializedViewInfo
        getter name : String
        # SELECT body (without the trailing semicolon).
        getter sql : String
        getter populated : Bool

        def initialize(@name : String, @sql : String, @populated : Bool = true)
        end
      end

      # Always false outside PostgreSQL (no materialized views there).
      # `"schema.name"` looks outside the current schema.
      def self.materialized_view_exists?(db : DB::Database | DB::Connection, name : String | Symbol) : Bool
        return false unless Record.adapter_of(db) == :postgres
        schema, _, rel = name.to_s.rpartition('.')
        found = false
        Record.query_compat(db, "SELECT 1 FROM pg_matviews WHERE schemaname = COALESCE(?, current_schema()) AND matviewname = ?", [schema.presence, rel] of Value) do |rs|
          rs.each { found = true }
        end
        found
      end

      def self.materialized_views(db : DB::Database | DB::Connection) : Array(MaterializedViewInfo)
        list = [] of MaterializedViewInfo
        return list unless Record.adapter_of(db) == :postgres
        Record.query_compat(db, "SELECT matviewname, definition, ispopulated FROM pg_matviews WHERE schemaname = current_schema() ORDER BY matviewname") do |rs|
          rs.each do
            name = rs.read(String)
            body = rs.read(String?) || ""
            populated = rs.read(Bool)
            list << MaterializedViewInfo.new(name, body.strip.rchop(';').strip, populated)
          end
        end
        list
      end

      # Column names of any relation (table, view or materialized view),
      # read from an empty result set.
      def self.relation_column_names(db : DB::Database | DB::Connection, name : String | Symbol) : Array(String)
        cols = [] of String
        Record.query_compat(db, "SELECT * FROM #{Record.quote(name, Record.adapter_of(db))} WHERE 1 = 0") do |rs|
          cols = result_column_names(rs)
        end
        cols
      end

      private def self.result_column_names(rs : DB::ResultSet) : Array(String)
        names = [] of String
        i = 0
        total = rs.column_count
        while i < total
          names << rs.column_name(i)
          i += 1
        end
        names
      end
    end

    module Schema
      # A PostgreSQL materialized view snapshot: SELECT body, indexes and
      # whether it was populated.
      struct MaterializedViewInfo
        getter name : String
        getter sql : String
        getter indexes : Array(IndexInfo)
        getter with_data : Bool

        def initialize(@name : String, @sql : String, @indexes : Array(IndexInfo) = [] of IndexInfo, *, @with_data : Bool = true)
        end
      end

      # Snapshot of live materialized views (empty outside PostgreSQL).
      def self.materialized_views(db : DB::Database | DB::Connection) : Array(MaterializedViewInfo)
        Introspection.materialized_views(db).map do |mv|
          indexes = Introspection.indexes(db, mv.name).map { |ix| IndexInfo.new(ix.name, ix.columns, ix.unique) }
          MaterializedViewInfo.new(mv.name, mv.sql, indexes, with_data: mv.populated)
        end
      end

      def self.drop_materialized_views(db : DB::Database | DB::Connection, views : Array(MaterializedViewInfo)) : Nil
        return if views.empty? || Record.adapter_of(db) != :postgres
        views.each do |v|
          Record.exec_compat(db, Migration.drop_materialized_view_sql(:postgres, v.name, if_exists: true, cascade: true))
        end
      end

      # Recreates materialized views and their indexes (run after the
      # tables and views they select from). Materialized views are created
      # in dependency order, so a materialized view built on another one
      # reloads regardless of name order. Skipped with a warning outside
      # PostgreSQL.
      def self.load_materialized_views(db : DB::Database | DB::Connection, views : Array(MaterializedViewInfo)) : Nil
        return if views.empty?
        ad = Record.adapter_of(db)
        unless ad == :postgres
          STDERR.puts "saci: skipping PostgreSQL materialized views on #{ad}: #{views.map(&.name).join(", ")}"
          return
        end
        drop_materialized_views(db, views)
        run_in_dependency_order(views) do |v|
          Record.exec_compat(db, Migration.create_materialized_view_sql(ad, v.name, v.sql, v.with_data))
        end
        views.each { |v| create_materialized_view_indexes(db, ad, v) }
      end

      # Creates the snapshot indexes of one materialized view (caller makes
      # sure the view itself exists).
      private def self.create_materialized_view_indexes(db : DB::Database | DB::Connection, ad : Adapter, v : MaterializedViewInfo) : Nil
        v.indexes.each do |ix|
          uniq = ix.unique ? "UNIQUE " : ""
          Record.exec_compat(db, "CREATE #{uniq}INDEX #{Record.quote(ix.name, ad)} ON #{Record.quote(v.name, ad)} (#{ix.columns.map { |c| Record.quote(c, ad) }.join(", ")})")
        end
      end

      # Constant (+ `load_materialized_views` call unless `emit_load` is
      # false) for `dump` (nothing when there are none). `emit_load: false`
      # lets the caller load plain and materialized views together through
      # `Schema.load_relations` so cross-kind dependencies resolve.
      def self.emit_materialized_views(io : IO, const : String, db_expr : String, views : Array(MaterializedViewInfo), emit_load : Bool = true) : Nil
        return if views.empty?
        io << const << " = [\n"
        views.each do |v|
          io << "  Saci::Record::Schema::MaterializedViewInfo.new(\n"
          io << "    " << v.name.inspect << ",\n"
          io << "    " << v.sql.inspect << ",\n"
          io << "    [\n"
          v.indexes.each do |ix|
            io << "      Saci::Record::Schema::IndexInfo.new(" << ix.name.inspect << ", [" << ix.columns.map(&.inspect).join(", ") << "] of String, " << ix.unique << "),\n"
          end
          io << "    ] of Saci::Record::Schema::IndexInfo,\n"
          io << "    with_data: " << v.with_data << ",\n"
          io << "  ),\n"
        end
        io << "] of Saci::Record::Schema::MaterializedViewInfo\n"
        if emit_load
          io << "Saci::Record::Schema.load_materialized_views(" << db_expr << ", " << const << ")\n"
        end
      end
    end

    def self.ensure_materialized_views!(adapter : Adapter) : Nil
      unless adapter == :postgres
        raise ArgumentError.new("Materialized views need PostgreSQL (got #{adapter}); use create_view or a table refreshed by a job instead")
      end
    end

    def self.materialized_view_exists?(name : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.materialized_view_exists?(db, name)
    end

    def self.materialized_views(db : DB::Database | DB::Connection = connection) : Array(Introspection::MaterializedViewInfo)
      Introspection.materialized_views(db)
    end

    # Repopulates a materialized view at runtime (e.g. from a job after an
    # ETL load). `concurrently: true` keeps the view readable during the
    # refresh but needs a unique index on it and a populated view.
    def self.refresh_materialized_view(name : String | Symbol, concurrently : Bool = false, with_data : Bool = true, db : DB::Database | DB::Connection = connection) : Nil
      exec_compat(db, Migration.refresh_materialized_view_sql(adapter_of(db), name, concurrently, with_data))
    end

    class Base
      # Refreshes the materialized view behind this model (`read_only`
      # models backed by `create_materialized_view`).
      def self.refresh_materialized_view(concurrently : Bool = false) : Nil
        Record.refresh_materialized_view(table_name, concurrently: concurrently, db: connection)
      end
    end
  end
end
