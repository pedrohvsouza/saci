require "db"
require "./record/pool_fix"
require "./record/database_uri"
require "sqlite3"
require "./record/sqlite_fix"
require "json"
require "big"
require "./record/inflector"
require "./record/errors"
require "./record/types"
require "./record/query"
require "./record/base"
require "./record/inverse"
require "./record/load_events"
require "./record/strict_loading"
require "./record/migration"
require "./record/schema"
require "./record/fts"
require "./record/text_search"
require "./record/vector"
require "./record/clean"
require "./record/secure_token"
require "./record/encryption"
require "./record/blind_index"
require "./record/app_connection"
require "./record/sql"
require "./record/copy"
require "./record/materialized_views"
require "./record/partitions"
require "./record/read_only"
require "./record/session_locks"
require "./record/tenant"

class Fiber
  @__saci_tx_stack : Array(Tuple(DB::Database, DB::Connection))? = nil
  @__saci_after_commit_hooks : Array(Tuple(UInt64, Proc(Nil)))? = nil
  @__saci_connected_db : String? = nil

  @[AlwaysInline]
  def __saci_tx_stack : Array(Tuple(DB::Database, DB::Connection))?
    @__saci_tx_stack
  end

  @[AlwaysInline]
  def __saci_tx_stack=(stack : Array(Tuple(DB::Database, DB::Connection))?) : Array(Tuple(DB::Database, DB::Connection))?
    @__saci_tx_stack = stack
  end

  @[AlwaysInline]
  def __saci_after_commit_hooks : Array(Tuple(UInt64, Proc(Nil)))?
    @__saci_after_commit_hooks
  end

  @[AlwaysInline]
  def __saci_after_commit_hooks=(hooks : Array(Tuple(UInt64, Proc(Nil)))?) : Array(Tuple(UInt64, Proc(Nil)))?
    @__saci_after_commit_hooks = hooks
  end

  @[AlwaysInline]
  def __saci_connected_db : String?
    @__saci_connected_db
  end

  @[AlwaysInline]
  def __saci_connected_db=(database : String?) : String?
    @__saci_connected_db = database
  end
end

