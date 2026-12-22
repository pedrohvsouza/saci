module Saci
  module Record
    # Read-only database introspection used by migrations and the schema
    # tooling. All statements go through `Record.query_compat`, so
    # placeholders adapt per adapter and `sqlite3`/`pg`/`mysql` drivers are
    # never required by this file itself.
    #
    # Adapter backing:
    # * SQLite — `sqlite_master` + `PRAGMA table_xinfo/index_list/
    #   index_info/foreign_key_list`; CHECK constraints are parsed from
    #   the stored CREATE TABLE SQL (SQLite has no pragma for them).
    # * PostgreSQL — `pg_catalog` (`pg_attribute`, `pg_index`, `pg_am`,
    #   `pg_opclass`) plus `information_schema` for constraints. Names
    #   resolve through `to_regclass`, so `"staging.sectors"` and
    #   `search_path` lookups both work; tables outside the default schema
    #   are reported as `"schema.table"`.
    # * MySQL — `information_schema`.
    #
    # The migration DSL exposes shortcuts with the same names and an
    # optional database argument (`Saci::Record.table_exists?(:users)`).
    module Introspection
      # One column. `type` is the logical migration type (same vocabulary
      # as `ColumnDef#logical_type`); `generated_as` is set when the
      # adapter reports a generated-column expression.
      struct ColumnInfo
        getter name : String
        getter type : Symbol
        getter null : Bool
        getter default : Value
        getter primary_key : Bool
        getter generated : Bool
        getter generated_as : String?
        getter subtype : Symbol?
        getter size : Int32?
        # Raw SQL default for expression defaults (e.g. CURRENT_TIMESTAMP)
        # so SQLite table rebuilds can preserve them verbatim.
        getter default_sql : String?
        # Generated columns: expression is nil when the adapter cannot
        # report it (SQLite < 3.31 or an unparsable CREATE statement).
        getter stored : Bool
        # Verbatim SQL type of `:custom` columns (types Saci does not model).
        getter sql_type : String?
        # `numeric(p,s)` / `timestamp(p)` modifiers (nil when absent or the
        # adapter does not report them).
        getter precision : Int32?
        getter scale : Int32?

        def initialize(@name : String, @type : Symbol, @null : Bool, @default : Value, @primary_key : Bool, @generated : Bool = false, @generated_as : String? = nil, @subtype : Symbol? = nil, @size : Int32? = nil, @default_sql : String? = nil, @stored : Bool = false, @sql_type : String? = nil, @precision : Int32? = nil, @scale : Int32? = nil)
        end

        # True for a column whose type Saci has no logical type for (kept
        # verbatim through `sql_type`).
        def custom_type? : Bool
          @type == :custom
        end

        # Alias matching `ColumnDef#logical_type`.
        def logical_type : Symbol
          @type
        end
      end

      # One index. `columns` holds column names and expressions (an entry
      # that is not a plain identifier, see `Migration.index_expression?`).
      # `using` is the access method when it is not the default btree;
      # `opclass` maps entries to non-default operator classes; `include`
      # lists covering columns; `where` is the partial-index predicate;
      # `with` the storage parameters (`"lists=100"`).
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

        def expression? : Bool
          columns.any? { |c| Migration.index_expression?(c) }
        end
      end

      struct ForeignKeyInfo
        getter name : String
        getter column : String
        getter to_table : String
        getter to_column : String
        getter on_delete : String?
        getter deferrable : Symbol?

        def initialize(@name : String, @column : String, @to_table : String, @to_column : String, @on_delete : String? = nil, @deferrable : Symbol? = nil)
        end
      end

      struct CheckConstraintInfo
        getter name : String?
        getter expression : String

        def initialize(@name : String?, @expression : String)
        end
      end

      struct ViewInfo
        getter name : String
        # SELECT body (the part after `AS`) so the schema dumper can emit
        # adapter-neutral `create_view` calls.
        getter sql : String

        def initialize(@name : String, @sql : String)
        end
      end

      def self.table_exists?(db : DB::Database | DB::Connection, table : String | Symbol) : Bool
        name = table.to_s
        case Record.adapter_of(db)
        when :postgres
          exists?(db, "SELECT 1 FROM pg_class WHERE oid = to_regclass(?) AND relkind IN ('r', 'p')", Record.quote(name, :postgres))
        when :mysql
          exists?(db, "SELECT 1 FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ? AND table_type = 'BASE TABLE'", name)
        else
          exists?(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", name)
        end
      end

      def self.view_exists?(db : DB::Database | DB::Connection, view : String | Symbol) : Bool
        name = view.to_s
        case Record.adapter_of(db)
        when :postgres
          exists?(db, "SELECT 1 FROM pg_class WHERE oid = to_regclass(?) AND relkind = 'v'", Record.quote(name, :postgres))
        when :mysql
          exists?(db, "SELECT 1 FROM information_schema.views WHERE table_schema = DATABASE() AND table_name = ?", name)
        else
          exists?(db, "SELECT 1 FROM sqlite_master WHERE type = 'view' AND name = ?", name)
        end
      end

      def self.data_source_exists?(db : DB::Database | DB::Connection, name : String | Symbol) : Bool
        table_exists?(db, name) || view_exists?(db, name) || materialized_view_exists?(db, name)
      end

      # True when `table` is a SQLite `STRICT` table (`PRAGMA table_list`,
      # SQLite 3.37+; older versions ignore the pragma, so false). Always
      # false on PostgreSQL/MySQL, which have no STRICT tables.
      def self.sqlite_strict?(db : DB::Database | DB::Connection, table : String | Symbol) : Bool
        return false unless Record.adapter_of(db) == :sqlite
        strict = false
        Record.query_compat(db, "PRAGMA table_list(\"#{table.to_s.gsub('"', "\"\"")}\")") do |rs|
          rs.each do
            5.times { rs.read } # schema, name, type, ncol, wr
            strict = bool(rs.read)
          end
        end
        strict
      end

      # Shadow-table suffixes SQLite creates for each virtual table module
      # (FTS5, FTS3/4, R*Tree).
      SQLITE_SHADOW_SUFFIXES = ["_data", "_idx", "_config", "_docsize", "_content", "_segments", "_segdir", "_stat", "_node", "_parent", "_rowid"]

      # One SQLite virtual table: its module (`"fts5"`, `"rtree"`, …,
      # lowercased), the module arguments of its CREATE VIRTUAL TABLE
      # statement and the shadow tables that exist for it.
      struct VirtualTableInfo
        getter name : String
        getter module_name : String
        getter arguments : Array(String)
        getter shadow_tables : Array(String)

        def initialize(@name : String, @module_name : String, @arguments : Array(String), @shadow_tables : Array(String))
        end

        def fts? : Bool
          module_name.in?("fts3", "fts4", "fts5")
        end

        # Value of the FTS `content=` option: nil when absent (the index
        # stores its own copy of the text), `""` for a contentless index,
        # otherwise the external content table.
        def fts_content : String?
          arguments.each do |arg|
            if m = arg.match(/\Acontent\s*=\s*(.*)\z/im)
              return Introspection.unquote_sql_value(m[1].strip)
            end
          end
          nil
        end
      end

      # Virtual tables of a SQLite database (with their shadow tables), in
      # `sqlite_master` order. SQLite only: callers check the adapter.
      def self.sqlite_virtual_tables(db : DB::Database | DB::Connection) : Array(VirtualTableInfo)
        rows = [] of Tuple(String, String)
        Record.query_compat(db, "SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' ORDER BY rowid") do |rs|
          rs.each { rows << {rs.read(String), rs.read(String)} }
        end
        names = rows.map(&.[0]).to_set
        rows.compact_map do |(name, sql)|
          m = sql.match(/\ACREATE\s+VIRTUAL\s+TABLE\s.*?\bUSING\s+["`\[]?(\w+)/im)
          next unless m
          args = [] of String
          if (open = sql.index('(', m.end(0))) && (close = sql.rindex(')')) && close > open
            args = split_top_level(sql[(open + 1)...close]).map(&.strip).reject(&.empty?)
          end
          shadows = SQLITE_SHADOW_SUFFIXES.map { |s| name + s }.select { |t| names.includes?(t) }
          VirtualTableInfo.new(name, m[1].downcase, args, shadows)
        end
      end

      # Names of the SQLite virtual tables plus their shadow tables (empty
      # on other adapters): internal to the module that owns them, so no
      # model maps them and `clean_database!` never deletes from them
      # directly.
      def self.virtual_and_shadow_tables(db : DB::Database | DB::Connection) : Array(String)
        return [] of String unless Record.adapter_of(db) == :sqlite
        sqlite_virtual_tables(db).flat_map { |v| [v.name] + v.shadow_tables }
      end

      # `'x'` / `"x"` / `` `x` `` / `[x]` → `x` (doubled quotes collapsed);
      # bare values are returned as is.
      def self.unquote_sql_value(raw : String) : String
        return raw if raw.size < 2
        first, last = raw[0], raw[-1]
        if first.in?('\'', '"', '`') && last == first
          raw[1...-1].gsub("#{first}#{first}", first.to_s)
        elsif first == '[' && last == ']'
          raw[1...-1]
        else
          raw
        end
      end

      def self.column_exists?(db : DB::Database | DB::Connection, table : String | Symbol, column : String | Symbol) : Bool
        columns(db, table).any? { |c| c.name == column.to_s }
      end

      # Matches by explicit `name:` and/or column list. A single column
      # token also matches an index *name* (Rails-style convenience).
      def self.index_exists?(db : DB::Database | DB::Connection, table : String | Symbol, columns : String | Symbol | Array(String | Symbol) | Nil = nil, name : String? = nil) : Bool
        list = case columns
               when Nil   then nil
               when Array then columns.map(&.to_s)
               else            [columns.to_s]
               end
        indexes(db, table).any? do |idx|
          name_ok = name.nil? || idx.name == name
          cols_ok = if list.nil?
                      true
                    elsif list.size == 1
                      idx.name == list[0] || idx.columns == list
                    else
                      idx.columns == list
                    end
          name_ok && cols_ok
        end
      end

      def self.foreign_key_exists?(db : DB::Database | DB::Connection, from_table : String | Symbol, to_table : String | Symbol | Nil = nil, column : String | Symbol | Nil = nil, name : String? = nil) : Bool
        foreign_keys(db, from_table).any? do |fk|
          (name.nil? || fk.name == name) &&
            (to_table.nil? || fk.to_table == to_table.to_s) &&
            (column.nil? || fk.column == column.to_s)
        end
      end

      def self.columns(db : DB::Database | DB::Connection, table : String | Symbol) : Array(ColumnInfo)
        case Record.adapter_of(db)
        when :postgres then pg_columns(db, table.to_s)
        when :mysql    then mysql_columns(db, table.to_s)
        else                sqlite_columns(db, table.to_s)
        end
      end

      def self.indexes(db : DB::Database | DB::Connection, table : String | Symbol) : Array(IndexInfo)
        case Record.adapter_of(db)
        when :postgres then pg_indexes(db, table.to_s)
        when :mysql    then mysql_indexes(db, table.to_s)
        else                sqlite_indexes(db, table.to_s)
        end
      end

      def self.foreign_keys(db : DB::Database | DB::Connection, table : String | Symbol) : Array(ForeignKeyInfo)
        case Record.adapter_of(db)
        when :postgres then pg_foreign_keys(db, table.to_s)
        when :mysql    then mysql_foreign_keys(db, table.to_s)
        else                sqlite_foreign_keys(db, table.to_s)
        end
      end

      def self.check_constraints(db : DB::Database | DB::Connection, table : String | Symbol) : Array(CheckConstraintInfo)
        case Record.adapter_of(db)
        when :postgres then pg_checks(db, table.to_s)
        when :mysql    then mysql_checks(db, table.to_s)
        else                sqlite_checks(db, table.to_s)
        end
      end

      def self.views(db : DB::Database | DB::Connection) : Array(ViewInfo)
        return pg_views(db) if Record.adapter_of(db) == :postgres
        names = [] of String
        sql = case Record.adapter_of(db)
              when :mysql
                "SELECT table_name FROM information_schema.views WHERE table_schema = DATABASE() ORDER BY table_name"
              else
                "SELECT name FROM sqlite_master WHERE type = 'view' AND name NOT LIKE 'sqlite_%' ORDER BY name"
              end
        Record.query_compat(db, sql) do |rs|
          rs.each { names << (str(rs.read) || next) }
        end
        names.map { |n| ViewInfo.new(n, view_body(db, n)) }
      end

      private def self.exists?(db : DB::Database | DB::Connection, sql : String, arg : String) : Bool
        found = false
        Record.query_compat(db, sql, [arg] of Value) do |rs|
          rs.each { found = true }
        end
        found
      end

      private def self.str(v) : String?
        case v
        when Nil    then nil
        when String then v
        when Bytes  then String.new(v)
        else             v.to_s
        end
      end

      private def self.i64(v) : Int64
        case v
        when Nil    then 0_i64
        when Bool   then v ? 1_i64 : 0_i64
        when Number then v.to_i64
        when String then v.strip.to_i64? || 0_i64
        else             0_i64
        end
      end

      private def self.bool(v) : Bool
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

      private def self.sqlite_columns(db : DB::Database | DB::Connection, table : String) : Array(ColumnInfo)
        qt = table.gsub('"', "\"\"")
        generated = sqlite_generated_columns(sqlite_table_sql(db, table) || "")
        out = [] of ColumnInfo
        # table_xinfo has a 7th `hidden` column (0 normal, 2/3 generated).
        Record.query_compat(db, "PRAGMA table_xinfo(\"#{qt}\")") do |rs|
          rs.each do
            rs.read # cid
            name = str(rs.read) || "col#{out.size}"
            decltype = str(rs.read) || "TEXT"
            notnull = bool(rs.read)
            dflt_raw = rs.read
            pk = i64(rs.read) != 0
            hidden = i64(rs.read)
            unless hidden == 1 # hidden virtual-table column
              logical = TypeMapping.sqlite_logical(decltype, pk)
              is_generated = hidden == 2 || hidden == 3
              gen = generated[name]?
              out << sqlite_column_info(name, logical, !notnull && !pk, sqlite_default(dflt_raw), pk, is_generated,
                gen, sqlite_expression_default(dflt_raw))
            end
          end
        end
        out
      end

      # Constructor isolated from the PRAGMA block to avoid a Crystal
      # codegen issue with long `ColumnInfo.new` calls in result-set
      # closures (ResultSet virtual downcast).
      private def self.sqlite_column_info(name : String, logical : Symbol, null : Bool, default : Value, primary : Bool, is_generated : Bool, gen : Tuple(String, Bool)?, default_sql : String?) : ColumnInfo
        ColumnInfo.new(name, logical, null, default, primary, is_generated,
          gen.try(&.[0]), nil, nil, default_sql, gen.try(&.[1]) || false)
      end

      private def self.sqlite_table_sql(db : DB::Database | DB::Connection, table : String) : String?
        sql = nil
        Record.query_compat(db, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [table] of Value) do |rs|
          rs.each { sql = str(rs.read) }
        end
        sql
      end

      # Extracts `{column => {expression, stored?}}` from CREATE TABLE SQL.
      # Generated columns are invisible to `PRAGMA table_info` (they only
      # appear in `table_xinfo`) and SQLite exposes no pragma for their
      # expression, so the stored DDL is the only source.
      def self.sqlite_generated_columns(sql : String) : Hash(String, Tuple(String, Bool))
        result = {} of String => Tuple(String, Bool)
        paren_open = sql.index('(')
        paren_close = sql.rindex(')')
        return result unless paren_open && paren_close && paren_close > paren_open
        split_top_level(sql[(paren_open + 1)...paren_close]).each do |part|
          text = part.strip
          next if text.empty?
          name = leading_identifier(text)
          next unless name
          next if {"CONSTRAINT", "PRIMARY", "FOREIGN", "UNIQUE", "CHECK"}.includes?(name.upcase)
          if m = text.match(/\bAS\s*\(/i)
            start = text.index('(', m.begin(0))
            next unless start
            finish = matching_paren(text, start)
            next unless finish
            expr = text[(start + 1)...finish].strip
            stored = text[(finish + 1)..].downcase.includes?("stored")
            result[name] = {expr, stored}
          end
        end
        result
      end

      private def self.split_top_level(body : String) : Array(String)
        parts = [] of String
        depth = 0
        quote = nil
        start = 0
        i = 0
        while i < body.size
          ch = body[i]
          if q = quote
            if ch == q
              quote = nil if i + 1 >= body.size || body[i + 1] != q
              i += 1 if i + 1 < body.size && body[i + 1] == q
            end
          else
            case ch
            when '\'', '"', '`'
              quote = ch
            when '['
              quote = ']'
            when '('
              depth += 1
            when ')'
              depth -= 1
            when ','
              if depth == 0
                parts << body[start...i]
                start = i + 1
              end
            end
          end
          i += 1
        end
        parts << body[start..]
        parts
      end

      private def self.leading_identifier(text : String) : String?
        return nil if text.empty?
        case text[0]
        when '"', '`', '['
          close = text[0] == '[' ? ']' : text[0]
          if idx = text.index(close, 1)
            return text[1...idx]
          end
          nil
        else
          if m = text.match(/\A([A-Za-z_][A-Za-z0-9_$]*)/)
            m[1]
          end
        end
      end

      # Raw SQL for defaults that are expressions (CURRENT_TIMESTAMP, …);
      # nil for literals (which `sqlite_default` already decoded).
      private def self.sqlite_expression_default(raw) : String?
        return nil unless raw.is_a?(String)
        s = raw.strip
        return nil if s.empty? || s.upcase == "NULL"
        return nil if s.size >= 2 && ((s.starts_with?("'") && s.ends_with?("'")) || (s.starts_with?("\"") && s.ends_with?("\"")))
        return nil if s.to_i64? || s.to_f64? || {"TRUE", "FALSE"}.includes?(s.upcase)
        s
      end

      private def self.sqlite_default(raw) : Value
        case raw
        when Nil    then nil
        when Bool   then raw
        when Float  then raw.to_f64
        when Number then raw.to_i64
        when String
          s = raw.strip
          return nil if s.empty? || s.upcase == "NULL"
          if s.size >= 2 && s.starts_with?("'") && s.ends_with?("'")
            return s[1..-2].gsub("''", "'")
          end
          if s.size >= 2 && s.starts_with?("\"") && s.ends_with?("\"")
            return s[1..-2]
          end
          return true if s.upcase == "TRUE"
          return false if s.upcase == "FALSE"
          return s.to_i64 if s.to_i64?
          return s.to_f64 if s.to_f64?
          s
        else
          nil
        end
      end

      private def self.sqlite_indexes(db : DB::Database | DB::Connection, table : String) : Array(IndexInfo)
        qt = table.gsub('"', "\"\"")
        raw = [] of Tuple(String, Bool, Bool)
        Record.query_compat(db, "PRAGMA index_list(\"#{qt}\")") do |rs|
          rs.each do
            rs.read # seq
            name = str(rs.read) || ""
            unique = bool(rs.read)
            origin = str(rs.read) || ""
            partial = bool(rs.read)
            next if name.empty? || origin == "pk" || name.starts_with?("sqlite_autoindex_")
            raw << {name, unique, partial}
          end
        end
        raw.map do |(name, unique, partial)|
          qi = name.gsub('"', "\"\"")
          ordered = [] of Tuple(Int32, String)
          expression = false
          Record.query_compat(db, "PRAGMA index_info(\"#{qi}\")") do |irs|
            irs.each do
              seqno = i64(irs.read).to_i32
              cid = i64(irs.read)
              col = str(irs.read)
              expression = true if cid == -2
              ordered << {seqno, col} if col && cid != -2
            end
          end
          if (expression || partial) && (parsed = sqlite_index_definition(db, name))
            IndexInfo.new(name, parsed[0], unique, where: parsed[1])
          else
            IndexInfo.new(name, expression ? [] of String : ordered.sort_by(&.[0]).map(&.[1]), unique)
          end
        end.sort_by!(&.name)
      end

      # Entries (columns and expressions) and WHERE predicate of a SQLite
      # index, parsed from its CREATE INDEX statement (the pragmas report
      # neither expressions nor predicates).
      private def self.sqlite_index_definition(db : DB::Database | DB::Connection, name : String) : Tuple(Array(String), String?)?
        sql = nil
        Record.query_compat(db, "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [name] of Value) do |rs|
          rs.each { sql = str(rs.read) }
        end
        text = sql
        return nil if text.nil?
        on = text.match(/\bON\s+(?:"(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|[^\s(]+)\s*\(/im) || return nil
        open = on.end(0) - 1
        close = matching_paren(text, open) || return nil
        entries = split_top_level(text[(open + 1)...close]).map { |e| sqlite_index_entry(e.strip) }
        return nil if entries.any?(&.empty?)
        where = text[(close + 1)..].match(/\A\s*WHERE\s+(.*?)\s*\z/im).try(&.[1])
        {entries, where}
      end

      private def self.sqlite_index_entry(entry : String) : String
        while entry.starts_with?('(') && matching_paren(entry, 0) == entry.size - 1
          entry = entry[1...-1].strip
        end
        if m = entry.match(/\A("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|[A-Za-z_][A-Za-z0-9_$]*)(?:\s+(?:ASC|DESC))?\z/i)
          unquote_sql_value(m[1])
        else
          entry
        end
      end

      private def self.sqlite_foreign_keys(db : DB::Database | DB::Connection, table : String) : Array(ForeignKeyInfo)
        qt = table.gsub('"', "\"\"")
        out = [] of ForeignKeyInfo
        Record.query_compat(db, "PRAGMA foreign_key_list(\"#{qt}\")") do |rs|
          rs.each do
            rs.read # id
            rs.read # seq
            to_table = str(rs.read) || ""
            from = str(rs.read) || ""
            to = str(rs.read) || "id"
            rs.read # on_update
            on_delete = str(rs.read)
            rs.read # match
            out << ForeignKeyInfo.new(Migration.fk_constraint_name(table, from), from, to_table, to, on_delete)
          end
        end
        out
      end

      private def self.sqlite_checks(db : DB::Database | DB::Connection, table : String) : Array(CheckConstraintInfo)
        sql = nil
        Record.query_compat(db, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [table] of Value) do |rs|
          rs.each { sql = str(rs.read) }
        end
        sql.try { |s| parse_check_constraints(s) } || [] of CheckConstraintInfo
      end

      # Extracts `[CONSTRAINT name] CHECK (expr)` clauses from CREATE TABLE
      # SQL, honouring nested parentheses and quoted identifiers.
      private def self.parse_check_constraints(sql : String) : Array(CheckConstraintInfo)
        out = [] of CheckConstraintInfo
        offset = 0
        while (idx = sql.index(/CHECK\s*\(/i, offset))
          open = sql.index('(', idx)
          break unless open
          close = matching_paren(sql, open)
          unless close
            offset = idx + 1
            next
          end
          expr = sql[(open + 1)...close].strip
          prefix = sql[0...idx]
          name = nil
          if m = prefix.match(/\bCONSTRAINT\s+(?:"([^"]+)"|`([^`]+)`|\[([^\]]+)\]|([A-Za-z_][A-Za-z0-9_$]*))\s*\z/i)
            name = m[1]? || m[2]? || m[3]? || m[4]?
          end
          out << CheckConstraintInfo.new(name, expr)
          offset = close + 1
        end
        out
      end

      # Index of the `)` matching the `(` at `open`, skipping quoted
      # strings/identifiers. Returns nil when unbalanced.
      private def self.matching_paren(sql : String, open : Int32) : Int32?
        depth = 0
        quote = nil
        i = open
        while i < sql.size
          ch = sql[i]
          if q = quote
            if ch == q
              # doubled quote escapes
              quote = nil if i + 1 >= sql.size || sql[i + 1] != q
              i += 1 if i + 1 < sql.size && sql[i + 1] == q
            end
          else
            case ch
            when '\'', '"', '`'
              quote = ch
            when '('
              depth += 1
            when ')'
              depth -= 1
              return i if depth == 0
            end
          end
          i += 1
        end
        nil
      end

      # Schemas that never hold application tables.
      PG_SYSTEM_SCHEMA_SQL = "n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'"

      # Relations created by an extension (PostGIS `spatial_ref_sys`, its
      # `geometry_columns` view, …) belong to the extension, not the app.
      PG_NOT_EXTENSION_SQL = "NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')"

      # Schema that unqualified names resolve to (`current_schema()`,
      # normally `public`). Introspection reports tables of other schemas
      # as `"schema.table"`.
      def self.pg_default_schema(db : DB::Database | DB::Connection) : String
        str(Record.scalar_compat(db, "SELECT current_schema()::text")) || "public"
      end

      # `{schema, table}` of every application table in every non-system
      # schema (extension-owned tables and partitions excluded), sorted.
      def self.pg_user_tables(db : DB::Database | DB::Connection) : Array(Tuple(String, String))
        out = [] of Tuple(String, String)
        Record.query_compat(db, "SELECT n.nspname::text, c.relname::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition AND #{PG_SYSTEM_SCHEMA_SQL} AND #{PG_NOT_EXTENSION_SQL} ORDER BY 1, 2") do |rs|
          rs.each do
            schema = str(rs.read) || next
            table = str(rs.read) || next
            out << {schema, table}
          end
        end
        out
      end

      # Non-system schemas that are not owned by an extension, sorted.
      def self.pg_schemas(db : DB::Database | DB::Connection) : Array(String)
        out = [] of String
        Record.query_compat(db, "SELECT n.nspname::text FROM pg_namespace n WHERE #{PG_SYSTEM_SCHEMA_SQL} AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_namespace'::regclass AND d.objid = n.oid AND d.deptype = 'e') ORDER BY 1") do |rs|
          rs.each { out << (str(rs.read) || next) }
        end
        out
      end

      # `table` when `schema` is the default schema, else `schema.table`.
      def self.pg_display_name(schema : String, table : String, default_schema : String) : String
        schema == default_schema ? table : "#{schema}.#{table}"
      end

      # Resolves a (possibly schema-qualified) name the way PostgreSQL
      # does (`search_path` for unqualified names) to `{schema, table}`;
      # nil when no such relation exists.
      def self.pg_resolve(db : DB::Database | DB::Connection, name : String) : Tuple(String, String)?
        found = nil
        Record.query_compat(db, "SELECT n.nspname::text, c.relname::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = to_regclass(?)", [Record.quote(name, :postgres)] of Value) do |rs|
          rs.each do
            schema = str(rs.read)
            table = str(rs.read)
            found = {schema, table} if schema && table
          end
        end
        found
      end

      # `name` as introspection reports it: unqualified for a table in the
      # default schema, `schema.table` otherwise (unchanged when the
      # relation does not exist).
      def self.pg_canonical_name(db : DB::Database | DB::Connection, name : String, default_schema : String = pg_default_schema(db)) : String
        if found = pg_resolve(db, name)
          pg_display_name(found[0], found[1], default_schema)
        else
          schema, table = Record.split_qualified(name)
          schema == default_schema ? table : name
        end
      end

      # One PostgreSQL column as read from the catalog (shared by
      # `columns` and the schema dumper). `default_raw` is the SQL default
      # expression; `generation` the generated-column expression.
      struct PgColumnRow
        getter name : String
        getter logical : Symbol
        getter subtype : Symbol?
        getter sql_type : String?
        getter null : Bool
        getter default_raw : String?
        getter primary_key : Bool
        getter generation : String?
        getter size : Int32?
        getter precision : Int32?
        getter scale : Int32?

        def initialize(@name, @logical, @subtype, @sql_type, @null, @default_raw, @primary_key, @generation, @size, @precision, @scale)
        end
      end

      # Catalog rows for every column of `table` (empty when it does not
      # exist), in column order.
      def self.pg_column_rows(db : DB::Database | DB::Connection, table : String) : Array(PgColumnRow)
        out = [] of PgColumnRow
        Record.query_compat(db, <<-SQL, [Record.quote(table, :postgres)] of Value) do |rs|
          SELECT a.attname::text, t.typname::text, t.typtype::text, t.typcategory::text,
                 format_type(a.atttypid, a.atttypmod), a.atttypmod, a.attnotnull,
                 pg_get_expr(ad.adbin, ad.adrelid), a.attgenerated::text,
                 EXISTS (SELECT 1 FROM pg_index ix WHERE ix.indrelid = a.attrelid AND ix.indisprimary AND a.attnum = ANY(ix.indkey))
          FROM pg_attribute a
          JOIN pg_type t ON t.oid = a.atttypid
          LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
          WHERE a.attrelid = to_regclass(?) AND a.attnum > 0 AND NOT a.attisdropped
          ORDER BY a.attnum
          SQL
          rs.each do
            name = str(rs.read) || next
            typname = str(rs.read) || "text"
            typtype = str(rs.read) || "b"
            category = str(rs.read) || ""
            formatted = str(rs.read)
            typmod = i64(rs.read)
            notnull = bool(rs.read)
            expr = str(rs.read)
            generated = (str(rs.read) || "") == "s"
            primary = bool(rs.read)
            out << pg_column_row(name, typname, typtype, category, formatted, typmod, notnull, expr, generated, primary)
          end
        end
        out
      end

      private def self.pg_column_row(name : String, typname : String, typtype : String, category : String, formatted : String?, typmod : Int64, notnull : Bool, expr : String?, generated : Bool, primary : Bool) : PgColumnRow
        data_type = category == "A" ? "ARRAY" : "USER-DEFINED"
        domain = typtype == "d" ? typname : nil
        default_raw = generated ? nil : expr
        logical, subtype, sql_type = TypeMapping.pg_column_type(data_type, typname, formatted, default_raw, primary, domain)
        size = nil
        precision = nil
        scale = nil
        case logical
        when :bit, :bit_varying, :vector
          size = typmod.to_i32 if typmod > 0
        when :decimal
          if typmod >= 4
            precision = (((typmod - 4) >> 16) & 0xffff).to_i32
            scale = ((typmod - 4) & 0xffff).to_i32
          end
        when :datetime, :timestamptz
          precision = typmod.to_i32 if typmod >= 0
        end
        PgColumnRow.new(name, logical, subtype, sql_type, !notnull && !primary, default_raw, primary, generated ? expr : nil, size, precision, scale)
      end

      private def self.pg_columns(db : DB::Database | DB::Connection, table : String) : Array(ColumnInfo)
        pg_column_rows(db, table).map do |r|
          generated = !r.generation.nil?
          ColumnInfo.new(r.name, r.logical, r.null, pg_default(r.default_raw), r.primary_key, generated, r.generation, r.subtype, r.size, nil, generated, r.sql_type, r.precision, r.scale)
        end
      end

      private def self.pg_default(raw : String?) : Value
        return nil if raw.nil? || raw.empty?
        s = raw.strip
        return nil if s.starts_with?("nextval")
        return true if s == "true"
        return false if s == "false"
        if s.starts_with?("'")
          if m = s.match(/\A'(.*)'::[\w ]+\z/m)
            return m[1].gsub("''", "'")
          end
        end
        return s.to_i64 if s.to_i64?
        return s.to_f64 if s.to_f64?
        s
      end

      private def self.pg_indexes(db : DB::Database | DB::Connection, table : String) : Array(IndexInfo)
        rows = [] of Tuple(String, String, Bool, String?, String?, Int64, Int64, String?, String?)
        Record.query_compat(db, <<-SQL, [Record.quote(table, :postgres)] of Value) do |rs|
          SELECT i.relname::text, am.amname::text, ix.indisunique,
                 pg_get_expr(ix.indpred, ix.indrelid), array_to_string(i.reloptions, ', '),
                 k.n, ix.indnkeyatts,
                 CASE WHEN ix.indkey[k.n - 1] = 0 THEN pg_get_indexdef(ix.indexrelid, k.n, true)
                      ELSE (SELECT a.attname::text FROM pg_attribute a WHERE a.attrelid = ix.indrelid AND a.attnum = ix.indkey[k.n - 1]) END,
                 CASE WHEN k.n <= ix.indnkeyatts THEN
                   (SELECT CASE WHEN oc.opcdefault THEN NULL ELSE oc.opcname::text END FROM pg_opclass oc WHERE oc.oid = ix.indclass[k.n - 1])
                 END
          FROM pg_index ix
          JOIN pg_class i ON i.oid = ix.indexrelid
          JOIN pg_am am ON am.oid = i.relam
          CROSS JOIN LATERAL generate_series(1, ix.indnatts) AS k(n)
          WHERE ix.indrelid = to_regclass(?) AND NOT ix.indisprimary
          ORDER BY 1, 6
          SQL
          rs.each do
            name = str(rs.read) || next
            method = str(rs.read) || "btree"
            unique = bool(rs.read)
            where = str(rs.read)
            with_params = str(rs.read).presence
            n = i64(rs.read)
            nkey = i64(rs.read)
            entry = str(rs.read)
            opclass = str(rs.read)
            rows << {name, method, unique, where, with_params, n, nkey, entry, opclass}
          end
        end
        rows.group_by(&.[0]).map do |name, parts|
          first = parts.first
          keys = parts.select { |p| p[5] <= p[6] }
          included = parts.reject { |p| p[5] <= p[6] }.compact_map(&.[7])
          columns = keys.map { |p| p[7] || "" }
          ops = {} of String => String
          keys.each { |p| ops[p[7] || ""] = p[8].not_nil! if p[8] }
          IndexInfo.new(name, columns, first[2],
            using: first[1] == "btree" ? nil : first[1],
            opclass: ops.empty? ? nil : ops,
            include: included.empty? ? nil : included,
            where: first[3], with: first[4])
        end.sort_by!(&.name)
      end

      private def self.pg_foreign_keys(db : DB::Database | DB::Connection, table : String) : Array(ForeignKeyInfo)
        found = pg_resolve(db, table)
        return [] of ForeignKeyInfo unless found
        out = [] of ForeignKeyInfo
        default_schema = pg_default_schema(db)
        Record.query_compat(db, <<-SQL, [found[0], found[1]] of Value) do |rs|
          SELECT tc.constraint_name, kcu.column_name, ccu.table_schema, ccu.table_name,
                 ccu.column_name, rc.delete_rule, rc.is_deferrable,
                 rc.initially_deferred
          FROM information_schema.table_constraints tc
          JOIN information_schema.key_column_usage kcu
            ON kcu.constraint_schema = tc.constraint_schema
           AND kcu.constraint_name = tc.constraint_name
           AND kcu.table_name = tc.table_name
          JOIN information_schema.constraint_column_usage ccu
            ON ccu.constraint_schema = tc.constraint_schema
           AND ccu.constraint_name = tc.constraint_name
          LEFT JOIN information_schema.referential_constraints rc
            ON rc.constraint_schema = tc.constraint_schema
           AND rc.constraint_name = tc.constraint_name
          WHERE tc.constraint_type = 'FOREIGN KEY'
            AND tc.table_schema = ?
            AND tc.table_name = ?
          ORDER BY tc.constraint_name, kcu.ordinal_position
          SQL
          rs.each do
            name = str(rs.read) || next
            col = str(rs.read) || next
            to_schema = str(rs.read) || default_schema
            to_table = str(rs.read) || next
            to_col = str(rs.read) || "id"
            on_delete = str(rs.read)
            deferrable = (str(rs.read) || "NO").upcase == "YES" ? ((str(rs.read) || "NO").upcase == "DEFERRED" ? :deferred : :immediate) : nil
            out << ForeignKeyInfo.new(name, col, pg_display_name(to_schema, to_table, default_schema), to_col, on_delete, deferrable)
          end
        end
        out
      end

      private def self.pg_checks(db : DB::Database | DB::Connection, table : String) : Array(CheckConstraintInfo)
        found = pg_resolve(db, table)
        return [] of CheckConstraintInfo unless found
        out = [] of CheckConstraintInfo
        Record.query_compat(db, <<-SQL, [found[0], found[1]] of Value) do |rs|
          SELECT tc.constraint_name, cc.check_clause
          FROM information_schema.table_constraints tc
          JOIN information_schema.check_constraints cc
            ON cc.constraint_schema = tc.constraint_schema
           AND cc.constraint_name = tc.constraint_name
          WHERE tc.table_schema = ?
            AND tc.table_name = ?
            AND tc.constraint_type = 'CHECK'
          ORDER BY tc.constraint_name
          SQL
          rs.each do
            name = str(rs.read)
            expr = str(rs.read) || next
            # PostgreSQL 12+ exposes NOT NULL constraints as CHECKs.
            next if name && name.ends_with?("_not_null")
            out << CheckConstraintInfo.new(name, expr)
          end
        end
        out
      end

      # Views of every non-system schema (extension-owned views such as
      # PostGIS `geometry_columns` excluded), named like tables.
      private def self.pg_views(db : DB::Database | DB::Connection) : Array(ViewInfo)
        default_schema = pg_default_schema(db)
        out = [] of ViewInfo
        Record.query_compat(db, "SELECT n.nspname::text, c.relname::text, pg_get_viewdef(c.oid) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'v' AND #{PG_SYSTEM_SCHEMA_SQL} AND #{PG_NOT_EXTENSION_SQL} ORDER BY 1, 2") do |rs|
          rs.each do
            schema = str(rs.read) || next
            name = str(rs.read) || next
            body = str(rs.read) || ""
            out << ViewInfo.new(pg_display_name(schema, name, default_schema), body)
          end
        end
        out.sort_by!(&.name)
      end

      private def self.mysql_columns(db : DB::Database | DB::Connection, table : String) : Array(ColumnInfo)
        pk_cols = Set(String).new
        Record.query_compat(db, "SELECT column_name FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ? AND index_name = 'PRIMARY' ORDER BY seq_in_index", [table] of Value) do |rs|
          rs.each { pk_cols << (str(rs.read) || next) }
        end
        out = [] of ColumnInfo
        Record.query_compat(db, "SELECT column_name, column_type, data_type, is_nullable, column_default, extra, generation_expression FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ? ORDER BY ordinal_position", [table] of Value) do |rs|
          rs.each do
            name = str(rs.read) || next
            column_type = (str(rs.read) || "").downcase
            data_type = (str(rs.read) || "").downcase
            nullable = (str(rs.read) || "YES").upcase == "YES"
            dflt_raw = str(rs.read)
            extra = (str(rs.read) || "").downcase
            generation = str(rs.read)
            primary = pk_cols.includes?(name)
            logical = TypeMapping.mysql_logical(column_type, data_type, extra, primary)
            generated = extra.includes?("generated") || !(generation.nil? || generation.empty?)
            size = logical == :bit ? mysql_type_size(column_type) : nil
            out << ColumnInfo.new(name, logical, nullable && !primary, mysql_default(dflt_raw, logical, extra), primary, generated, generation, nil, size, nil, extra.includes?("stored"))
          end
        end
        out
      end

      private def self.mysql_type_size(column_type : String) : Int32?
        if m = column_type.match(/\Abit\((\d+)\)\z/)
          m[1].to_i32?
        end
      end

      private def self.mysql_default(raw : String?, logical : Symbol, extra : String) : Value
        return nil if raw.nil?
        s = raw.strip
        return nil if s.empty? || s.upcase == "NULL" || extra.includes?("auto_increment")
        up = s.upcase
        return nil if up.starts_with?("CURRENT_TIMESTAMP") || {"CURRENT_DATE", "CURRENT_TIME", "NOW()", "CURDATE()"}.includes?(up)
        unquoted = if s.size >= 2 && s.starts_with?("'") && s.ends_with?("'")
                     s[1..-2].gsub("''", "'").gsub("\\\\", "\\")
                   else
                     s
                   end
        case logical
        when :boolean
          return false if {"0", "b'0'", "false"}.includes?(unquoted.downcase)
          return true if {"1", "b'1'", "true"}.includes?(unquoted.downcase)
        when :integer, :bigint
          return unquoted.to_i64 if unquoted.to_i64?
        when :float, :decimal
          return unquoted.to_f64 if unquoted.to_f64?
        end
        unquoted
      end

      # MySQL 8 reports functional key parts in `EXPRESSION` with a NULL
      # `COLUMN_NAME`; plain columns leave `EXPRESSION` NULL.
      private def self.mysql_indexes(db : DB::Database | DB::Connection, table : String) : Array(IndexInfo)
        grouped = {} of String => NamedTuple(unique: Bool, cols: Array(Tuple(Int64, String)))
        Record.query_compat(db, "SELECT index_name, non_unique, seq_in_index, column_name, expression FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ? AND index_name != 'PRIMARY' ORDER BY index_name, seq_in_index", [table] of Value) do |rs|
          rs.each do
            name = str(rs.read) || next
            non_unique = i64(rs.read) != 0
            seq = i64(rs.read)
            col = str(rs.read)
            expr = str(rs.read)
            entry_text = col || expr || next
            entry = grouped[name]? || {unique: !non_unique, cols: [] of Tuple(Int64, String)}
            entry[:cols] << {seq, entry_text}
            grouped[name] = {unique: entry[:unique], cols: entry[:cols]}
          end
        end
        grouped.map { |name, entry| IndexInfo.new(name, entry[:cols].sort_by(&.[0]).map(&.[1]), entry[:unique]) }.sort_by!(&.name)
      end

      private def self.mysql_foreign_keys(db : DB::Database | DB::Connection, table : String) : Array(ForeignKeyInfo)
        out = [] of ForeignKeyInfo
        Record.query_compat(db, <<-SQL, [table] of Value) do |rs|
          SELECT kcu.constraint_name, kcu.column_name,
                 kcu.referenced_table_name, kcu.referenced_column_name,
                 rc.delete_rule
          FROM information_schema.key_column_usage kcu
          LEFT JOIN information_schema.referential_constraints rc
            ON rc.constraint_schema = kcu.constraint_schema
           AND rc.constraint_name = kcu.constraint_name
          WHERE kcu.table_schema = DATABASE()
            AND kcu.table_name = ?
            AND kcu.referenced_table_name IS NOT NULL
          ORDER BY kcu.constraint_name, kcu.ordinal_position
          SQL
          rs.each do
            name = str(rs.read) || next
            col = str(rs.read) || next
            to_table = str(rs.read) || next
            to_col = str(rs.read) || "id"
            out << ForeignKeyInfo.new(name, col, to_table, to_col, str(rs.read))
          end
        end
        out
      end

      private def self.mysql_checks(db : DB::Database | DB::Connection, table : String) : Array(CheckConstraintInfo)
        out = [] of CheckConstraintInfo
        Record.query_compat(db, <<-SQL, [table] of Value) do |rs|
          SELECT tc.constraint_name, cc.check_clause
          FROM information_schema.table_constraints tc
          JOIN information_schema.check_constraints cc
            ON cc.constraint_schema = tc.constraint_schema
           AND cc.constraint_name = tc.constraint_name
          WHERE tc.table_schema = DATABASE()
            AND tc.table_name = ?
            AND tc.constraint_type = 'CHECK'
          ORDER BY tc.constraint_name
          SQL
          rs.each do
            name = str(rs.read)
            expr = str(rs.read) || next
            out << CheckConstraintInfo.new(name, expr)
          end
        end
        out
      end

      private def self.view_body(db : DB::Database | DB::Connection, name : String) : String
        case Record.adapter_of(db)
        when :postgres
          body = ""
          Record.query_compat(db, "SELECT pg_get_viewdef(to_regclass(?))", [Record.quote(name, :postgres)] of Value) do |rs|
            rs.each { body = str(rs.read) || "" }
          end
          body
        when :mysql
          body = ""
          Record.query_compat(db, "SELECT view_definition FROM information_schema.views WHERE table_schema = DATABASE() AND table_name = ?", [name] of Value) do |rs|
            rs.each { body = str(rs.read) || "" }
          end
          body
        else
          sql = ""
          Record.query_compat(db, "SELECT sql FROM sqlite_master WHERE type = 'view' AND name = ?", [name] of Value) do |rs|
            rs.each { sql = str(rs.read) || "" }
          end
          strip_view_create(sql)
        end
      end

      private def self.strip_view_create(sql : String) : String
        if m = sql.match(/\ACREATE\s+(?:TEMP(?:ORARY)?\s+)?VIEW\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:"[^"]+"|`[^`]+`|\[[^\]]+\]|\S+)(?:\s*\([^)]*\))?\s+AS\s+(.*)\z/mi)
          m[1]
        else
          sql
        end
      end
    end

    # The database argument is optional and defaults to the primary
    # connection, so migrations and console sessions can ask
    # `Saci::Record.table_exists?(:users)`.

    def self.table_exists?(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.table_exists?(db, table)
    end

    def self.view_exists?(view : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.view_exists?(db, view)
    end

    def self.data_source_exists?(name : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.data_source_exists?(db, name)
    end

    def self.column_exists?(table : String | Symbol, column : String | Symbol, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.column_exists?(db, table, column)
    end

    def self.index_exists?(table : String | Symbol, columns : String | Symbol | Array(String | Symbol) | Nil = nil, db : DB::Database | DB::Connection = connection, name : String? = nil) : Bool
      Introspection.index_exists?(db, table, columns, name)
    end

    def self.foreign_key_exists?(from_table : String | Symbol, to_table : String | Symbol | Nil = nil, column : String | Symbol | Nil = nil, db : DB::Database | DB::Connection = connection, name : String? = nil) : Bool
      Introspection.foreign_key_exists?(db, from_table, to_table, column, name)
    end

    def self.columns(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Array(Introspection::ColumnInfo)
      Introspection.columns(db, table)
    end

    def self.indexes(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Array(Introspection::IndexInfo)
      Introspection.indexes(db, table)
    end

    def self.foreign_keys(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Array(Introspection::ForeignKeyInfo)
      Introspection.foreign_keys(db, table)
    end

    def self.check_constraints(table : String | Symbol, db : DB::Database | DB::Connection = connection) : Array(Introspection::CheckConstraintInfo)
      Introspection.check_constraints(db, table)
    end

    def self.views(db : DB::Database | DB::Connection = connection) : Array(Introspection::ViewInfo)
      Introspection.views(db)
    end

    # -- db-first overloads (same shape as `Schema.introspect(db)` and
    # `Introspection.*`) so callers can use either argument order.
    def self.table_exists?(db : DB::Database | DB::Connection, table : String | Symbol) : Bool
      Introspection.table_exists?(db, table)
    end

    def self.view_exists?(db : DB::Database | DB::Connection, view : String | Symbol) : Bool
      Introspection.view_exists?(db, view)
    end

    def self.data_source_exists?(db : DB::Database | DB::Connection, name : String | Symbol) : Bool
      Introspection.data_source_exists?(db, name)
    end

    def self.column_exists?(db : DB::Database | DB::Connection, table : String | Symbol, column : String | Symbol) : Bool
      Introspection.column_exists?(db, table, column)
    end

    def self.index_exists?(db : DB::Database | DB::Connection, table : String | Symbol, columns : String | Symbol | Array(String | Symbol) | Nil = nil, name : String? = nil) : Bool
      Introspection.index_exists?(db, table, columns, name)
    end

    # Keyword form: `Record.index_exists?(:users, column: :email)`.
    def self.index_exists?(table : String | Symbol, *, column : String | Symbol | Array(String | Symbol) | Nil = nil, name : String? = nil, db : DB::Database | DB::Connection = connection) : Bool
      Introspection.index_exists?(db, table, column, name)
    end

    def self.foreign_key_exists?(db : DB::Database | DB::Connection, from_table : String | Symbol, to_table : String | Symbol | Nil = nil, column : String | Symbol | Nil = nil, name : String? = nil) : Bool
      Introspection.foreign_key_exists?(db, from_table, to_table, column, name)
    end

    def self.columns(db : DB::Database | DB::Connection, table : String | Symbol) : Array(Introspection::ColumnInfo)
      Introspection.columns(db, table)
    end

    def self.indexes(db : DB::Database | DB::Connection, table : String | Symbol) : Array(Introspection::IndexInfo)
      Introspection.indexes(db, table)
    end

    def self.foreign_keys(db : DB::Database | DB::Connection, table : String | Symbol) : Array(Introspection::ForeignKeyInfo)
      Introspection.foreign_keys(db, table)
    end

    def self.check_constraints(db : DB::Database | DB::Connection, table : String | Symbol) : Array(Introspection::CheckConstraintInfo)
      Introspection.check_constraints(db, table)
    end
  end
end
