require "db"
require "digest/sha256"
require "set"
require "./record"

module Saci
  module Throttle
    # Database-backed fixed windows, shared by every process that points at
    # the same database (web + worker, several app servers) without Redis.
    #
    # ```
    # # The primary database (resolved on every hit, like `:db` jobs):
    # Saci::Throttle.store = :db
    #
    # # A dedicated database, or a named one registered with
    # # `Saci::Record.establish_connection`:
    # Saci::Throttle.store = Saci::Throttle::DbStore.new(url: ENV["THROTTLE_DATABASE_URL"])
    # Saci::Throttle.store = Saci::Throttle::DbStore.new(database: "cache")
    # ```
    #
    # Every hit is one statement: an upsert that inserts the bucket or
    # bumps its counter and returns the new count (`RETURNING` on
    # SQLite/PostgreSQL, `LAST_INSERT_ID(expr)` on MySQL). Buckets carry
    # their window, so counters never need resetting; rows whose window
    # has ended are deleted by `prune`, which the store also runs by itself
    # at most once per `prune_interval` per process.
    #
    # Schema (created by `ensure_schema!`, or from a migration with
    # `Saci::Throttle::DbStore.create_table(self)`):
    #
    # ```sql
    # CREATE TABLE saci_throttle_counters (
    #   bucket     VARCHAR(255) PRIMARY KEY,
    #   hits       BIGINT NOT NULL,
    #   expires_at BIGINT NOT NULL -- epoch seconds
    # );
    # CREATE INDEX idx_saci_throttle_counters_expires_at ON saci_throttle_counters (expires_at);
    # ```
    #
    # Hits use the database handle directly, never the caller's open
    # transaction, so a rolled-back request still counts. On SQLite, avoid
    # hitting the throttle while the same process holds a write
    # transaction on that database: the hit waits for the busy timeout.
    class DbStore < Store
      TABLE             = "saci_throttle_counters"
      MAX_BUCKET_BYTES  = 255
      DEFAULT_PRUNE_GAP = 1.minute

      getter table : String
      getter prune_interval : Time::Span

      @db : DB::Database | DB::Connection | Nil
      @adapter : Symbol?
      @owns_db : Bool = false
      @last_prune : Time = Time::UNIX_EPOCH
      @prune_mutex = Mutex.new
      @schema_mutex = Mutex.new
      @schema_ready = Set(UInt64).new
      @sql_mutex = Mutex.new
      @increment_sql_cache = {} of Symbol => String

      # Uses the primary database (`Saci::Record.connection`), resolved on
      # every hit, so it follows `connection=`/`connected_to` and never
      # writes through a transaction connection. The table is created on
      # first use.
      def initialize(*, @table : String = TABLE, @prune_interval : Time::Span = DEFAULT_PRUNE_GAP)
        @db = nil
        @adapter = nil
        validate_table!
      end

      # Wraps a handle owned by the caller. `adapter:` is only needed for
      # handles that are not registered with `Saci::Record`.
      def initialize(db : DB::Database | DB::Connection,
                     *,
                     @table : String = TABLE,
                     @adapter : Symbol? = nil,
                     @prune_interval : Time::Span = DEFAULT_PRUNE_GAP,
                     auto_schema : Bool = true)
        @db = db
        validate_table!
        ensure_schema! if auto_schema
      end

      # Opens (and owns) a dedicated database; call `close` when done.
      def initialize(*, url : String,
                     @table : String = TABLE,
                     adapter : Symbol? = nil,
                     @prune_interval : Time::Span = DEFAULT_PRUNE_GAP,
                     auto_schema : Bool = true)
        resolved = adapter || Record.adapter_for_url(url)
        db = DB.open(url)
        if resolved == :sqlite
          begin
            db.setup_connection do |conn|
              conn.exec("PRAGMA busy_timeout=5000")
              conn.exec("PRAGMA journal_mode=WAL")
            end
          rescue
          end
        end
        @db = db
        @owns_db = true
        @adapter = resolved
        validate_table!
        ensure_schema! if auto_schema
      end

      # Uses a database registered with `Saci::Record.establish_connection`.
      def initialize(*, database : String,
                     @table : String = TABLE,
                     @adapter : Symbol? = nil,
                     @prune_interval : Time::Span = DEFAULT_PRUNE_GAP,
                     auto_schema : Bool = true)
        @db = Record.database(database)
        validate_table!
        ensure_schema! if auto_schema
      end

      # Creates the counters table on a handle (boot, specs, `db:prepare`
      # hooks). Rerunnable.
      def self.ensure_schema!(db : DB::Database | DB::Connection = Record.connection,
                              *,
                              table : String = TABLE,
                              adapter : Symbol? = nil) : Nil
        new(db, table: table, adapter: adapter, auto_schema: false).ensure_schema!
      end

      # Migration helper:
      #
      # ```
      # class CreateSaciThrottleCounters < Saci::Record::Migration
      #   def change
      #     Saci::Throttle::DbStore.create_table(self)
      #   end
      # end
      # ```
      def self.create_table(migration : Record::Migration, table : String = TABLE) : Nil
        migration.create_table(table, id: false) do |t|
          t.column :bucket, :string, null: false, primary_key: true
          t.bigint :hits, null: false
          t.bigint :expires_at, null: false
        end
        migration.add_index(table, "expires_at", name: "idx_#{table}_expires_at")
      end

      def adapter : Symbol
        @adapter || Record.adapter_of(handle)
      end

      def ensure_schema! : Nil
        db = handle
        ad = @adapter || Record.adapter_of(db)
        q = ->(name : String) { Record.quote(name, ad) }
        big = Record.db_type(:bigint, ad)
        run_exec(db, ad, <<-SQL)
          CREATE TABLE IF NOT EXISTS #{q.call(@table)} (
            #{q.call("bucket")} VARCHAR(#{MAX_BUCKET_BYTES}) PRIMARY KEY,
            #{q.call("hits")} #{big} NOT NULL,
            #{q.call("expires_at")} #{big} NOT NULL
          )
          SQL
        index = q.call("idx_#{@table}_expires_at")
        begin
          if ad == :mysql
            run_exec(db, ad, "CREATE INDEX #{index} ON #{q.call(@table)} (#{q.call("expires_at")})")
          else
            run_exec(db, ad, "CREATE INDEX IF NOT EXISTS #{index} ON #{q.call(@table)} (#{q.call("expires_at")})")
          end
        rescue
        end
        @schema_mutex.synchronize { @schema_ready << db.object_id }
      end

      def increment(bucket : String, window : Int64, period_secs : Int64, ttl_secs : Int32) : Int32
        db = handle
        ad = @adapter || Record.adapter_of(db)
        unless @schema_mutex.synchronize { @schema_ready.includes?(db.object_id) }
          ensure_schema!
        end
        now = Time.utc.to_unix
        key = bucket_key(bucket)
        expires_at = now + ttl_secs
        count = ad == :mysql ? mysql_increment(db, key, expires_at) : upsert_increment(db, ad, key, expires_at)
        prune_if_due(db, ad)
        count.to_i32
      end

      # Hits recorded for a bucket in its current window (0 when missing).
      def hits(bucket : String) : Int64
        db = handle
        ad = @adapter || Record.adapter_of(db)
        value = db.scalar(Record.apply_placeholders(
          "SELECT #{q("hits", ad)} FROM #{q(@table, ad)} WHERE #{q("bucket", ad)} = ?", ad), args: [bucket_key(bucket)] of Record::Value)
        value.is_a?(Int) ? value.to_i64 : 0_i64
      rescue DB::NoResultsError
        0_i64
      end

      # Deletes counters whose window has ended. Returns the rows removed.
      def prune(now : Time = Time.utc) : Int64
        db = handle
        ad = @adapter || Record.adapter_of(db)
        run_exec(db, ad, "DELETE FROM #{q(@table, ad)} WHERE #{q("expires_at", ad)} <= ?",
          [now.to_unix] of Record::Value).rows_affected
      end

      def clear : Nil
        db = handle
        ad = @adapter || Record.adapter_of(db)
        run_exec(db, ad, "DELETE FROM #{q(@table, ad)}")
        nil
      rescue
        nil
      end

      def close : Nil
        return unless @owns_db
        @db.as?(DB::Database).try(&.close)
      end

      private def handle : DB::Database | DB::Connection
        if db = @db
          return db
        end
        connection = Record.connection
        if connection.is_a?(DB::Connection)
          Record.tx_database_for(connection) || Record.database(Record.current_database_name)
        else
          connection
        end
      end

      private def upsert_increment(db, ad : Symbol, key : String, expires_at : Int64) : Int64
        count = 0_i64
        db.query(increment_sql_for(ad), args: [key, expires_at] of Record::Value) do |rs|
          rs.each { count = rs.read(Int64) }
        end
        count
      end

      private def mysql_increment(db, key : String, expires_at : Int64) : Int64
        sql = increment_sql_for(:mysql)
        run = ->(conn : DB::Connection) do
          conn.exec(sql, args: [key, expires_at] of Record::Value)
          value = conn.scalar("SELECT LAST_INSERT_ID()")
          value.is_a?(Int) ? value.to_i64 : value.to_s.to_i64
        end
        case db
        when DB::Connection then run.call(db)
        else                     db.using_connection { |conn| run.call(conn) }
        end
      end

      # Cache the adapter-specific upsert SQL (already placeholder-rewritten
      # for PostgreSQL) so each increment does not rebuild/quote it.
      private def increment_sql_for(ad : Symbol) : String
        cached = @sql_mutex.synchronize { @increment_sql_cache[ad]? }
        return cached if cached
        t = q(@table, ad)
        bucket = q("bucket", ad)
        hits = q("hits", ad)
        expires = q("expires_at", ad)
        sql = if ad == :mysql
                "INSERT INTO #{t} (#{bucket}, #{hits}, #{expires}) " \
                "VALUES (?, LAST_INSERT_ID(1), ?) " \
                "ON DUPLICATE KEY UPDATE #{hits} = LAST_INSERT_ID(#{hits} + 1)"
              else
                "INSERT INTO #{t} (#{bucket}, #{hits}, #{expires}) VALUES (?, 1, ?) " \
                "ON CONFLICT (#{bucket}) DO UPDATE SET #{hits} = #{t}.#{hits} + 1 " \
                "RETURNING #{hits}"
              end
        applied = Record.apply_placeholders(sql, ad)
        @sql_mutex.synchronize { @increment_sql_cache[ad] ||= applied }
      end

      private def prune_if_due(db, ad : Symbol) : Nil
        now = Time.utc
        due = @prune_mutex.synchronize do
          if now - @last_prune >= @prune_interval
            @last_prune = now
            true
          else
            false
          end
        end
        return unless due
        begin
          run_exec(db, ad, "DELETE FROM #{q(@table, ad)} WHERE #{q("expires_at", ad)} <= ?",
            [now.to_unix] of Record::Value)
        rescue
        end
      end

      private def bucket_key(bucket : String) : String
        return bucket if bucket.bytesize <= MAX_BUCKET_BYTES
        "sha256:#{Digest::SHA256.hexdigest(bucket)}"
      end

      private def run_exec(db, ad : Symbol, sql : String, args : Array(Record::Value) = [] of Record::Value) : DB::ExecResult
        db.exec(Record.apply_placeholders(sql, ad), args: args)
      end

      private def q(name : String, ad : Symbol) : String
        Record.quote(name, ad)
      end

      private def validate_table! : Nil
        unless @table =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          raise ArgumentError.new("throttle: invalid table name #{@table.inspect}")
        end
      end
    end
  end
end
