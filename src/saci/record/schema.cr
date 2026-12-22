module Saci
  module Record
    # Rails `schema.rb` equivalent: introspect a live database into a
    # canonical, adapter-aware snapshot (`dump` / `introspect`) and
    # recreate it (`load`). One `db/schema.cr` loads on SQLite,
    # PostgreSQL and MySQL because it carries *data* (column/index/check
    # definitions) plus a loader call — column/index DDL is never raw SQL.
    # Database views are the exception: their SELECT body is inherently
    # SQL, so it is stored verbatim and rendered through `create_view`.
    #
    # Table choice: every table is dumped EXCEPT `schema_migrations`
    # (rebuilt by the Migrator on each database) and SQLite internals
    # (`sqlite_%`). Durable queue tables (`saci_jobs`, `saci_dead_jobs`)
    # ARE included so a schema-loaded database boots queue workers
    # without extra steps.
    #
    # SQLite virtual tables (FTS5 indexes from `create_fts_table`, R*Tree,
    # ...) are not ordinary tables: their shadow tables (`<name>_data`,
    # `<name>_idx`, ...) are skipped, and each virtual table is dumped as
    # its verbatim `CREATE VIRTUAL TABLE` statement plus the triggers that
    # write to it (the FTS sync triggers), recreated by
    # `load_virtual_tables` after the base tables. SQLite only.
    #
    # SQLite normalization (documented, byte-stable): SQLite shares one
    # storage type across several logical types, so BOOLEAN/DATE/
    # DATETIME/JSON map back to :integer/:text, DECIMAL/BIGINT to
    # :float/:integer, and only single-column integer primary keys map
    # back to :serial. `t.timestamps` (created_at + updated_at, both
    # NOT NULL without defaults) is detected and re-emitted.
    # Re-dumping a loaded database is byte-stable. Defaults that cannot
    # round-trip exactly are normalized to no default and reported as
    # `# NOTE:` lines in the generated file.
    #
    # Driver-free: introspection uses only the generic `DB` API plus
    # `Record.query_compat` (catalog queries return text/int/nil on all
    # three drivers), so requiring this file never pulls in pg/mysql.
    module Schema
      # An index snapshot. `columns` holds column names and expressions;
      # the PostgreSQL-only options (`using`, `opclass`, `include`, `with`)
      # and the partial-index `where` mirror `add_index`.
      struct IndexInfo
        getter name : String
        getter columns : Array(String)
        getter unique : Bool
        getter using : String?
        getter opclass : Hash(String, String)?
        getter include : Array(String)?
        getter where : String?
        getter with : String?

        def initialize(@name : String, @columns : Array(String), @unique : Bool, *, @using : String? = nil, @opclass : Hash(String, String)? = nil, @include : Array(String)? = nil, @where : String? = nil, @with : String? = nil)
        end
      end

      # A PostgreSQL object the tables depend on (an enum, a domain or a
      # text search configuration), stored as the statements that create
      # it. `load_types` recreates it before the tables.
      struct TypeInfo
        getter name : String
        getter sql : String

        def initialize(@name : String, @sql : String)
        end
      end

      # A CHECK constraint snapshot (name may be nil for unnamed SQLite
      # constraints).
      struct CheckInfo
        getter name : String?
        getter expression : String

        def initialize(@name : String?, @expression : String)
        end
      end

      # Table snapshot. `timestamps` means created_at + updated_at (both
      # NOT NULL, no defaults) were detected and are re-emitted by the
      # loader instead of two plain columns. `checks` are re-emitted inside
      # CREATE TABLE so SQLite reloads them too. `strict` marks a SQLite
      # `STRICT` table (ignored when loading into PostgreSQL/MySQL).
      #
      # `partition_by` is the `PARTITION BY` clause of a PostgreSQL
      # partitioned table (`"RANGE (measured_at)"`) and `partitions` its
      # partitions, recreated right after it.
      struct TableInfo
        getter name : String
        getter columns : Array(ColumnDef)
        getter indexes : Array(IndexInfo)
        getter timestamps : Bool
        getter checks : Array(CheckInfo)
        getter strict : Bool
        getter partition_by : String?
        getter partitions : Array(PartitionInfo)

        def initialize(@name : String, @columns : Array(ColumnDef), @indexes : Array(IndexInfo) = [] of IndexInfo, @timestamps : Bool = false, @checks : Array(CheckInfo) = [] of CheckInfo, *, @strict : Bool = false,
                       @partition_by : String? = nil, @partitions : Array(PartitionInfo) = [] of PartitionInfo)
        end
      end

      # A partition snapshot: its parent, bound clause (`FOR VALUES ...`
      # or `DEFAULT`), sub-partition key and the indexes created on the
      # partition itself (indexes of the parent cascade on their own).
      struct PartitionInfo
        getter name : String
        getter parent : String
        getter bound : String
        getter partition_by : String?
        getter indexes : Array(IndexInfo)

        def initialize(@name : String, @parent : String, @bound : String, *, @partition_by : String? = nil, @indexes : Array(IndexInfo) = [] of IndexInfo)
        end
      end

      # A database view snapshot. `sql` is the SELECT body (after `AS`),
      # rendered adapter-aware by `Migration.create_view_sql` on load.
      struct ViewInfo
        getter name : String
        getter sql : String

        def initialize(@name : String, @sql : String)
        end
      end

      # A SQLite virtual table snapshot: its `CREATE VIRTUAL TABLE`
      # statement and the `CREATE TRIGGER` statements whose body writes
      # to it (FTS sync triggers on the base table), both verbatim from
      # `sqlite_master`.
      struct VirtualTableInfo
        getter name : String
        getter sql : String
        getter triggers : Array(String)

        def initialize(@name : String, @sql : String, @triggers : Array(String) = [] of String)
        end
      end

      # A non-primary database section of a `--all` dump (name, handle,
      # and the `DATABASE_URL_<NAME>` fallback baked into schema.cr).
      struct DatabaseDump
        getter name : String
        getter db : DB::Database | DB::Connection
        getter url_default : String

        def initialize(@name : String, @db : DB::Database | DB::Connection, @url_default : String)
        end
      end

      # Migration bookkeeping is rebuilt by the Migrator on every
      # database, so it is never part of the snapshot.
      SKIP_TABLES = ["schema_migrations"]

      # Canonical snapshot of every kept table (sorted by name).
      def self.introspect(db : DB::Database | DB::Connection) : Array(TableInfo)
        tables, _ = introspect_with_notes(db)
        tables
      end

      # Recreates snapshot tables on any adapter: drops (so loading is
      # repeatable on a fresh database) then CREATE TABLE + indexes
      # through adapter-aware DDL. Check constraints are emitted inside
      # CREATE TABLE (SQLite only parses them there). Schema-qualified
      # tables (`"staging.sectors"`) need PostgreSQL; their schemas are
      # created when missing.
      def self.load(db : DB::Database | DB::Connection, tables : Array(TableInfo)) : Nil
        ad = Record.adapter_of(db)
        partitioned = tables.select(&.partition_by)
        unless partitioned.empty? || ad == :postgres
          raise ArgumentError.new("Partitioned tables (#{partitioned.map(&.name).join(", ")}) can only be loaded into PostgreSQL (adapter: #{ad})")
        end
        qualified = tables.compact_map { |t| Record.split_qualified(t.name)[0] }.uniq
        unless qualified.empty?
          unless ad == :postgres
            raise ArgumentError.new("Schema-qualified tables (#{tables.map(&.name).select(&.includes?('.')).join(", ")}) can only be loaded into PostgreSQL (adapter: #{ad})")
          end
          create_schemas(db, qualified)
        end
        # Views may depend on tables that are about to be recreated; drop
        # them first so loading is repeatable even when views exist.
        drop_materialized_views(db, materialized_views(db))
        drop_views(db, views(db))
        tables.each do |t|
          strict = t.strict && ad == :sqlite
          pk = t.columns.select(&.primary_key).map(&.name)
          cols = t.columns.map(&.to_sql(ad, strict: strict, inline_primary_key: pk.size <= 1))
          if t.timestamps
            cols << ColumnDef.new("created_at", :datetime, false, nil, false).to_sql(ad, strict: strict)
            cols << ColumnDef.new("updated_at", :datetime, false, nil, false).to_sql(ad, strict: strict)
          end
          cols << Migration.primary_key_clause(ad, pk) if pk.size > 1
          t.checks.each do |c|
            prefix = c.name ? "CONSTRAINT #{Record.quote(c.name.not_nil!, ad)} " : ""
            cols << "#{prefix}CHECK (#{c.expression})"
          end
          partition_sql = t.partition_by.try { |key| " PARTITION BY #{key}" } || ""
          Record.exec_compat(db, "DROP TABLE IF EXISTS #{Record.quote(t.name, ad)}")
          Record.exec_compat(db, "CREATE TABLE #{Record.quote(t.name, ad)} (#{cols.join(", ")})#{strict ? " STRICT" : ""}#{partition_sql}")
          t.indexes.each do |ix|
            Record.exec_compat(db, Migration.create_index_sql(ad, t.name, ix.columns, ix.name, unique: ix.unique, where: ix.where,
              using: ix.using, opclass: ix.opclass, include: ix.include, with: ix.with))
          end
          load_partitions(db, t.partitions)
        end
      end

      # Creates the given PostgreSQL schemas when missing (generated schema
      # files call this before `load`). Raises on SQLite/MySQL.
      def self.create_schemas(db : DB::Database | DB::Connection, names : Array(String)) : Nil
        ad = Record.adapter_of(db)
        names.each { |n| Record.exec_compat(db, Migration.create_schema_sql(ad, n, if_not_exists: true)) }
      end

      # Non-default PostgreSQL schemas (extension-owned ones excluded);
      # empty on SQLite/MySQL.
      def self.schemas(db : DB::Database | DB::Connection) : Array(String)
        return [] of String unless Record.adapter_of(db) == :postgres
        default_schema = Introspection.pg_default_schema(db)
        Introspection.pg_schemas(db).reject { |n| n == default_schema || n == "public" }
      end

      # Installed PostgreSQL extensions (`plpgsql`, always present,
      # excluded); empty on SQLite/MySQL.
      def self.extensions(db : DB::Database | DB::Connection) : Array(String)
        return [] of String unless Record.adapter_of(db) == :postgres
        names = [] of String
        Record.query_compat(db, "SELECT extname::text FROM pg_extension WHERE extname != 'plpgsql' ORDER BY extname") do |rs|
          rs.each { names << (any_to_str(rs.read) || next) }
        end
        names
      end

      # `CREATE EXTENSION IF NOT EXISTS` for each name (PostgreSQL only;
      # skipped with a warning elsewhere).
      def self.enable_extensions(db : DB::Database | DB::Connection, names : Array(String)) : Nil
        return if names.empty?
        ad = Record.adapter_of(db)
        unless ad == :postgres
          STDERR.puts "saci: skipping PostgreSQL extensions on #{ad}: #{names.join(", ")}"
          return
        end
        names.each { |n| Record.exec_compat(db, "CREATE EXTENSION IF NOT EXISTS #{Record.quote(n, ad)}") }
      end

      # Enum and domain types and text search configurations of the
      # application schemas (extension-owned ones excluded), sorted by
      # name. Empty on SQLite/MySQL.
      def self.types(db : DB::Database | DB::Connection) : Array(TypeInfo)
        return [] of TypeInfo unless Record.adapter_of(db) == :postgres
        default_schema = Introspection.pg_default_schema(db)
        out = [] of TypeInfo
        Record.query_compat(db, <<-SQL) do |rs|
          SELECT n.nspname::text, t.typname::text, t.typtype::text,
                 (SELECT string_agg(quote_literal(e.enumlabel), ', ' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid),
                 format_type(t.typbasetype, t.typtypmod), t.typnotnull, t.typdefault,
                 (SELECT string_agg('CONSTRAINT ' || quote_ident(c.conname) || ' ' || pg_get_constraintdef(c.oid), ' ' ORDER BY c.conname) FROM pg_constraint c WHERE c.contypid = t.oid)
          FROM pg_type t
          JOIN pg_namespace n ON n.oid = t.typnamespace
          WHERE t.typtype IN ('e', 'd')
            AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'
            AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid AND d.deptype = 'e')
          ORDER BY 1, 2
          SQL
          rs.each do
            schema = any_to_str(rs.read) || next
            name = any_to_str(rs.read) || next
            kind = any_to_str(rs.read)
            labels = any_to_str(rs.read) || ""
            base = any_to_str(rs.read) || "text"
            not_null = any_to_bool(rs.read)
            default = any_to_str(rs.read)
            checks = any_to_str(rs.read)
            full = Introspection.pg_display_name(schema, name, default_schema)
            out << type_info(full, kind, labels, base, not_null, default, checks)
          end
        end
        out.concat(text_search_configs(db, default_schema))
        out.sort_by!(&.name)
      end

      # Text search configurations of the application schemas (such as the
      # `<config>_unaccent` ones full-text search creates), as
      # `CREATE TEXT SEARCH CONFIGURATION` plus one `ADD MAPPING` per token
      # type, so generated `tsvector` columns that use them reload.
      private def self.text_search_configs(db : DB::Database | DB::Connection, default_schema : String) : Array(TypeInfo)
        out = [] of TypeInfo
        Record.query_compat(db, <<-SQL) do |rs|
          SELECT n.nspname::text, c.cfgname::text,
                 quote_ident(pn.nspname) || '.' || quote_ident(p.prsname),
                 (SELECT string_agg(x.alias || '=' || x.dicts, ';' ORDER BY x.alias)
                    FROM (SELECT t.alias, string_agg(m.mapdict::regdictionary::text, ', ' ORDER BY m.mapseqno) AS dicts
                            FROM pg_ts_config_map m
                            JOIN ts_token_type(c.cfgparser) t ON t.tokid = m.maptokentype
                           WHERE m.mapcfg = c.oid
                           GROUP BY t.alias) x)
          FROM pg_ts_config c
          JOIN pg_namespace n ON n.oid = c.cfgnamespace
          JOIN pg_ts_parser p ON p.oid = c.cfgparser
          JOIN pg_namespace pn ON pn.oid = p.prsnamespace
          WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'
            AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_ts_config'::regclass AND d.objid = c.oid AND d.deptype = 'e')
          ORDER BY 1, 2
          SQL
          rs.each do
            schema = any_to_str(rs.read) || next
            name = any_to_str(rs.read) || next
            parser = any_to_str(rs.read) || "pg_catalog.\"default\""
            mappings = any_to_str(rs.read) || ""
            full = Introspection.pg_display_name(schema, name, default_schema)
            quoted = Record.quote(full, :postgres)
            sql = String.build do |io|
              io << "CREATE TEXT SEARCH CONFIGURATION " << quoted << " (PARSER = " << parser << ")"
              mappings.split(';').reject(&.empty?).each do |entry|
                token, dicts = entry.split('=', 2)
                io << "; ALTER TEXT SEARCH CONFIGURATION " << quoted << " ADD MAPPING FOR " << token << " WITH " << dicts
              end
            end
            out << TypeInfo.new(full, sql)
          end
        end
        out
      end

      private def self.type_info(name : String, kind : String?, labels : String, base : String, not_null : Bool, default : String?, checks : String?) : TypeInfo
        quoted = Record.quote(name, :postgres)
        sql = if kind == "e"
                "CREATE TYPE #{quoted} AS ENUM (#{labels})"
              else
                String.build do |io|
                  io << "CREATE DOMAIN " << quoted << " AS " << base
                  io << " DEFAULT " << default if default
                  io << " NOT NULL" if not_null
                  io << " " << checks if checks
                end
              end
        TypeInfo.new(name, sql)
      end

      # Creates enum/domain types and text search configurations that do
      # not exist yet (PostgreSQL only;
      # skipped with a warning elsewhere). Run before `load`.
      def self.load_types(db : DB::Database | DB::Connection, types : Array(TypeInfo)) : Nil
        return if types.empty?
        ad = Record.adapter_of(db)
        unless ad == :postgres
          STDERR.puts "saci: skipping PostgreSQL types on #{ad}: #{types.map(&.name).join(", ")}"
          return
        end
        types.each do |t|
          Record.exec_compat(db, "DO $saci$ BEGIN #{t.sql}; EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL; END $saci$")
        end
      end

      # Snapshot of live views, sorted by name.
      def self.views(db : DB::Database | DB::Connection) : Array(ViewInfo)
        Introspection.views(db).map { |v| ViewInfo.new(v.name, v.sql) }.sort_by!(&.name)
      end

      # Drops the given views (generated schema files call this before
      # `load`, because a view can depend on a table that is recreated).
      # On PostgreSQL `CASCADE` also removes dependent objects (such as
      # materialized views built on a plain view) so dropping never trips
      # over dependencies; the loader recreates them afterwards.
      def self.drop_views(db : DB::Database | DB::Connection, views : Array(ViewInfo)) : Nil
        ad = Record.adapter_of(db)
        views.reverse_each do |v|
          sql = Migration.drop_view_sql(ad, v.name, if_exists: true)
          sql += " CASCADE" if ad == :postgres
          Record.exec_compat(db, sql)
        end
      end

      # Recreates view snapshots (adapter-aware `CREATE VIEW`). Views are
      # created in dependency order: when a view selects from another view
      # in the batch that is not created yet, it is retried after the rest.
      def self.load_views(db : DB::Database | DB::Connection, views : Array(ViewInfo)) : Nil
        ad = Record.adapter_of(db)
        run_in_dependency_order(views) do |v|
          Record.exec_compat(db, Migration.create_view_sql(ad, v.name, v.sql, or_replace: true))
        end
      end

      # Recreates plain views and materialized views together in dependency
      # order (either kind may select from the other, or from its own kind).
      # Materialized views are only supported on PostgreSQL; on other
      # adapters they are skipped with a warning like `load_materialized_views`.
      def self.load_relations(db : DB::Database | DB::Connection, views : Array(ViewInfo), materialized : Array(MaterializedViewInfo)) : Nil
        ad = Record.adapter_of(db)
        mv = materialized
        unless mv.empty?
          if ad == :postgres
            drop_materialized_views(db, mv)
          else
            STDERR.puts "saci: skipping PostgreSQL materialized views on #{ad}: #{mv.map(&.name).join(", ")}"
            mv = [] of MaterializedViewInfo
          end
        end
        drop_views(db, views)
        relations = [] of ViewInfo | MaterializedViewInfo
        views.each { |v| relations << v }
        mv.each { |v| relations << v }
        run_in_dependency_order(relations) do |rel|
          case rel
          when ViewInfo
            Record.exec_compat(db, Migration.create_view_sql(ad, rel.name, rel.sql, or_replace: true))
          when MaterializedViewInfo
            Record.exec_compat(db, Migration.create_materialized_view_sql(ad, rel.name, rel.sql, rel.with_data))
          end
        end
        mv.each { |v| create_materialized_view_indexes(db, ad, v) }
      end

      # Runs *block* for every item, retrying failed items after the rest of
      # the batch so a relation that depends on another in the batch is
      # created after it. Raises the first error when a pass makes no
      # progress (a genuine SQL error, missing dependency outside the batch,
      # or a cycle).
      private def self.run_in_dependency_order(items : Array(T), & : T -> Nil) : Nil forall T
        pending = items.dup
        until pending.empty?
          failures = [] of Tuple(T, Exception)
          pending.each do |item|
            begin
              yield item
            rescue ex : Exception
              failures << {item, ex}
            end
          end
          return if failures.empty?
          raise failures.first[1] if failures.size == pending.size
          pending = failures.map(&.[0])
        end
      end

      # Snapshot of the SQLite virtual tables (empty on other adapters),
      # sorted by name, each with the triggers that write to it.
      def self.virtual_tables(db : DB::Database | DB::Connection) : Array(VirtualTableInfo)
        return [] of VirtualTableInfo unless Record.adapter_of(db) == :sqlite
        vts = Introspection.sqlite_virtual_tables(db)
        return [] of VirtualTableInfo if vts.empty?
        sqls = {} of String => String
        Record.query_compat(db, "SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'table'") do |rs|
          rs.each { sqls[rs.read(String)] = rs.read(String) }
        end
        triggers = [] of Tuple(String, String)
        Record.query_compat(db, "SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'trigger' ORDER BY name") do |rs|
          rs.each { triggers << {rs.read(String), rs.read(String)} }
        end
        claimed = Set(String).new
        vts.sort_by(&.name).map do |v|
          own = triggers.select do |(name, sql)|
            next false if claimed.includes?(name) || !trigger_writes_to?(sql, v.name)
            claimed << name
            true
          end
          VirtualTableInfo.new(v.name, sqls[v.name]? || "", own.map(&.[1]))
        end
      end

      # True when the trigger body (after `BEGIN`) names `table` as an
      # identifier (quoted or bare; `<table>_data` etc. do not match).
      private def self.trigger_writes_to?(sql : String, table : String) : Bool
        body = (idx = sql =~ /\bBEGIN\b/i) ? sql[idx..] : sql
        name = Regex.escape(table)
        body.matches?(/(?:"#{name}"|`#{name}`|\[#{name}\]|(?<![\w"`\[])#{name}(?![\w"`\]]))/i)
      end

      # Recreates virtual table snapshots: drops each table and its
      # triggers if present, then runs the dumped `CREATE VIRTUAL TABLE`
      # and `CREATE TRIGGER` statements. Run after `load` (triggers and
      # external-content indexes reference the base tables). Skipped with
      # a warning on PostgreSQL/MySQL (SQLite modules do not exist there).
      def self.load_virtual_tables(db : DB::Database | DB::Connection, vtables : Array(VirtualTableInfo)) : Nil
        return if vtables.empty?
        ad = Record.adapter_of(db)
        unless ad == :sqlite
          STDERR.puts "saci: skipping SQLite virtual tables on #{ad}: #{vtables.map(&.name).join(", ")}"
          return
        end
        vtables.each do |v|
          v.triggers.each do |t|
            if name = trigger_name(t)
              Record.exec_compat(db, "DROP TRIGGER IF EXISTS #{Record.quote(name, ad)}")
            end
          end
          Record.exec_compat(db, "DROP TABLE IF EXISTS #{Record.quote(v.name, ad)}")
          Record.exec_compat(db, v.sql)
          v.triggers.each { |t| Record.exec_compat(db, t) }
        end
      end

      private def self.trigger_name(sql : String) : String?
        m = sql.match(/\ACREATE\s+(?:TEMP(?:ORARY)?\s+)?TRIGGER\s+(?:IF\s+NOT\s+EXISTS\s+)?("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|[^\s(]+)/i)
        m.try { |mm| Introspection.unquote_sql_value(mm[1]) }
      end

      # Renders a standalone runnable `db/schema.cr`: connects via
      # `DATABASE_URL`-or-default (same convention as the migrate
      # runner), then calls `load` with the embedded snapshot.
      # `url_default` is embedded verbatim (it usually carries a
      # `#{env_name}` interpolation the generated file resolves).
      #
      # With `database:` (a named database, `--database=NAME`) the file is
      # `db/<name>_schema.cr`: it connects through `DATABASE_URL_<NAME>`
      # (falling back to `url_default`) and loads into that database.
      def self.dump(db : DB::Database | DB::Connection, url_default : String = "sqlite3://./db/development.db", others : Array(DatabaseDump) = [] of DatabaseDump, database : String? = nil) : String
        database = nil if database == "primary"
        primary_tables, notes = introspect_with_notes(db)
        primary_views = views(db)
        primary_vtables = virtual_tables(db)
        primary_mvs = materialized_views(db)
        primary_pg = {extensions(db), schemas(db), types(db)}
        rest = others.map do |o|
          other_tables, other_notes = introspect_with_notes(o.db)
          {o, other_tables, other_notes, views(o.db), virtual_tables(o.db), materialized_views(o.db), {extensions(o.db), schemas(o.db), types(o.db)}}
        end
        String.build do |io|
          if database
            io << "# db/" << database << "_schema.cr — auto-generated by `saci db:schema:dump --database=" << database << "` (stable output).\n"
            io << "# Snapshot of the named database " << database.inspect << " (migrations in db/" << database << "_migrate/).\n"
          else
            io << "# db/schema.cr — auto-generated by `saci db:schema:dump` (stable output).\n"
          end
          io << "# Rails schema.rb equivalent: canonical snapshot, portable across\n"
          io << "# adapters (SQLite / PostgreSQL / MySQL) through adapter-aware DDL.\n"
          if database
            io << "# Load with: saci db:schema:load --database=" << database << "   (or: crystal run db/" << database << "_schema.cr)\n"
          else
            io << "# Load with: saci db:schema:load   (or: crystal run db/schema.cr)\n"
          end
          io << "#\n"
          io << "# Table choice: every table EXCEPT `schema_migrations` (rebuilt by the\n"
          io << "# Migrator on each database) and SQLite internals (`sqlite_%`). Durable\n"
          io << "# queue tables (`saci_jobs`, `saci_dead_jobs`) ARE included so a\n"
          io << "# schema-loaded database boots queue workers without extra steps.\n"
          io << "#\n"
          io << "# SQLite normalization: SQLite shares storage across logical types, so\n"
          io << "# BOOLEAN/DATE/DATETIME/JSON reload as :integer/:text and DECIMAL/BIGINT\n"
          io << "# as :float/:integer; only single-column integer primary keys reload as\n"
          io << "# :serial (TEXT primary keys reload as :uuid, BLOB as :binary). Generated\n"
          io << "# columns, CHECK constraints and views are included. `t.timestamps`\n"
          io << "# (created_at + updated_at, both NOT NULL without defaults) is detected\n"
          io << "# and re-emitted. Re-dumping a loaded database is byte-stable; defaults\n"
          io << "# that cannot round-trip exactly are normalized to no default (noted below).\n"
          io << "# SQLite virtual tables (FTS5 indexes) are kept as their CREATE VIRTUAL\n"
          io << "# TABLE statement plus sync triggers; their shadow tables are skipped.\n"
          notes.each { |n| io << "# NOTE: " << n << "\n" }
          rest.each do |o, _, other_notes, _, _, _, _|
            other_notes.each { |n| io << "# NOTE: [" << o.name << "] " << n << "\n" }
          end
          pg = url_default.includes?("postgres") || rest.any? { |o, _, _, _, _, _, _| o.url_default.includes?("postgres") }
          mysql = url_default.includes?("mysql") || rest.any? { |o, _, _, _, _, _, _| o.url_default.includes?("mysql") }
          io << "require \"pg\"\n" if pg
          io << "require \"mysql\"\n" if mysql
          io << "require \"saci\"\n"
          io << "require \"file_utils\"\n"
          io << "\n"
          io << "FileUtils.mkdir_p(\"db\")\n"
          io << "env_name = ENV.fetch(\"APP_ENV\", \"development\")\n"
          if database
            io << "db_url = ENV.fetch(" << ("DATABASE_URL_" + database.upcase).inspect << ", \"" << url_default << "\")\n"
            io << "Saci::Record.establish_connection(" << database.inspect << ", db_url)\n"
            io << "db = Saci::Record.database(" << database.inspect << ")\n"
          else
            io << "db_url = Saci::ConfigFile.database_url(env_name) || ENV.fetch(\"DATABASE_URL\", \"" << url_default << "\")\n"
            io << "Saci::Record.connect(db_url)\n"
            io << "db = Saci::Record.database(\"primary\")\n"
          end
          io << "\n"
          io << "SCHEMA_TABLES = [\n"
          primary_tables.each { |t| emit_table(io, t) }
          io << "] of Saci::Record::Schema::TableInfo\n"
          unless primary_views.empty?
            io << "\n"
            io << "SCHEMA_VIEWS = [\n"
            primary_views.each { |v| emit_view(io, v) }
            io << "] of Saci::Record::Schema::ViewInfo\n"
            io << "Saci::Record::Schema.drop_views(db, SCHEMA_VIEWS)\n"
          end
          io << "\n"
          emit_postgres_prelude(io, "SCHEMA_TYPES", "db", primary_pg)
          io << "Saci::Record::Schema.load(db, SCHEMA_TABLES)\n"
          emit_virtual_tables(io, "SCHEMA_VIRTUAL_TABLES", "db", primary_vtables)
          if primary_views.empty?
            emit_materialized_views(io, "SCHEMA_MATERIALIZED_VIEWS", "db", primary_mvs)
          elsif primary_mvs.empty?
            io << "Saci::Record::Schema.load_views(db, SCHEMA_VIEWS)\n"
          else
            emit_materialized_views(io, "SCHEMA_MATERIALIZED_VIEWS", "db", primary_mvs, emit_load: false)
            io << "Saci::Record::Schema.load_relations(db, SCHEMA_VIEWS, SCHEMA_MATERIALIZED_VIEWS)\n"
          end
          rest.each do |o, other_tables, _, other_views, other_vtables, other_mvs, other_pg|
            const = "SCHEMA_TABLES_" + o.name.upcase.gsub(/[^A-Z0-9_]/, "_")
            views_const = "SCHEMA_VIEWS_" + o.name.upcase.gsub(/[^A-Z0-9_]/, "_")
            db_expr = "Saci::Record.database(" + o.name.inspect + ")"
            io << "\n"
            io << "Saci::Record.establish_connection(" << o.name.inspect << ", ENV.fetch(" << ("DATABASE_URL_" + o.name.upcase).inspect << ", \"" << crystal_escape(o.url_default) << "\"))\n"
            io << const << " = [\n"
            other_tables.each { |t| emit_table(io, t) }
            io << "] of Saci::Record::Schema::TableInfo\n"
            unless other_views.empty?
              io << views_const << " = [\n"
              other_views.each { |v| emit_view(io, v) }
              io << "] of Saci::Record::Schema::ViewInfo\n"
              io << "Saci::Record::Schema.drop_views(" << db_expr << ", " << views_const << ")\n"
            end
            io << "\n"
            emit_postgres_prelude(io, "SCHEMA_TYPES_" + o.name.upcase.gsub(/[^A-Z0-9_]/, "_"), db_expr, other_pg)
            io << "Saci::Record::Schema.load(" << db_expr << ", " << const << ")\n"
            emit_virtual_tables(io, "SCHEMA_VIRTUAL_TABLES_" + o.name.upcase.gsub(/[^A-Z0-9_]/, "_"), db_expr, other_vtables)
            mvs_const = "SCHEMA_MATERIALIZED_VIEWS_" + o.name.upcase.gsub(/[^A-Z0-9_]/, "_")
            if other_views.empty?
              emit_materialized_views(io, mvs_const, db_expr, other_mvs)
            elsif other_mvs.empty?
              io << "Saci::Record::Schema.load_views(" << db_expr << ", " << views_const << ")\n"
            else
              emit_materialized_views(io, mvs_const, db_expr, other_mvs, emit_load: false)
              io << "Saci::Record::Schema.load_relations(" << db_expr << ", " << views_const << ", " << mvs_const << ")\n"
            end
          end
        end
      end

      private def self.emit_table(io : IO, t : TableInfo) : Nil
        io << "  Saci::Record::Schema::TableInfo.new(\n"
        io << "    " << t.name.inspect << ",\n"
        io << "    [\n"
        t.columns.each do |c|
          io << "      Saci::Record::ColumnDef.new(" << c.name.inspect << ", :" << c.logical_type.to_s << ", " << c.null.to_s << ", " << value_literal(c.default_value) << ", " << c.primary_key.to_s
          if c.precision || c.scale
            io << ", nil, " << (c.precision.try(&.to_s) || "nil") << ", " << (c.scale.try(&.to_s) || "nil")
          end
          io << ", default_sql: " << c.default_sql.inspect if c.default_sql
          io << ", subtype: :" << c.subtype.to_s if c.subtype
          io << ", size: " << c.size.to_s if c.size
          io << ", sql_type: " << c.sql_type.inspect if c.sql_type
          if ga = c.generated_as
            io << ", generated_as: " << ga.inspect << ", stored: " << c.stored.to_s
          end
          io << "),\n"
        end
        io << "    ] of Saci::Record::ColumnDef,\n"
        io << "    [\n"
        t.indexes.each do |ix|
          io << "      "
          emit_index(io, ix)
          io << ",\n"
        end
        io << "    ] of Saci::Record::Schema::IndexInfo,\n"
        io << "    " << t.timestamps.to_s << ", # t.timestamps (created_at/updated_at, NOT NULL)\n" if t.timestamps
        io << "    false,\n" unless t.timestamps
        unless t.checks.empty?
          io << "    [\n"
          t.checks.each do |c|
            io << "      Saci::Record::Schema::CheckInfo.new(" << c.name.inspect << ", " << c.expression.inspect << "),\n"
          end
          io << "    ] of Saci::Record::Schema::CheckInfo,\n"
        end
        io << "    strict: true, # SQLite STRICT table\n" if t.strict
        if key = t.partition_by
          io << "    partition_by: " << key.inspect << ",\n"
          io << "    partitions: [\n"
          t.partitions.each do |p|
            io << "      Saci::Record::Schema::PartitionInfo.new(" << p.name.inspect << ", " << p.parent.inspect << ", " << p.bound.inspect
            io << ", partition_by: " << p.partition_by.inspect if p.partition_by
            unless p.indexes.empty?
              io << ", indexes: [\n"
              p.indexes.each do |ix|
                io << "        "
                emit_index(io, ix)
                io << ",\n"
              end
              io << "      ] of Saci::Record::Schema::IndexInfo"
            end
            io << "),\n"
          end
          io << "    ] of Saci::Record::Schema::PartitionInfo,\n"
        end
        io << "  ),\n"
      end

      private def self.emit_index(io : IO, ix : IndexInfo) : Nil
        cols = ix.columns.map(&.inspect).join(", ")
        io << "Saci::Record::Schema::IndexInfo.new(" << ix.name.inspect << ", [" << cols << "] of String, " << ix.unique.to_s
        io << ", using: " << ix.using.inspect if ix.using
        if oc = ix.opclass
          io << ", opclass: {" << oc.map { |k, v| "#{k.inspect} => #{v.inspect}" }.join(", ") << "}"
        end
        if inc = ix.include
          io << ", include: [" << inc.map(&.inspect).join(", ") << "]"
        end
        io << ", where: " << ix.where.inspect if ix.where
        io << ", with: " << ix.with.inspect if ix.with
        io << ")"
      end

      # PostgreSQL extensions, schemas and enum/domain types the tables need,
      # created before `load` (nothing on SQLite/MySQL).
      private def self.emit_postgres_prelude(io : IO, const : String, db_expr : String, pg : Tuple(Array(String), Array(String), Array(TypeInfo))) : Nil
        extensions, schemas, types = pg
        unless extensions.empty?
          io << "Saci::Record::Schema.enable_extensions(" << db_expr << ", [" << extensions.map(&.inspect).join(", ") << "] of String)\n"
        end
        unless schemas.empty?
          io << "Saci::Record::Schema.create_schemas(" << db_expr << ", [" << schemas.map(&.inspect).join(", ") << "] of String)\n"
        end
        unless types.empty?
          io << const << " = [\n"
          types.each { |t| io << "  Saci::Record::Schema::TypeInfo.new(" << t.name.inspect << ", " << t.sql.inspect << "),\n" }
          io << "] of Saci::Record::Schema::TypeInfo\n"
          io << "Saci::Record::Schema.load_types(" << db_expr << ", " << const << ")\n"
        end
      end

      # Constant + `load_virtual_tables` call (nothing when there are none).
      private def self.emit_virtual_tables(io : IO, const : String, db_expr : String, vtables : Array(VirtualTableInfo)) : Nil
        return if vtables.empty?
        io << const << " = [\n"
        vtables.each do |v|
          io << "  Saci::Record::Schema::VirtualTableInfo.new(\n"
          io << "    " << v.name.inspect << ",\n"
          io << "    " << v.sql.inspect << ",\n"
          io << "    [\n"
          v.triggers.each { |t| io << "      " << t.inspect << ",\n" }
          io << "    ] of String,\n"
          io << "  ),\n"
        end
        io << "] of Saci::Record::Schema::VirtualTableInfo\n"
        io << "Saci::Record::Schema.load_virtual_tables(" << db_expr << ", " << const << ")\n"
      end

      private def self.emit_view(io : IO, v : ViewInfo) : Nil
        io << "  Saci::Record::Schema::ViewInfo.new(" << v.name.inspect << ", " << v.sql.inspect << "),\n"
      end

      private def self.parse_decimal(s : String) : Saci::Record::Decimal?
        Saci::Record::Decimal.new(s)
      rescue
        nil
      end

      private def self.value_literal(v : Value) : String
        case v
        when Nil                   then "nil"
        when Bool                  then v ? "true" : "false"
        when Int32, Int64          then "#{v}_i64"
        when Float32, Float64      then v.to_s
        when Saci::Record::Decimal then "BigDecimal.new(#{v.to_s.inspect})"
        when String                then v.inspect
        else                            "nil"
        end
      end

      # Escapes a baked URL for embedding in double quotes. `#{...}`
      # sequences pass through untouched (the primary default carries a
      # `#{env_name}` interpolation the generated file must resolve).
      private def self.crystal_escape(s : String) : String
        s.gsub("\\", "\\\\").gsub("\"", "\\\"")
      end

      private def self.introspect_with_notes(db : DB::Database | DB::Connection) : Tuple(Array(TableInfo), Array(String))
        notes = [] of String
        tables = case Record.adapter_of(db)
                 when :postgres then introspect_postgres(db, notes)
                 when :mysql    then introspect_mysql(db, notes)
                 else                introspect_sqlite(db, notes)
                 end
        {tables, notes}
      end

      private def self.keep_table?(name : String) : Bool
        _, base = Record.split_qualified(name)
        !SKIP_TABLES.includes?(base) && !base.starts_with?("sqlite_")
      end

      # `t.timestamps` detection: created_at + updated_at, both NOT NULL
      # without defaults (exactly what `t.timestamps` generates). The
      # pair is removed from the column list and re-emitted by the loader.
      private def self.extract_timestamps(cols : Array(ColumnDef)) : Tuple(Array(ColumnDef), Bool)
        ca = cols.index { |c| c.name == "created_at" }
        ua = cols.index { |c| c.name == "updated_at" }
        if ca && ua
          c1, c2 = cols[ca], cols[ua]
          plain = {c1, c2}.all? { |c| c.logical_type.in?(:datetime, :text) && c.precision.nil? && c.sql_type.nil? && c.default_sql.nil? }
          if plain && !c1.null && !c2.null && c1.default_value.nil? && c2.default_value.nil? && !c1.primary_key && !c2.primary_key
            return {cols.reject { |c| c.name == "created_at" || c.name == "updated_at" }, true}
          end
        end
        {cols, false}
      end

      private def self.any_to_str(v) : String?
        case v
        when Nil    then nil
        when String then v
        when Bytes  then String.new(v)
        else             v.to_s
        end
      end

      private def self.any_to_i64(v) : Int64
        case v
        when Nil    then 0_i64
        when Bool   then v ? 1_i64 : 0_i64
        when Number then v.to_i64
        when String then v.strip.to_i64? || 0_i64
        when Time   then v.to_unix
        else             0_i64
        end
      end

      private def self.any_to_bool(v) : Bool
        case v
        when Nil    then false
        when Bool   then v
        when Number then v != 0
        when String
          s = v.strip.downcase
          s == "1" || {"t", "true", "y", "yes"}.includes?(s)
        else false
        end
      end

      private def self.introspect_sqlite(db : DB::Database | DB::Connection, notes : Array(String)) : Array(TableInfo)
        names = [] of String
        Record.query_compat(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'schema_migrations' ORDER BY name") do |rs|
          rs.each { names << rs.read(String) }
        end
        # Virtual tables and their shadow tables are dumped through
        # `virtual_tables` (their DDL is module-specific, not columns).
        virtual = Introspection.virtual_and_shadow_tables(db).to_set
        names.select { |n| keep_table?(n) && !virtual.includes?(n) }.map { |n| introspect_sqlite_table(db, n, notes) }
      end

      private def self.introspect_sqlite_table(db : DB::Database | DB::Connection, table : String, notes : Array(String)) : TableInfo
        qt = table.gsub('"', "\"\"")
        create_sql = ""
        Record.query_compat(db, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [table] of Value) do |rs|
          rs.each { create_sql = any_to_str(rs.read) || "" }
        end
        generated = create_sql.empty? ? ({} of String => Tuple(String, Bool)) : Introspection.sqlite_generated_columns(create_sql)
        cols = [] of ColumnDef
        Record.query_compat(db, "PRAGMA table_xinfo(\"#{qt}\")") do |rs|
          rs.each do
            cid = any_to_i64(rs.read)
            name = any_to_str(rs.read) || "col#{cid}"
            decltype = any_to_str(rs.read) || "TEXT"
            notnull = any_to_bool(rs.read)
            dflt_raw = rs.read
            pk = any_to_i64(rs.read) != 0
            hidden = any_to_i64(rs.read)
            unless hidden == 1
              logical = sqlite_reverse_type(decltype, pk)
              default, note = sqlite_parse_default(table, name, dflt_raw, logical)
              notes << note if note
              gen = generated[name]?
              cols << sqlite_column_def(name, logical, !notnull && !pk, default, pk, gen)
            end
          end
        end
        idxs = Introspection.indexes(db, table).map do |ix|
          IndexInfo.new(ix.name, ix.columns, ix.unique, where: ix.where)
        end
        idxs.sort_by!(&.name)
        columns, timestamps = extract_timestamps(cols)
        checks = Introspection.check_constraints(db, table).map { |c| CheckInfo.new(c.name, c.expression) }
        TableInfo.new(table, columns, idxs, timestamps, checks, strict: Introspection.sqlite_strict?(db, table))
      end

      # Builds a SQLite ColumnDef, optionally carrying a parsed generated
      # expression. Kept as a helper (rather than a long `ColumnDef.new`
      # call inside the PRAGMA block) to keep the codegen simple.
      private def self.sqlite_column_def(name : String, logical : Symbol, null : Bool, default : Value, primary : Bool, gen : Tuple(String, Bool)?) : ColumnDef
        if gen
          ColumnDef.new(name, logical, null, default, primary, nil, nil, generated_as: gen[0], stored: gen[1])
        else
          ColumnDef.new(name, logical, null, default, primary)
        end
      end

      # Matches `Record.db_type` forward maps exactly; SQLite shares
      # storage across logical types (see module docs), so several kinds
      # collapse here — the collapse is stable across dump/load cycles.
      private def self.sqlite_reverse_type(decltype : String, primary : Bool) : Symbol
        TypeMapping.sqlite_logical(decltype, primary)
      end

      private def self.sqlite_parse_default(table : String, column : String, raw, logical : Symbol = :text) : Tuple(Value, String?)
        case raw
        when Nil    then {nil, nil}
        when Bool   then {raw, nil}
        when Float  then {raw.to_f64, nil}
        when Number then {raw.to_i64, nil}
        when Time   then {nil, "#{table}.#{column}: datetime default does not round-trip; normalized to no default"}
        when String
          s = raw.strip
          return {nil, nil} if s.empty? || s.upcase == "NULL"
          if s.size >= 2 && s.starts_with?("'") && s.ends_with?("'")
            inner = s[1..-2].gsub("''", "'")
            if logical == :decimal
              if decimal = parse_decimal(inner)
                return {decimal, nil}
              end
            end
            return {inner, nil}
          end
          if s.size >= 2 && s.starts_with?("\"") && s.ends_with?("\"")
            inner = s[1..-2]
            if logical == :decimal
              if decimal = parse_decimal(inner)
                return {decimal, nil}
              end
            end
            return {inner, nil}
          end
          up = s.upcase
          return {true, nil} if up == "TRUE"
          return {false, nil} if up == "FALSE"
          if {"CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME"}.includes?(up)
            return {nil, "#{table}.#{column}: default #{s} does not round-trip; normalized to no default"}
          end
          if logical == :decimal
            if decimal = parse_decimal(s)
              return {decimal, nil}
            end
          end
          return {s.to_i64, nil} if s.to_i64?
          return {s.to_f64, nil} if s.to_f64?
          {nil, "#{table}.#{column}: default #{raw.inspect} does not round-trip; normalized to no default"}
        else
          {nil, "#{table}.#{column}: default does not round-trip; normalized to no default"}
        end
      end

      # Every application table of every non-system schema. Tables of the
      # default schema (`current_schema()`, normally `public`) keep their
      # bare name; the others are named `"schema.table"`. Extension-owned
      # tables (PostGIS `spatial_ref_sys`, …) are skipped.
      private def self.introspect_postgres(db : DB::Database | DB::Connection, notes : Array(String)) : Array(TableInfo)
        default_schema = Introspection.pg_default_schema(db)
        names = Introspection.pg_user_tables(db).map { |(schema, table)| Introspection.pg_display_name(schema, table, default_schema) }
        names.select { |n| keep_table?(n) }.sort.map { |n| introspect_postgres_table(db, n, notes) }
      end

      private def self.introspect_postgres_table(db : DB::Database | DB::Connection, table : String, notes : Array(String)) : TableInfo
        cols = Introspection.pg_column_rows(db, table).map do |r|
          default_sql = nil
          default = nil
          if r.logical == :custom || r.logical == :array
            default_sql = r.default_raw.presence
          else
            default, note = pg_parse_default(table, r.name, r.logical, r.default_raw)
            notes << note if note
          end
          precision, scale = r.precision, r.scale
          if r.logical == :decimal && precision == 38 && scale == 18
            precision, scale = nil, nil
          end
          ColumnDef.new(r.name, r.logical, r.null, default, r.primary_key, nil, precision, scale,
            default_sql: default_sql, subtype: r.subtype, size: r.size, generated_as: r.generation, stored: !r.generation.nil?, sql_type: r.sql_type)
        end
        idxs = Introspection.indexes(db, table).map do |ix|
          IndexInfo.new(ix.name, ix.columns, ix.unique, using: ix.using, opclass: ix.opclass, include: ix.include, where: ix.where, with: ix.with)
        end
        columns, timestamps = extract_timestamps(cols)
        checks = Introspection.check_constraints(db, table).map { |c| CheckInfo.new(c.name, c.expression) }
        if key = Introspection.partition_key(db, table)
          return TableInfo.new(table, columns, idxs, timestamps, checks, partition_by: key, partitions: partitions(db, table))
        end
        TableInfo.new(table, columns, idxs, timestamps, checks)
      end

      # Returns `{logical, subtype}`; subtype is only set for PG range
      # types so `t.range subtype:` survives a dump. `numeric` remains
      # `:decimal` (the historical mapping); Saci's own forward map writes
      # `DOUBLE PRECISION`, which reads back as `:float` exactly as before.
      private def self.pg_reverse_type(data_type : String, udt_name : String, column_default : String?, primary : Bool) : Tuple(Symbol, Symbol?)
        TypeMapping.pg_logical(data_type, udt_name, column_default, primary)
      end

      private def self.pg_parse_default(table : String, column : String, logical : Symbol, raw : String?) : Tuple(Value, String?)
        return {nil, nil} if raw.nil? || raw.empty?
        s = raw.strip
        return {nil, nil} if s.starts_with?("nextval")
        return {true, nil} if s == "true"
        return {false, nil} if s == "false"
        if s.starts_with?("'")
          if m = s.match(/\A'(.*)'::[\w ]+\z/m)
            value = m[1].gsub("''", "'")
            return {parse_decimal(value) || value, nil} if logical == :decimal
            return {value, nil}
          end
          return {s, nil} if logical == :string || logical == :text
        end
        if logical == :decimal
          if decimal = parse_decimal(s)
            return {decimal, nil}
          end
        end
        if i = s.to_i64?
          return {logical == :boolean ? (i != 0) : i, nil}
        end
        if f = s.to_f64?
          return {f, nil}
        end
        if {"CURRENT_TIMESTAMP", "CURRENT_DATE", "NOW()", "CURRENT_TIME"}.includes?(s.upcase)
          return {nil, "#{table}.#{column}: default #{s} does not round-trip; normalized to no default"}
        end
        {nil, "#{table}.#{column}: default #{raw.inspect} does not round-trip; normalized to no default"}
      end

      private def self.introspect_mysql(db : DB::Database | DB::Connection, notes : Array(String)) : Array(TableInfo)
        names = [] of String
        Record.query_compat(db, "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name != 'schema_migrations' AND table_type = 'BASE TABLE' ORDER BY table_name") do |rs|
          rs.each { names << (any_to_str(rs.read) || next) }
        end
        names.select { |n| keep_table?(n) }.map { |n| introspect_mysql_table(db, n, notes) }
      end

      private def self.introspect_mysql_table(db : DB::Database | DB::Connection, table : String, notes : Array(String)) : TableInfo
        pk_cols = Set(String).new
        Record.query_compat(db, "SELECT column_name FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ? AND index_name = 'PRIMARY' ORDER BY seq_in_index", [table] of Value) do |rs|
          rs.each { pk_cols << (any_to_str(rs.read) || next) }
        end
        cols = [] of ColumnDef
        Record.query_compat(db, "SELECT column_name, column_type, data_type, is_nullable, column_default, extra, generation_expression FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ? ORDER BY ordinal_position", [table] of Value) do |rs|
          rs.each do
            name = any_to_str(rs.read) || next
            column_type = (any_to_str(rs.read) || "").downcase
            data_type = (any_to_str(rs.read) || "").downcase
            nullable = (any_to_str(rs.read) || "YES").upcase == "YES"
            dflt_raw = any_to_str(rs.read)
            extra = (any_to_str(rs.read) || "").downcase
            generation = any_to_str(rs.read)
            primary = pk_cols.includes?(name)
            logical = mysql_reverse_type(column_type, data_type, extra, primary)
            default, note = mysql_parse_default(table, name, logical, dflt_raw, extra)
            notes << note if note
            generated = extra.includes?("generated") || !(generation.nil? || generation.empty?)
            size = nil
            if logical == :bit
              if m = column_type.match(/\Abit\((\d+)\)\z/)
                size = m[1].to_i32
              end
            end
            cols << ColumnDef.new(name, logical, nullable && !primary, default, primary, nil, nil,
              size: size, generated_as: generated ? generation : nil, stored: extra.includes?("stored"))
          end
        end
        grouped = {} of String => NamedTuple(unique: Bool, cols: Array(Tuple(Int64, String)))
        Record.query_compat(db, "SELECT index_name, non_unique, seq_in_index, column_name FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ? AND index_name != 'PRIMARY' ORDER BY index_name, seq_in_index", [table] of Value) do |rs|
          rs.each do
            name = any_to_str(rs.read) || next
            non_unique = any_to_i64(rs.read) != 0
            seq = any_to_i64(rs.read)
            col = any_to_str(rs.read) || next
            entry = grouped[name]? || {unique: !non_unique, cols: [] of Tuple(Int64, String)}
            entry[:cols] << {seq, col}
            grouped[name] = {unique: entry[:unique], cols: entry[:cols]}
          end
        end
        idxs = grouped.map do |name, entry|
          IndexInfo.new(name, entry[:cols].sort_by(&.[0]).map(&.[1]), entry[:unique])
        end.sort_by!(&.name)
        columns, timestamps = extract_timestamps(cols)
        checks = Introspection.check_constraints(db, table).map { |c| CheckInfo.new(c.name, c.expression) }
        TableInfo.new(table, columns, idxs, timestamps, checks)
      end

      # Matches `Record.db_type` forward maps: MySQL stores JSON as TEXT
      # (crystal-mysql cannot decode the native JSON wire type), so a
      # native `json` column maps back to :text exactly like our DDL does.
      # `:uuid`/`:binary` are our forward maps for CHAR(36)/BLOB.
      private def self.mysql_reverse_type(column_type : String, data_type : String, extra : String, primary : Bool) : Symbol
        TypeMapping.mysql_logical(column_type, data_type, extra, primary)
      end

      private def self.mysql_parse_default(table : String, column : String, logical : Symbol, raw : String?, extra : String) : Tuple(Value, String?)
        return {nil, nil} if raw.nil?
        s = raw.strip
        return {nil, nil} if s.empty? || s.upcase == "NULL"
        if extra.includes?("auto_increment")
          return {nil, nil}
        end
        up = s.upcase
        if {"CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME", "NOW()", "CURDATE()"}.includes?(up) || up.starts_with?("CURRENT_TIMESTAMP(")
          return {nil, "#{table}.#{column}: default #{s} does not round-trip; normalized to no default"}
        end
        unquoted = if s.size >= 2 && s.starts_with?("'") && s.ends_with?("'")
                     s[1..-2].gsub("''", "'").gsub("\\\\", "\\")
                   else
                     s
                   end
        case logical
        when :boolean
          return {false, nil} if {"0", "b'0'", "false"}.includes?(unquoted.downcase)
          return {true, nil} if {"1", "b'1'", "true"}.includes?(unquoted.downcase)
        when :integer, :bigint
          return {unquoted.to_i64, nil} if unquoted.to_i64?
        when :decimal
          if decimal = parse_decimal(unquoted)
            return {decimal, nil}
          end
        when :float
          return {unquoted.to_f64, nil} if unquoted.to_f64?
        when :string, :text
          return {unquoted, nil}
        end
        if i = unquoted.to_i64?
          return {i, nil}
        end
        if f = unquoted.to_f64?
          return {f, nil}
        end
        {unquoted, nil}
      end
    end
  end
end