module Saci
  # ActiveRecord-equivalent ORM (crystal-db: SQLite, PostgreSQL, MySQL).
  #
  # SQLite works out of the box. PostgreSQL/MySQL need their driver shard
  # in YOUR app (the framework never requires drivers itself — see below):
  #
  # ```yaml
  # # shard.yml
  # dependencies:
  #   pg:
  #     github: will/crystal-pg
  #     version: "~> 0.30.0"
  # ```
  #
  # ```
  # require "pg" # or require "mysql"
  # Saci::Record.connect("postgres://localhost/myapp")
  # ```
  #
  # Why app-owned? `DB.open` resolves the driver through a virtual dispatch
  # that links EVERY registered driver's connect path — including pg's
  # `Digest`-based auth, which cannot link on systems with OpenSSL ≥ 3.2
  # (removed `EVP_MD_*` symbols; same reason Saci vendors its GCM binding).
  # Requiring drivers in the framework would break linking for all users
  # on modern systems, including pure-SQLite ones.
  #
  # ```
  # Saci::Record.connection = DB.open("sqlite3://./app.db")
  # #
  # # class ApplicationRecord < Saci::Record::Base
  # end
  #
  # class Post < ApplicationRecord
  #   column id : Int64, primary: true
  #   column title : String
  #   column published : Bool
  #   timestamps
  #
  #   validates :title, presence: true, max_length: 200
  #
  #   belongs_to :user
  # end
  #
  # Post.where(published: true).order(title: :asc).limit(10).to_a
  # ```
  #
  # Adapter notes (SQLite is the reference implementation):
  # * Placeholders are written `?` everywhere; PostgreSQL queries are
  #   rewritten to `$1, $2, …` at execution. MySQL uses `?` natively.
  # * Identifiers are double-quoted on SQLite/PostgreSQL and backticked on
  #   MySQL (`Record.quote`).
  # * `Time`/`Bool` bind natively on PostgreSQL/MySQL; on SQLite they are
  #   stored as RFC3339 text / `0`/`1` (`Record.to_db`).
  # * Exact `Decimal`/`BigDecimal` money columns bind as their canonical
  #   decimal string (never Float64). SQLite stores them in TEXT-affinity
  #   `TEXT_DECIMAL`; PostgreSQL/MySQL use native `NUMERIC`/`DECIMAL`
  #   (`Record.db_type`).
  # * Auto-increment PKs: `AUTOINCREMENT` (SQLite), `BIGSERIAL` (PostgreSQL),
  #   `BIGINT AUTO_INCREMENT` (MySQL). Inserts use `RETURNING` on PostgreSQL
  #   (`last_insert_id` is unsupported by crystal-pg).
  module Record
    # Public exact-decimal type for `column price : Decimal` /
    # `column price : Saci::Record::Decimal`. Backed by Crystal's stdlib
    # `BigDecimal` (arbitrary precision), never by `Float64`.
    alias Decimal = BigDecimal

    # Every value a column, condition or assignment may carry.
    # `Array(String)` covers `:string_array` columns (`column tags :
    # Array(String)`), stored natively as `TEXT[]` on PostgreSQL and as
    # JSON text on SQLite/MySQL. `BigDecimal` covers exact `Decimal`
    # columns (money) after G297 — stored as canonical text on SQLite.
    # Numeric arrays and `Hash(String, String)` follow the same rule
    # (native `INTEGER[]`/`HSTORE` on PostgreSQL, JSON text elsewhere);
    # `UUID` is native on PostgreSQL and canonical text elsewhere. Custom
    # column types are stored in their registered converter's database form.
    alias Value = String | Int16 | Int32 | Int64 | Float32 | Float64 | Bool | Time | Bytes | UUID | Array(String) | Array(Int32) | Array(Int64) | Array(Float64) | Hash(String, String) | BigDecimal | Nil

    # Database adapters, detected from the connection URL scheme
    # (`sqlite3://` → `:sqlite`, `postgres(ql)://` → `:postgres`,
    # `mysql://` → `:mysql`).
    alias Adapter = Symbol

    class RecordNotFound < Exception
    end

    class RecordNotSaved < Exception
    end

    # Raised by `Base#throw_abort` (Rails `throw :abort`) to halt a save or
    # destroy from a `before_*` or `around_*` callback. `save`/`destroy`
    # rescue it and return false; app code never sees it unless it is
    # raised after the database write (from an `after_*` callback).
    class CallbackAbort < Exception
      def initialize
        super("throw_abort was called outside a before_* or around_* callback (the record was already written)")
      end
    end

    # Raised by `destroy!` when `destroy` could not remove the record
    # (new record, already destroyed, or a `before_destroy` abort).
    class RecordNotDestroyed < Exception
    end

    # Raised by `dependent: :restrict_with_exception` when a record still
    # has dependent children at destroy time (Rails-compatible).
    class DeleteRestrictionError < Exception
    end

    class UnknownAttributeError < Exception
    end

    # Raised when a single-table inheritance row names a `type` that is not
    # a loaded subclass of the queried model (Rails `SubclassNotFound`).
    class SubclassNotFound < Exception
    end

    class IrreversibleMigration < Exception
    end

    class RecordInvalid < Exception
      getter record_errors : Errors

      def initialize(@record_errors : Errors)
        super("Validation failed: #{@record_errors.full_messages.join(", ")}")
      end
    end

    # NOTE: connection state lives here (module level), not on `Base`,
    # because Crystal class variables are per-class — a `@@connection`
    # assigned on `Base` would be invisible to subclasses.
    @@connection : DB::Database? = nil

    # Open transactions: (database, connection) pairs stored on the fiber, so
    # concurrent fibers never share one and nested blocks reuse the right
    # database's transaction. Entries push/pop symmetrically — no leaks.

    # Named databases. `"primary"` is the default; `connection=` assigns it.
    # Additional databases (other SQLite files, …) are registered explicitly:
    #
    # ```
    # Saci::Record.establish_connection("analytics", "sqlite3://./db/analytics.db")
    # ```
    @@databases = Atomic(Hash(String, DB::Database)).new({} of String => DB::Database)
    @@databases_mutex = Mutex.new

    # Connection URLs per database name (adapter detection; see
    # `adapter_for_url`).
    @@database_urls = {} of String => String
    @@database_adapters = Atomic(Hash(String, Adapter)).new({} of String => Adapter)
    @@database_urls_mutex = Mutex.new

    # Each pooled connection to `:memory:` opens its own empty database, so
    # in-memory URLs get a single-connection pool unless one is given.
    private def self.sqlite_memory_url(url : String) : String?
      rest = if url.starts_with?("sqlite3::memory:")
               url.byte_slice("sqlite3::memory:".bytesize)
             elsif url.starts_with?("sqlite3://:memory:")
               url.byte_slice("sqlite3://:memory:".bytesize)
             else
               return nil
             end
      return "sqlite3::memory:#{rest}" if rest.includes?("max_pool_size=")
      separator = rest.includes?('?') ? '&' : '?'
      "sqlite3::memory:#{rest}#{separator}max_pool_size=1"
    end

    # Detects the adapter from a connection URL scheme. Raises on unknown
    # schemes (fail fast on typos like `postgress://`). Accepts the SQLite
    # `sqlite3::memory:` shorthand as well as URI forms.
    def self.adapter_for_url(url : String) : Adapter
      case url.split(':', 2).first.downcase
      when "sqlite3"                then :sqlite
      when "postgres", "postgresql" then :postgres
      when "mysql"                  then :mysql
      else                               raise ArgumentError.new("Unknown database adapter in URL #{url.inspect} (expected sqlite3://, postgres:// or mysql://)")
      end
    end

    # Adapter of a named database (`:sqlite` when nothing was recorded for it).
    def self.adapter_for_name(name : String) : Adapter
      if adapter = @@database_adapters.get(:acquire)[name]?
        return adapter
      end
      @@database_urls_mutex.synchronize do
        current = @@database_adapters.get(:relaxed)
        if adapter = current[name]?
          return adapter
        end
        adapter = if url = @@database_urls[name]?
                    adapter_for_url(url)
                  else
                    :sqlite
                  end
        updated = current.dup
        updated[name] = adapter
        @@database_adapters.set(updated, :release)
        adapter
      end
    end

    # Adapter behind a live handle. Registered connections use their
    # recorded URL; an unregistered `DB.open(url)` is detected from the URI
    # it was opened with; transaction connections resolve to their owning
    # database (and pooled connections to their context database).
    def self.adapter_of(db : DB::Database | DB::Connection) : Adapter
      if db.is_a?(DB::Database)
        snapshot = @@databases.get(:acquire)
        found_name = if snapshot["primary"]? == db
                       "primary"
                     else
                       snapshot.each_key.find { |name| snapshot[name]? == db }
                     end
        if found_name
          adapter_for_name(found_name)
        else
          adapter_of_handle(db)
        end
      else
        owner = Fiber.current.__saci_tx_stack.try do |stack|
          stack.find { |(_, conn)| conn == db }.try(&.[0])
        end
        if owner
          adapter_of(owner)
        elsif (context = db.context).is_a?(DB::Database)
          adapter_of(context)
        else
          adapter_for_name(current_database_name)
        end
      end
    end

    private def self.adapter_of_handle(db : DB::Database) : Adapter
      if uri = db.saci_uri
        case scheme = uri.scheme.try(&.downcase)
        when "postgres", "postgresql" then return :postgres
        when "mysql"                  then return :mysql
        when "sqlite3", "sqlite"      then return :sqlite
        end
      end
      adapter : Adapter = :sqlite
      unless db.saci_closed?
        db.using_connection do |conn|
          name = conn.class.name
          adapter = :postgres if name.starts_with?("PG::")
          adapter = :mysql if name.starts_with?("MySQL::")
        end
      end
      adapter
    end

    # Writes a quoted identifier straight to *io* (no intermediate strings).
    def self.quote_into(io : IO, name : String | Symbol, adapter : Adapter = :sqlite) : Nil
      q = adapter == :mysql ? '`' : '"'
      s = name.is_a?(String) ? name : name.to_s
      if !s.includes?('.') && !s.includes?(q)
        io << q << s << q
        return
      end
      first = true
      s.split('.').each do |part|
        io << '.' unless first
        first = false
        io << q
        if part.includes?(q)
          part.each_char do |ch|
            io << q if ch == q
            io << ch
          end
        else
          io << part
        end
        io << q
      end
    end

    def self.quoted_identifier_size(name : String, adapter : Adapter = :sqlite) : Int32
      q = adapter == :mysql ? '`' : '"'
      size = name.bytesize + 2
      size += 8 if name.includes?('.') || name.includes?(q)
      size
    end

    # Quotes an identifier for the adapter (`"x"` on SQLite/PostgreSQL,
    # `` `x` `` on MySQL). A dotted name is schema-qualified and each part
    # is quoted on its own: `"staging.sectors"` renders `"staging"."sectors"`.
    def self.quote(name : String | Symbol, adapter : Adapter = :sqlite) : String
      q = adapter == :mysql ? '`' : '"'
      s = name.is_a?(String) ? name : name.to_s
      unless s.includes?('.') || s.includes?(q)
        return adapter == :mysql ? %(`#{s}`) : %("#{s}")
      end
      String.build { |io| quote_into(io, s, adapter) }
    end

    # `"staging.sectors"` → `{"staging", "sectors"}`; an unqualified name
    # has a nil schema.
    def self.split_qualified(name : String | Symbol) : Tuple(String?, String)
      s = name.to_s
      if idx = s.rindex('.')
        {s[0...idx], s[(idx + 1)..]}
      else
        {nil, s}
      end
    end

    # Table name usable inside generated identifiers (index, constraint
    # and rebuild names): `"staging.sectors"` → `"staging_sectors"`.
    def self.identifier_slug(name : String | Symbol) : String
      name.to_s.gsub('.', '_')
    end

    # Rewrites `?` placeholders to `$1, $2, …` for PostgreSQL; all other
    # adapters use `?` natively. Only applies to SQL text — bound values
    # are never touched. `?` inside single-quoted literals is left alone.
    def self.apply_placeholders(sql : String, adapter : Adapter) : String
      return sql unless adapter == :postgres
      return sql unless sql.includes?('?')
      String.build(sql.bytesize + 8) do |io|
        bytes = sql.to_slice
        i = 0
        n = 0
        in_string = false
        while i < bytes.size
          b = bytes[i]
          if in_string
            io.write_byte(b)
            if b == 39_u8
              if i + 1 < bytes.size && bytes[i + 1] == 39_u8
                io.write_byte(39_u8)
                i += 1
              else
                in_string = false
              end
            end
          elsif b == 39_u8
            in_string = true
            io.write_byte(b)
          elsif b == 63_u8
            n += 1
            io.write_byte('$'.ord.to_u8)
            digits = uninitialized StaticArray(UInt8, 10)
            d = 10
            v = n
            loop do
              d -= 1
              digits[d] = ('0'.ord + (v % 10)).to_u8
              v //= 10
              break if v <= 0
            end
            while d < 10
              io.write_byte(digits[d])
              d += 1
            end
          else
            io.write_byte(b)
          end
          i += 1
        end
      end
    end

    # `SET search_path TO ...` on every connection of a PostgreSQL pool
    # (current and future ones). `path` is a list of schema names or a
    # comma-separated string (`"staging, public"`). A `search_path` URL
    # parameter (`postgres://…/app?search_path=staging,public`) applies
    # this automatically.
    def self.apply_search_path(db : DB::Database, path : String | Array(String)) : Nil
      sql = search_path_sql(path)
      db.setup_connection { |conn| conn.exec(sql) }
    end

    def self.search_path_sql(path : String | Array(String)) : String
      parts = (path.is_a?(Array) ? path : path.split(',')).map(&.strip).reject(&.empty?)
      raise ArgumentError.new("search_path: give at least one schema") if parts.empty?
      "SET search_path TO #{parts.map { |p| quote(p, :postgres) }.join(", ")}"
    end

    # Execution choke points: every query flows through these so
    # placeholders (and only placeholders) adapt per database.
    def self.exec_compat(db : DB::Database | DB::Connection, sql : String, args : Array(Value) = [] of Value) : DB::ExecResult
      db.exec(apply_placeholders(sql, adapter_of(db)), args: args)
    end

    def self.query_compat(db : DB::Database | DB::Connection, sql : String, args : Array(Value) = [] of Value, & : DB::ResultSet ->) : Nil
      db.query(apply_placeholders(sql, adapter_of(db)), args: args) { |rs| yield rs }
    end

    # Runs one or more SQL statements without bind values. PostgreSQL uses
    # the simple query protocol, so multi-statement scripts, `DO` blocks
    # and function bodies run as-is; SQLite runs the script through
    # `sqlite3_exec` and MySQL executes each statement after splitting.
    #
    # ```
    # Saci::Record.exec_script(db, <<-SQL)
    # CREATE TABLE events (id BIGSERIAL PRIMARY KEY);
    # CREATE INDEX events_id_idx ON events (id);
    # SQL
    # ```
    def self.exec_script(db : DB::Database | DB::Connection, sql : String) : Nil
      if db.is_a?(DB::Connection)
        exec_script_on(db, sql)
      elsif tx = tx_for_database(db)
        exec_script_on(tx, sql)
      else
        db.using_connection { |conn| exec_script_on(conn, sql) }
      end
    end

    # Runs a SQL script on the current connection.
    def self.exec_script(sql : String, *, db : DB::Database | DB::Connection = connection) : Nil
      exec_script(db, sql)
    end

    private def self.exec_script_on(conn : DB::Connection, sql : String) : Nil
      case adapter_of(conn)
      when :postgres
        {% if @top_level.has_constant?("PG") %}
          pg = conn.as?(PG::Connection) || raise ArgumentError.new("exec_script needs a PostgreSQL connection (got #{conn.class})")
          pg.exec_all(sql)
        {% else %}
          raise NotImplementedError.new("exec_script on PostgreSQL needs the pg driver: add `require \"pg\"` to your app")
        {% end %}
      when :sqlite
        sq = conn.as?(SQLite3::Connection) || raise ArgumentError.new("exec_script needs a SQLite connection (got #{conn.class})")
        unless LibSQLite3.exec(sq.to_unsafe, sql, nil, nil, nil) == 0
          raise SQLite3::Exception.new(sq)
        end
      when :mysql
        split_sql_statements(sql).each do |statement|
          next if statement.strip.empty?
          conn.exec(statement)
        end
      end
    end

    # Splits a SQL script on top-level semicolons without touching quoted
    # strings, identifiers or comments (used where the driver has no
    # multi-statement protocol).
    private def self.split_sql_statements(sql : String) : Array(String)
      statements = [] of String
      current = String::Builder.new
      i = 0
      size = sql.bytesize
      bytes = sql.to_slice
      while i < size
        b = bytes[i]
        case b
        when 39_u8, 34_u8, 96_u8 # ' " `
          quote = b
          current.write_byte(b)
          i += 1
          while i < size
            c = bytes[i]
            current.write_byte(c)
            if c == 92_u8 && quote != 96_u8 && i + 1 < size # backslash escape
              i += 1
              current.write_byte(bytes[i])
            elsif c == quote
              if i + 1 < size && bytes[i + 1] == quote
                i += 1
                current.write_byte(bytes[i])
              else
                i += 1
                break
              end
            end
            i += 1
          end
          next
        when 45_u8 # -- line comment
          if i + 1 < size && bytes[i + 1] == 45_u8
            while i < size && bytes[i] != 10_u8
              current.write_byte(bytes[i])
              i += 1
            end
            next
          end
        when 47_u8 # /* block comment */
          if i + 1 < size && bytes[i + 1] == 42_u8
            current.write_byte(b)
            current.write_byte(bytes[i + 1])
            i += 2
            while i < size
              current.write_byte(bytes[i])
              if bytes[i] == 42_u8 && i + 1 < size && bytes[i + 1] == 47_u8
                current.write_byte(bytes[i + 1])
                i += 2
                break
              end
              i += 1
            end
            next
          end
        when 59_u8 # ;
          statements << current.to_s
          current = String::Builder.new
          i += 1
          next
        end
        current.write_byte(b)
        i += 1
      end
      statements << current.to_s
      statements
    end

    def self.scalar_compat(db : DB::Database | DB::Connection, sql : String, args : Array(Value) = [] of Value)
      db.scalar(apply_placeholders(sql, adapter_of(db)), args: args)
    end

    # Fiber-local default-database override (`connected_to`).

    # `search_path:` (PostgreSQL only) sets the schema search path of
    # every pooled connection, like a `?search_path=staging,public` URL
    # parameter: `establish_connection("etl", url, search_path: ["staging", "public"])`.
    def self.establish_connection(name : String, url : String, search_path : String | Array(String) | Nil = nil) : DB::Database
      adapter = adapter_for_url(url) # fail fast on unknown schemes
      if search_path && adapter != :postgres
        raise ArgumentError.new("search_path: is only supported on PostgreSQL (adapter: #{adapter})")
      end
      db = DB.open(sqlite_memory_url(url) || url)
      apply_sqlite_tuning(db, url) if adapter == :sqlite
      apply_search_path(db, search_path) if search_path
      cancel_pending_app_connection if name == "primary"
      @@databases_mutex.synchronize do
        updated = @@databases.get(:relaxed).dup
        updated[name] = db
        @@databases.set(updated, :release)
      end
      @@database_urls_mutex.synchronize do
        @@database_urls[name] = url
        updated = @@database_adapters.get(:relaxed).dup
        updated[name] = adapter
        @@database_adapters.set(updated, :release)
      end
      db
    end

    def self.database(name : String) : DB::Database
      open_pending_app_connection
      snapshot = @@databases.get(:acquire)
      snapshot[name]? || raise "Unknown database #{name.inspect} (known: #{snapshot.keys.inspect}). Register it with Saci::Record.establish_connection."
    end

    def self.configuration_names : Array(String)
      open_pending_app_connection
      @@databases.get(:acquire).keys
    end

    # Unregisters a named database and closes it. The default `"primary"`
    # connection is left alone (use `connection=` to replace it).
    def self.remove_connection(name : String) : Nil
      return if name == "primary"
      db = @@databases_mutex.synchronize do
        current = @@databases.get(:relaxed)
        if removed = current[name]?
          updated = current.dup
          updated.delete(name)
          @@databases.set(updated, :release)
          removed
        end
      end
      @@database_urls_mutex.synchronize do
        @@database_urls.delete(name)
        current = @@database_adapters.get(:relaxed)
        if current.has_key?(name)
          updated = current.dup
          updated.delete(name)
          @@database_adapters.set(updated, :release)
        end
      end
      begin
        db.try(&.close)
      rescue
        # Already closed — harmless.
      end
    end

    def self.connection=(db : DB::Database) : Nil
      raise ArgumentError.new("Saci::Record.connection= got a closed database; open a new one with DB.open") if db.saci_closed?
      cancel_pending_app_connection
      adapter = adapter_of_handle(db)
      @@connection = db
      @@databases_mutex.synchronize do
        updated = @@databases.get(:relaxed).dup
        updated["primary"] = db
        @@databases.set(updated, :release)
      end
      @@database_urls_mutex.synchronize do
        updated = @@database_adapters.get(:relaxed).dup
        updated["primary"] = adapter
        @@database_adapters.set(updated, :release)
      end
      if adapter == :sqlite
        apply_sqlite_tuning(db, @@database_urls_mutex.synchronize { @@database_urls["primary"]? })
      end
    end

    # Re-points the primary database without running connection tuning.
    # Used by test helpers that restore their own database while another
    # connection/transaction may be active (tuning would deadlock on the
    # pool mutex in that situation).
    def self.assign_primary(db : DB::Database) : Nil
      cancel_pending_app_connection
      adapter = adapter_of_handle(db)
      @@connection = db
      @@databases_mutex.synchronize do
        updated = @@databases.get(:relaxed).dup
        updated["primary"] = db
        @@databases.set(updated, :release)
      end
      @@database_urls_mutex.synchronize do
        updated = @@database_adapters.get(:relaxed).dup
        updated["primary"] = adapter
        @@database_adapters.set(updated, :release)
      end
    end

    # Opens a URL and assigns it as the primary database.
    def self.connect(url : String, search_path : String | Array(String) | Nil = nil) : DB::Database
      db = establish_connection("primary", url, search_path)
      @@connection = db
      db
    end

    def self.connection : DB::Database | DB::Connection
      name = current_database_name
      db = begin
        database(name)
      rescue ex
        raise ex if name != "primary"
        raise "Saci::Record.connection is not set. Assign a DB::Database first, e.g. Saci::Record.connection = DB.open(\"sqlite3://./app.db\")"
      end
      tx_for_database(db) || db
    end

    # Runs the block with another database as the default (models with an
    # explicit `connects_to` keep theirs). Nestable.
    def self.connected_to(database : String, & : -> T) : T forall T
      self.database(database) # fail fast on typos
      fiber = Fiber.current
      prev = fiber.__saci_connected_db
      fiber.__saci_connected_db = database
      begin
        yield
      ensure
        fiber.__saci_connected_db = prev
      end
    end

    def self.current_database_name : String
      Fiber.current.__saci_connected_db || "primary"
    end

    # Connection for a named database, joining its open transaction when
    # nested (used by `connects_to` models).
    def self.connection_for(name : String) : DB::Database | DB::Connection
      db = database(name)
      tx_for_database(db) || db
    end

    # Enforce foreign keys on Saci-managed SQLite connections (SQLite
    # leaves `PRAGMA foreign_keys` off by default, silently ignoring
    # `foreign_key: true`). Set to false before connecting to opt out; an
    # explicit `?foreign_keys=` URL param always wins, whether the URL went
    # through `connect`/`establish_connection` or `DB.open` before
    # `connection=` (the database's own URI is recorded when it is opened).
    class_property sqlite_foreign_keys : Bool = true

    # Enables the per-model SQL text cache. Disable for differential tests or
    # debugging (queries then render SQL on every call).
    class_property sql_cache_enabled : Bool = true

    private def self.apply_sqlite_tuning(db : DB::Database, url : String?) : Nil
      # SQLite tuning for web workloads, applied to every pooled connection
      # (existing and future): WAL lets readers proceed during writes,
      # busy_timeout makes concurrent writers wait instead of failing.
      # The database's own URI wins over a URL recorded for its name (a
      # stale one from an earlier `connect`, when `connection=` replaces it).
      uri = db.saci_uri || url.try { |u| URI.parse(u) }
      explicit_fks = uri.try(&.query_params.has_key?("foreign_keys")) || false
      enforce_fks = sqlite_foreign_keys && !explicit_fks
      db.setup_connection do |conn|
        conn.exec("PRAGMA journal_mode=WAL")
        conn.exec("PRAGMA busy_timeout=5000")
        conn.exec("PRAGMA foreign_keys=ON") if enforce_fks
      end
    end

    # Block runs inside a transaction (reuses the current one for the same
    # database if nested in the same fiber). Raise to roll back
    # (`DB::Rollback` rolls back silently and returns nil, like
    # ActiveRecord::Rollback). No atomicity across databases.
    # `after_commit` model callbacks registered inside the block are
    # deferred: they run after the outermost commit and are discarded on
    # rollback.
    def self.transaction(&block : DB::Connection -> T) : T? forall T
      transaction_on(connection, &block)
    end

    # `checkout` pins the transaction to a connection already checked out
    # of `db` (for per-connection setup that must run outside a
    # transaction, like SQLite `PRAGMA foreign_keys`).
    def self.transaction_on(db : DB::Database | DB::Connection, checkout : DB::Connection? = nil, &block : DB::Connection -> T) : T? forall T
      if db.is_a?(DB::Connection)
        block.call(db)
      elsif current = tx_for_database(db)
        block.call(current)
      else
        committed = false
        result : T? = nil
        begin
          result = (checkout || db).transaction do |t|
            tx_push(db, t.connection)
            begin
              r = block.call(t.connection)
              committed = true
              r
            ensure
              tx_pop
            end
          end
        rescue ex : Exception
          discard_after_commit(db)
          raise ex
        end
        if committed
          run_after_commit(db)
        else
          discard_after_commit(db)
        end
        result
      end
    end

    # Connection of this fiber's open transaction on `db` (`nil` when none).
    def self.tx_for_database(db : DB::Database?) : DB::Connection?
      if stack = Fiber.current.__saci_tx_stack
        found = nil
        stack.reverse_each do |entry_db, conn|
          if db.nil? || entry_db == db
            found = conn
            break
          end
        end
        found
      end
    end

    private def self.tx_push(db : DB::Database, conn : DB::Connection) : Nil
      fiber = Fiber.current
      stack = fiber.__saci_tx_stack
      unless stack
        stack = [] of Tuple(DB::Database, DB::Connection)
        fiber.__saci_tx_stack = stack
      end
      stack << {db, conn}
    end

    private def self.tx_pop : Nil
      fiber = Fiber.current
      if stack = fiber.__saci_tx_stack
        stack.pop if stack.any?
        fiber.__saci_tx_stack = nil if stack.empty?
      end
    end

    # Owning database behind a transaction connection (`nil` when the
    # connection is not part of this fiber's transaction stack).
    def self.tx_database_for(conn : DB::Connection) : DB::Database?
      Fiber.current.__saci_tx_stack.try do |stack|
        stack.find { |(_, c)| c == conn }.try(&.[0])
      end
    end

    # Deferred `after_commit` hooks for this fiber. Each entry records the
    # database it belongs to so per-database commits/rollbacks only affect
    # their own hooks.
    # Registers a hook to run when the current outermost transaction on
    # `db` commits (call only while inside that transaction).
    def self.defer_after_commit(db : DB::Database, &block : -> Nil) : Nil
      fiber = Fiber.current
      hooks = fiber.__saci_after_commit_hooks
      unless hooks
        hooks = [] of Tuple(UInt64, Proc(Nil))
        fiber.__saci_after_commit_hooks = hooks
      end
      hooks << {db.object_id, block}
    end

    private def self.take_after_commit(db : DB::Database) : Array(Proc(Nil))
      fiber = Fiber.current
      if arr = fiber.__saci_after_commit_hooks
        mine = arr.select { |(id, _)| id == db.object_id }.map(&.[1])
        rest = arr.reject { |(id, _)| id == db.object_id }
        if rest.empty?
          fiber.__saci_after_commit_hooks = nil
        else
          fiber.__saci_after_commit_hooks = rest
        end
        mine
      else
        [] of Proc(Nil)
      end
    end

    # Runs hooks deferred on `db` (outermost commit path).
    def self.run_after_commit(db : DB::Database) : Nil
      take_after_commit(db).each(&.call)
    end

    # Discards hooks deferred on `db` (rollback path).
    def self.discard_after_commit(db : DB::Database) : Nil
      take_after_commit(db)
    end

    def self.to_i64(v : Value) : Int64?
      case v
      when Nil    then nil
      when Number then v.to_i64
      when String then v.to_i64?
      when Bool   then v ? 1_i64 : 0_i64
      when Time   then v.to_unix
      else             nil
      end
    end

    def self.to_i32(v : Value) : Int32?
      case v
      when Nil    then nil
      when Number then v.to_i32
      when String then v.to_i32?
      when Bool   then v ? 1 : 0
      when Time   then v.to_unix.to_i32
      else             nil
      end
    end

    def self.to_f64(v : Value) : Float64?
      case v
      when Nil    then nil
      when Number then v.to_f64
      when String then v.to_f64?
      when Bool   then v ? 1.0 : 0.0
      else             nil
      end
    end

    # Coerces input into the exact `BigDecimal` type used by `Decimal`
    # columns. Accepts strings, all numeric types (including Float64/Int
    # inputs, converted through their decimal text) and nil.
    def self.to_decimal(v : Object) : BigDecimal?
      case v
      when Nil        then nil
      when BigDecimal then v
      when Number
        begin
          BigDecimal.new(v.to_s)
        rescue InvalidBigDecimalException
          nil
        end
      when String
        begin
          BigDecimal.new(v.strip)
        rescue InvalidBigDecimalException
          nil
        end
      when Bool then v ? BigDecimal.new(1) : BigDecimal.new(0)
      else           nil
      end
    end

    # Parses a decimal stored as text (SQLite `TEXT_DECIMAL`) or a driver's
    # numeric representation (`PG::Numeric#to_s` is exact).
    def self.parse_decimal?(s : String) : BigDecimal?
      return nil if s.strip.empty?
      BigDecimal.new(s.strip)
    rescue InvalidBigDecimalException
      nil
    end

    def self.to_bool(v : Value) : Bool?
      case v
      when Nil    then nil
      when Bool   then v
      when Number then v != 0
      when String
        !{"false", "f", "no", "n", "0", ""}.includes?(v.strip.downcase)
      when Time then true
      else           nil
      end
    end

    # Converts user input into a DB-safe bind value. SQLite stores `Bool`
    # as `0`/`1` and `Time` as RFC3339 text; PostgreSQL/MySQL bind both
    # natively through their drivers. `Array(String)` (for `:string_array`
    # columns) binds natively on PostgreSQL (`TEXT[]`) and is JSON-encoded
    # to text elsewhere.
    #
    # `Decimal`/`BigDecimal` (exact money) binds as its canonical decimal
    # string on every adapter. SQLite stores it in a `TEXT_DECIMAL` column
    # (TEXT affinity preserves every digit; NUMERIC affinity would coerce
    # through REAL); PostgreSQL/MySQL parse the string into their native
    # NUMERIC/DECIMAL type without a Float64 round-trip.
    #
    # `UUID` binds natively on PostgreSQL and as its canonical lowercase
    # text elsewhere. Numeric arrays bind as PG arrays on PostgreSQL and
    # JSON text elsewhere; `Hash(String, String)` binds as an `hstore`
    # literal on PostgreSQL and JSON text elsewhere. Values of a type
    # added with `register_type` go through that type's `to_db`.
    def self.to_db(v : Object, adapter : Adapter = :sqlite) : Value
      case v
      when Nil                                           then nil
      when Bool                                          then adapter == :sqlite ? (v ? 1_i64 : 0_i64) : v
      when Time                                          then adapter == :sqlite ? v.to_rfc3339 : v
      when BigDecimal                                    then v.to_s
      when String, Int32, Int64, Float32, Float64, Bytes then v
      when Int16                                         then adapter == :postgres ? v : v.to_i32
      when UUID                                          then adapter == :postgres ? v : v.to_s
      when Array(String), Array(Int32), Array(Int64), Array(Float64)
        adapter == :postgres ? v : v.to_json
      when Hash(String, String) then adapter == :postgres ? hstore_literal(v) : v.to_json
      else
        if custom = custom_type_for(v)
          return custom.to_db_value(v, adapter).as(Value)
        end
        raise ArgumentError.new("Unsupported query value: #{v.inspect} (#{v.class})")
      end
    end

    # Rails-like blank? for validation gating (`allow_blank`): nil, false
    # and empty/whitespace strings (or empty arrays/blobs) are blank.
    def self.blank?(v : Value) : Bool
      case v
      when Nil    then true
      when Bool   then !v
      when String then v.strip.empty?
      when Bytes  then v.empty?
      when Array  then v.empty?
      when Hash   then v.empty?
      else             false
      end
    end

    # Parses a JSON-encoded string array (the SQLite/MySQL storage for
    # `:string_array` columns). Blank input → nil; corrupt input → nil.
    def self.parse_string_array?(s : String) : Array(String)?
      return nil if s.strip.empty?
      JSON.parse(s).as_a.map(&.as_s)
    rescue
      nil
    end

    # Coerces a column value into `Array(String)?` (the model mapping for
    # `column tags : Array(String)`). Native PG arrays pass through;
    # JSON text (SQLite/MySQL storage) is decoded.
    def self.to_string_array(v : Value) : Array(String)?
      case v
      when Nil           then nil
      when Array(String) then v
      when Array         then v.map(&.to_s)
      when String        then parse_string_array?(v)
      when Bytes         then parse_string_array?(String.new(v))
      else                    nil
      end
    end

    def self.parse_time(s : String?) : Time?
      return nil if s.nil? || s.empty?
      str = s.as(String)
      begin
        Time.parse_rfc3339(str)
      rescue Time::Format::Error
        begin
          Time.parse(str, "%Y-%m-%d", Time::Location::UTC)
        rescue Time::Format::Error
          nil
        end
      end
    end

    # Renders a column DEFAULT clause value (nil = no default).
    # `Array(String)` defaults (for `:string_array` columns) are stored as
    # a quoted JSON string.
    def self.column_default_sql(default : Value, adapter : Adapter = :sqlite) : String?
      case default
      when Nil           then nil
      when Bool          then adapter == :postgres ? (default ? "TRUE" : "FALSE") : (default ? "1" : "0")
      when BigDecimal    then "'#{default.to_s.gsub("'", "''")}'"
      when Number        then default.to_s
      when String        then "'#{default.gsub("'", "''")}'"
      when Time          then "'#{default.to_rfc3339}'"
      when Array(String) then "'#{default.to_json.gsub("'", "''")}'"
      when UUID          then "'#{default}'"
      when Array(Int32), Array(Int64), Array(Float64)
        adapter == :postgres ? "'{#{default.join(",")}}'" : "'#{default.to_json}'"
      when Hash(String, String)
        literal = adapter == :postgres ? hstore_literal(default) : default.to_json
        "'#{literal.gsub("'", "''")}'"
      else nil
      end
    end

    # Logical column types (migration DSL) per adapter.
    #
    # `enum_values`/`enum_type` serve `:enum` columns (PostgreSQL needs the
    # standalone type name; MySQL renders `ENUM(...)` inline; SQLite stores
    # `TEXT`). `precision`/`scale` serve `:decimal` (exact money, default
    # `NUMERIC(38,18)` / `DECIMAL(38,18)`; SQLite uses the TEXT-affinity
    # `TEXT_DECIMAL` so values are never coerced through REAL) and
    # `precision` (0..6) alone serves `:datetime` (`TIMESTAMP(p)` on
    # PostgreSQL, `DATETIME(fsp)` on MySQL, ignored on SQLite).
    def self.db_type(logical : Symbol, adapter : Adapter, enum_values : Array(String)? = nil, enum_type : String? = nil, precision : Int32? = nil, scale : Int32? = nil) : String
      case logical
      when :string   then "VARCHAR(255)"
      when :text     then "TEXT"
      when :integer  then "INTEGER"
      when :bigint   then adapter == :sqlite ? "INTEGER" : "BIGINT"
      when :smallint then adapter == :sqlite ? "INTEGER" : "SMALLINT"
      when :float    then adapter == :sqlite ? "REAL" : (adapter == :postgres ? "DOUBLE PRECISION" : "DOUBLE")
      when :real     then adapter == :mysql ? "FLOAT" : "REAL"
      when :decimal
        # SQLite's NUMERIC/REAL affinity would round exact decimals through
        # a binary float. `TEXT_DECIMAL` has TEXT affinity, so the canonical
        # decimal string survives byte-for-byte (see `Record.to_db`).
        if adapter == :sqlite
          "TEXT_DECIMAL"
        else
          p = precision || 38
          s = precision ? (scale || 0) : (scale || 18)
          if p <= 0 || s < 0 || s > p
            raise ArgumentError.new("decimal precision/scale out of range (got precision: #{p}, scale: #{s})")
          end
          adapter == :postgres ? "NUMERIC(#{p},#{s})" : "DECIMAL(#{p},#{s})"
        end
      when :date then adapter == :sqlite ? "TEXT" : "DATE"
        # crystal-mysql cannot decode the native JSON column type
        # (MYSQL_TYPE_JSON), so JSON is stored as TEXT on MySQL (the JSON
        # content itself is unchanged — String-backed round-trip).
      when :json    then adapter == :postgres ? "JSONB" : "TEXT"
      when :boolean then adapter == :sqlite ? "INTEGER" : "BOOLEAN"
      when :datetime
        if p = precision
          unless 0 <= p <= 6
            raise ArgumentError.new("datetime precision #{p} is out of range (expected 0..6)")
          end
          case adapter
          when :postgres then "TIMESTAMP(#{p})"
          when :mysql    then "DATETIME(#{p})"
          else                "TEXT"
          end
        else
          adapter == :sqlite ? "TEXT" : (adapter == :postgres ? "TIMESTAMP" : "DATETIME")
        end
      when :enum
        vals = enum_values
        if vals.nil? || vals.empty?
          raise ArgumentError.new("enum column requires values: [...] (got #{enum_values.inspect})")
        end
        case adapter
        when :postgres
          if enum_type.nil? || enum_type.empty?
            raise ArgumentError.new("enum column on PostgreSQL requires a type name (declare it via t.enum inside create_table or add_column with a table)")
          end
          quote(enum_type, adapter)
        when :mysql
          "ENUM(#{vals.map { |v| "'#{v.gsub("'", "''")}'" }.join(",")})"
        else
          "TEXT"
        end
        # PostgreSQL stores string arrays natively (`TEXT[]`, bound as a PG
        # array); elsewhere they are JSON-encoded text (like `:json`).
      when :string_array  then adapter == :postgres ? "TEXT[]" : "TEXT"
      when :integer_array then adapter == :postgres ? "INTEGER[]" : "TEXT"
      when :bigint_array  then adapter == :postgres ? "BIGINT[]" : "TEXT"
      when :float_array   then adapter == :postgres ? "DOUBLE PRECISION[]" : "TEXT"
      when :serial        then adapter == :postgres ? "BIGSERIAL" : (adapter == :mysql ? "BIGINT" : "INTEGER")
      else
        if type = registered_migration_type?(logical)
          type.db_type(adapter)
        else
          raise ArgumentError.new("Unknown column type #{logical}")
        end
      end
    end

    # Atomically adjusts an integer counter column (`counter_cache`).
    def self.update_counter(db : DB::Database | DB::Connection, table : String, pk : String, id : Value, column : String, delta : Int64) : Nil
      return if id.nil?
      ad = adapter_of(db)
      exec_compat(db,
        "UPDATE #{quote(table, ad)} SET #{quote(column, ad)} = COALESCE(#{quote(column, ad)}, 0) + (#{delta}) WHERE #{quote(pk, ad)} = ?",
        [to_db(id, ad)] of Value)
    end

    # Bumps timestamp columns directly (`belongs_to touch:`).
    def self.touch_row(db : DB::Database | DB::Connection, table : String, pk : String, id : Value, columns : Array(String)) : Nil
      return if id.nil? || columns.empty?
      ad = adapter_of(db)
      now = to_db(Time.utc, ad)
      sets = columns.map { |c| "#{quote(c, ad)} = ?" }.join(", ")
      vals = columns.map { now } + [to_db(id, ad)] of Value
      exec_compat(db, "UPDATE #{quote(table, ad)} SET #{sets} WHERE #{quote(pk, ad)} = ?", vals)
    end

    # -- single-table inheritance registry ---------------------------------
    # Every concrete STI model registers its class name, the names of its
    # ancestors, a factory and its columns from `Base.inherited`. Queries
    # use it to list a model's subclasses (`WHERE type IN (...)`) and to
    # instantiate each row as the class its `type` column names.
    struct StiClass
      getter name : String
      getter ancestors : Array(String)
      getter factory : Proc(Base)
      getter columns : Proc(Array(Tuple(String, String)))

      def initialize(@name : String, @ancestors : Array(String), @factory : Proc(Base),
                     @columns : Proc(Array(Tuple(String, String))))
      end
    end

    @@sti_classes = {} of String => StiClass
    @@sti_mutex = Mutex.new

    def self.register_sti_class(name : String, ancestors : Array(String), factory : Proc(Base),
                                columns : Proc(Array(Tuple(String, String)))) : Nil
      @@sti_mutex.synchronize { @@sti_classes[name] = StiClass.new(name, ancestors, factory, columns) }
    end

    def self.sti_class(name : String) : StiClass?
      @@sti_mutex.synchronize { @@sti_classes[name]? }
    end

    # `name` followed by every registered subclass of it, in load order.
    def self.sti_names(name : String) : Array(String)
      @@sti_mutex.synchronize do
        names = [name]
        @@sti_classes.each_value { |c| names << c.name if c.ancestors.includes?(name) }
        names
      end
    end

    # -- polymorphic registry ---------------------------------------------
    # `belongs_to ... polymorphic: true` stores `<name>_type` (class name)
    # + `<name>_id` and resolves through these batch fetchers. Every model
    # auto-registers itself via `Base.inherited` (full name + demodulized
    # short name), so `has_many ... as: :notifiable` targets resolve
    # without extra wiring. Custom type strings can be registered manually:
    #
    # ```
    # Saci::Record.register_polymorphic("Comment") { |ids| Comment.where(...).to_a.map(&.as(Base)) }
    # ```
    # Auto-registered model classes are stored as class objects and turned
    # into a fetcher only when polymorphic resolution asks for them.
    struct PolymorphicModelEntry
      getter klass : Base.class

      def initialize(@klass : Base.class)
      end
    end

    alias PolymorphicEntry = Proc(Array(Value), Array(Base)) | PolymorphicModelEntry

    @@poly_fetchers = {} of String => PolymorphicEntry
    @@poly_mutex = Mutex.new

    def self.register_polymorphic(name : String, &fetcher : Array(Value) -> Array(Base)) : Nil
      @@poly_mutex.synchronize do
        @@poly_fetchers[name] = fetcher
        short = name.split("::").last
        @@poly_fetchers[short] = fetcher unless @@poly_fetchers.has_key?(short)
      end
    end

    def self.register_polymorphic_model(name : String, klass : Base.class) : Nil
      @@poly_mutex.synchronize do
        entry = PolymorphicModelEntry.new(klass)
        @@poly_fetchers[name] = entry
        short = name.split("::").last
        @@poly_fetchers[short] = entry unless @@poly_fetchers.has_key?(short)
      end
    end

    private def self.fetch_polymorphic(klass : Base.class, ids : Array(Value)) : Array(Base)
      return [] of Base if ids.empty?
      ad = adapter_of(klass.connection)
      ph = Array(String).new(ids.size, "?").join(", ")
      klass.where(quote(klass.primary_key_name, ad) + " IN (" + ph + ")", ids).to_a
    end

    private def self.fetcher_for(entry : Proc(Array(Value), Array(Base))) : Proc(Array(Value), Array(Base))
      entry
    end

    private def self.fetcher_for(entry : PolymorphicModelEntry) : Proc(Array(Value), Array(Base))
      klass = entry.klass
      ->(ids : Array(Value)) : Array(Base) { fetch_polymorphic(klass, ids) }
    end

    def self.polymorphic_fetcher(type : String) : Proc(Array(Value), Array(Base))?
      entry = @@poly_mutex.synchronize { @@poly_fetchers[type]? || @@poly_fetchers[type.split("::").last]? }
      entry ? fetcher_for(entry) : nil
    end

    # Single-record polymorphic load (nil id/type → nil; unknown type or
    # missing row raises `RecordNotFound`, like a dangling `belongs_to`).
    def self.resolve_polymorphic(type : String | Value, id : Value) : Base?
      return nil if type.nil? || id.nil?
      t = type.to_s
      fetcher = polymorphic_fetcher(t) || raise RecordNotFound.new("Unknown polymorphic type '#{t}'")
      found = fetcher.call([id] of Value)
      found.first? || raise RecordNotFound.new("Couldn't find polymorphic #{t} with id=#{id}")
    end

    # Batch polymorphic load (`WHERE id IN (...)`, one query per type).
    # Returns `{id_value => record}` for cache assignment.
    def self.resolve_polymorphic_many(type : String, ids : Array(Value)) : Hash(Value, Base)
      h = {} of Value => Base
      return h if ids.empty?
      fetcher = polymorphic_fetcher(type) || raise ArgumentError.new("Unknown polymorphic type '#{type}' for includes")
      uniq_ids = ids.uniq
      return h if uniq_ids.empty?
      fetcher.call(uniq_ids).each do |rec|
        pk = rec.class.__saci_primary_key
        h[rec.__saci_get_attr(pk)] = rec
      end
      h
    end

    # Reads one result column of unknown type (raw `select` expressions,
    # aggregates, group keys) into a `Value`. Exact decimals (`PG::Numeric`
    # on PostgreSQL, `BigDecimal` elsewhere) become `BigDecimal` without a
    # Float64 round-trip so money aggregates keep every digit. Anything the
    # drivers return outside `Value` (and not a numeric) degrades to its
    # string form. crystal-pg decodes `json`/`jsonb` as `JSON::PullParser`
    # — consume it to its raw source text (not `to_s`, which is the
    # parser's inspect).
    def self.read_generic(rs : DB::ResultSet) : Value
      case v = rs.read
      when Value
        v
      when JSON::PullParser
        v.read_raw
      else
        {% if @top_level.has_constant?("PG") %}
          if v.is_a?(PG::Numeric)
            return parse_decimal?(v.to_s) || v.to_s
          end
        {% end %}
        v.to_s
      end
    end

    # Reads one column from a result set given the declared column type.
    # Native drivers return native values (real booleans/timestamps/ints);
    # SQLite returns the text/int encodings `to_db` produced.
    #
    # String-backed columns (`String`, `JSON`) on PostgreSQL are read
    # untyped: `json`/`jsonb` arrive as `JSON::PullParser` (which
    # `read(String?)` rejects), so convert here instead.
    def self.read_typed(rs : DB::ResultSet, col_type : String, adapter : Adapter = :sqlite) : Value
      case col_type
      when "Bool"
        adapter == :sqlite ? rs.read(Int64?).try { |v| v != 0 } : rs.read(Bool?)
      when "Time"
        adapter == :sqlite ? parse_time(rs.read(String?)) : rs.read(Time?)
      when "Int64" then rs.read(Int64?)
      when "Int32"
        adapter == :sqlite ? rs.read(Int64?) : rs.read(Int32?)
      when "Float64" then rs.read(Float64?)
        # Exact decimal. SQLite stores canonical text (`TEXT_DECIMAL`);
        # crystal-pg decodes NUMERIC as `PG::Numeric`, whose `#to_s` is exact
        # (no Float64 round-trip); crystal-mysql decodes DECIMAL as Float64
        # (driver limitation — see the G297 notes), so convert through text.
      when "Decimal"
        case v = rs.read
        when Nil        then nil
        when BigDecimal then v
        when String     then parse_decimal?(v)
        when Bytes      then parse_decimal?(String.new(v))
        when Number     then to_decimal(v)
        else                 parse_decimal?(v.to_s)
        end
      when "String"
        if adapter == :postgres
          case v = rs.read
          when Nil              then nil
          when String           then v
          when Bytes            then String.new(v)
          when JSON::PullParser then v.read_raw
          else                       v.to_s
          end
        else
          rs.read(String?)
        end
      when "Bytes" then rs.read(Bytes?)
      when "Int16"
        case v = rs.read
        when Nil    then nil
        when Number then v.to_i16
        else             to_i16(v.to_s)
        end
      when "Float32"
        case v = rs.read
        when Nil    then nil
        when Number then v.to_f32
        else             to_f32(v.to_s)
        end
      when "UUID"
        case v = rs.read
        when Nil    then nil
        when UUID   then v
        when String then to_uuid(v)
        when Bytes  then to_uuid(v)
        else             to_uuid(v.to_s)
        end
      when "Array(Int32)", "Array(Int64)", "Array(Float64)"
        els = case v = rs.read
              when Array  then driver_array_elements(v)
              when String then parse_json_array(v)
              when Bytes  then parse_json_array(String.new(v))
              else             nil
              end
        return nil unless els
        case col_type
        when "Array(Int32)" then int32_elements(els)
        when "Array(Int64)" then int64_elements(els)
        else                     float64_elements(els)
        end
      when "Hash(String, String)"
        case v = rs.read
        when Nil                  then nil
        when Hash(String, String) then v
        when String               then parse_string_hash?(v)
        when JSON::PullParser     then parse_string_hash?(v.read_raw)
        when Bytes
          adapter == :postgres ? decode_hstore_binary(v) : parse_string_hash?(String.new(v))
        else nil
        end
        # `:string_array` (`column tags : Array(String)`): PostgreSQL
        # decodes `TEXT[]` to a native array; SQLite/MySQL read back the
        # JSON-encoded text `to_db` wrote.
      when "Array(String)"
        case v = rs.read
        when Nil           then nil
        when Array(String) then v
        when Array         then v.map(&.to_s)
        when String        then parse_string_array?(v)
        when Bytes         then parse_string_array?(String.new(v))
        else                    nil
        end
      else
        if type = registered_type?(col_type)
          type.read_value(rs, adapter)
        else
          rs.read(String?)
        end
      end
    end
  end
end
