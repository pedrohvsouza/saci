module Saci
  module Record
    # Raised by `with_advisory_lock(key, timeout:)` when the lock was not
    # acquired in time.
    class AdvisoryLockTimeout < Exception
    end

    # Raised when a statement exceeds the limit set by
    # `with_statement_timeout` (the driver error is the `cause`).
    class StatementTimeout < Exception
    end

    ADVISORY_LOCK_TABLE = "saci_advisory_locks"

    @@advisory_held = {} of Tuple(UInt64, String) => UInt64
    @@advisory_mutex = Mutex.new

    # Runs the block while holding an application-level lock named `key`
    # (a String or an integer), so two processes never run it at once:
    #
    # ```
    # Saci::Record.with_advisory_lock("etl:census") { CensusImport.run }
    # Saci::Record.with_advisory_lock("etl:census", timeout: 30.seconds) { ... } # raises AdvisoryLockTimeout
    # ```
    #
    # PostgreSQL uses session advisory locks (`pg_advisory_lock`; string keys
    # are hashed to a 64-bit key), MySQL `GET_LOCK`. The lock is taken and
    # released on one pinned connection (the open transaction's, when there
    # is one), and released when the block exits, even on error. SQLite has
    # no advisory locks: a row in `saci_advisory_locks` (created on first
    # use) plays the lock, polled every 50ms while waiting; a row left by a
    # dead process on the same host is reclaimed. Nested calls for the same
    # key on the same fiber re-enter without waiting. Returns the block's
    # value. `adapter:` overrides adapter detection for raw handles.
    def self.with_advisory_lock(key : String | Int, *, timeout : Time::Span? = nil, db : DB::Database | DB::Connection = connection, adapter : Adapter? = nil, &)
      name = key.to_s
      token = advisory_token(db, name)
      return yield if advisory_held_by_current?(token)
      ad = adapter || adapter_of(db)
      advisory_session(db, ad) do |conn|
        acquire_advisory_lock(conn, ad, key, timeout)
        advisory_hold(token)
        begin
          return yield
        ensure
          advisory_release(token)
          release_advisory_lock(conn, ad, key)
        end
      end
      raise "unreachable"
    end

    # Like `with_advisory_lock`, but never waits: returns false without
    # running the block when another session holds the lock, true after
    # running it.
    def self.try_advisory_lock(key : String | Int, *, db : DB::Database | DB::Connection = connection, adapter : Adapter? = nil, &) : Bool
      name = key.to_s
      token = advisory_token(db, name)
      if advisory_held_by_current?(token)
        yield
        return true
      end
      ad = adapter || adapter_of(db)
      advisory_session(db, ad) do |conn|
        return false unless try_acquire_advisory_lock(conn, ad, key)
        advisory_hold(token)
        begin
          yield
        ensure
          advisory_release(token)
          release_advisory_lock(conn, ad, key)
        end
      end
      true
    end

    # The 64-bit key PostgreSQL advisory locks use for `key` (FNV-1a of a
    # string key; integers are used as-is).
    def self.advisory_lock_id(key : String | Int) : Int64
      return key.to_i64 if key.is_a?(Int)
      hash = 0xcbf29ce484222325_u64
      key.each_byte do |b|
        hash ^= b
        hash = hash &* 0x100000001b3_u64
      end
      hash.unsafe_as(Int64)
    end

    private def self.advisory_session(db : DB::Database | DB::Connection, ad : Adapter, &)
      if db.is_a?(DB::Connection)
        yield db
      elsif tx = tx_for_database(db)
        yield tx
      elsif ad == :sqlite
        yield db
      else
        db.using_connection { |conn| yield conn }
      end
    end

    private def self.advisory_token(db : DB::Database | DB::Connection, name : String) : Tuple(UInt64, String)
      owner = db.is_a?(DB::Connection) ? (tx_database_for(db) || db) : db
      {owner.object_id, name}
    end

    private def self.advisory_held_by_current?(token : Tuple(UInt64, String)) : Bool
      @@advisory_mutex.synchronize { @@advisory_held[token]? == Fiber.current.object_id }
    end

    private def self.advisory_held_in_process?(token : Tuple(UInt64, String)) : Bool
      @@advisory_mutex.synchronize { @@advisory_held.has_key?(token) }
    end

    private def self.advisory_hold(token : Tuple(UInt64, String)) : Nil
      @@advisory_mutex.synchronize { @@advisory_held[token] = Fiber.current.object_id }
    end

    private def self.advisory_release(token : Tuple(UInt64, String)) : Nil
      @@advisory_mutex.synchronize { @@advisory_held.delete(token) }
    end

    private def self.acquire_advisory_lock(conn : DB::Database | DB::Connection, ad : Adapter, key : String | Int, timeout : Time::Span?) : Nil
      if timeout.nil? && ad != :sqlite
        case ad
        when :postgres
          select_value(apply_placeholders("SELECT pg_advisory_lock(?)", ad), [advisory_lock_id(key)], db: conn)
        when :mysql
          select_value("SELECT GET_LOCK(?, -1)", [mysql_lock_name(key)], db: conn)
        end
        return
      end
      deadline = timeout.try { |t| Time.instant + t }
      until try_acquire_advisory_lock(conn, ad, key)
        if deadline && Time.instant >= deadline
          raise AdvisoryLockTimeout.new("Could not acquire advisory lock #{key.to_s.inspect} within #{timeout}")
        end
        sleep 50.milliseconds
      end
    end

    private def self.try_acquire_advisory_lock(conn : DB::Database | DB::Connection, ad : Adapter, key : String | Int) : Bool
      case ad
      when :postgres
        select_value(apply_placeholders("SELECT pg_try_advisory_lock(?)", ad), [advisory_lock_id(key)], db: conn) == true
      when :mysql
        to_i64(select_value("SELECT GET_LOCK(?, 0)", [mysql_lock_name(key)], db: conn)) == 1
      else
        sqlite_try_lock(conn, key.to_s)
      end
    end

    private def self.release_advisory_lock(conn : DB::Database | DB::Connection, ad : Adapter, key : String | Int) : Nil
      case ad
      when :postgres
        select_value(apply_placeholders("SELECT pg_advisory_unlock(?)", ad), [advisory_lock_id(key)], db: conn)
      when :mysql
        select_value("SELECT RELEASE_LOCK(?)", [mysql_lock_name(key)], db: conn)
      else
        exec_compat(conn, "DELETE FROM #{quote(ADVISORY_LOCK_TABLE, ad)} WHERE lock_key = ? AND owner = ?", [key.to_s, advisory_owner] of Value)
      end
    end

    private def self.mysql_lock_name(key : String | Int) : String
      name = key.to_s
      name.size <= 64 ? name : "saci:#{advisory_lock_id(name).to_u64!.to_s(16)}"
    end

    private def self.advisory_owner : String
      "#{System.hostname}:#{Process.pid}"
    end

    private def self.sqlite_try_lock(db : DB::Database | DB::Connection, name : String) : Bool
      table = quote(ADVISORY_LOCK_TABLE, :sqlite)
      exec_compat(db, "CREATE TABLE IF NOT EXISTS #{table} (lock_key TEXT PRIMARY KEY, owner TEXT NOT NULL, locked_at TEXT NOT NULL)")
      2.times do
        res = exec_compat(db, "INSERT INTO #{table} (lock_key, owner, locked_at) VALUES (?, ?, ?) ON CONFLICT (lock_key) DO NOTHING",
          [name, advisory_owner, Time.utc.to_rfc3339] of Value)
        return true if res.rows_affected == 1
        owner = select_value("SELECT owner FROM #{table} WHERE lock_key = ?", [name], db: db).try(&.to_s)
        return false unless owner && sqlite_stale_lock?(db, name, owner)
        exec_compat(db, "DELETE FROM #{table} WHERE lock_key = ? AND owner = ?", [name, owner] of Value)
      end
      false
    end

    private def self.sqlite_stale_lock?(db : DB::Database | DB::Connection, name : String, owner : String) : Bool
      host, _, pid_s = owner.rpartition(':')
      return false unless host == System.hostname
      pid = pid_s.to_i64? || return false
      if pid == Process.pid
        !advisory_held_in_process?(advisory_token(db, name))
      else
        !Process.exists?(pid)
      end
    end

    # Runs the block with a per-statement time limit: a statement that
    # runs longer is cancelled by the server and raises `StatementTimeout`.
    #
    # ```
    # Saci::Record.with_statement_timeout(2.seconds) { Sector.find_by_sql(EXPENSIVE_SQL, [id]) }
    # ```
    #
    # PostgreSQL sets `statement_timeout` for the block with `set_config(...,
    # true)` inside a transaction (the block joins the open one, or one is
    # started), restoring the previous value afterwards. MySQL sets the
    # session `max_execution_time` (which only limits SELECTs) on the
    # pinned transaction connection. SQLite has no statement timeouts and
    # raises `ArgumentError`; check `statement_timeout_supported?` first or
    # use the controller-level `statement_timeout`, which skips SQLite.
    # Models with their own `connects_to` database are not affected.
    def self.with_statement_timeout(timeout : Time::Span, db : DB::Database | DB::Connection = connection, &block : -> T) : T forall T
      ms = timeout.total_milliseconds.ceil.to_i64
      raise ArgumentError.new("with_statement_timeout needs a positive timeout (got #{timeout})") if ms <= 0
      ad = adapter_of(db)
      unless statement_timeout_supported?(db)
        raise ArgumentError.new("with_statement_timeout is not supported on #{ad} (PostgreSQL and MySQL only)")
      end
      results = [] of T
      begin
        transaction_on(db) do |conn|
          get_sql, set_sql = ad == :postgres ? {"SELECT current_setting('statement_timeout')", "SELECT set_config('statement_timeout', ?, true)"} : {"SELECT @@SESSION.max_execution_time", "SET SESSION max_execution_time = ?"}
          set_sql = apply_placeholders(set_sql, ad)
          previous = select_value(get_sql, db: conn).to_s
          set_timeout = ->(value : String) do
            if ad == :postgres
              select_value(set_sql, [value], db: conn)
            else
              exec_compat(conn, set_sql, [value.to_i64] of Value)
            end
            nil
          end
          set_timeout.call(ms.to_s)
          begin
            results << block.call
          ensure
            begin
              set_timeout.call(previous)
            rescue
            end
          end
          nil
        end
      rescue ex
        raise ex unless statement_timeout_error?(ex)
        raise StatementTimeout.new("Statement exceeded the #{timeout} timeout: #{ex.message}", cause: ex)
      end
      raise DB::Rollback.new if results.empty?
      results.first
    end

    def self.statement_timeout_supported?(db : DB::Database | DB::Connection = connection) : Bool
      adapter_of(db) != :sqlite
    end

    private def self.statement_timeout_error?(ex : Exception) : Bool
      msg = ex.message || ""
      msg.includes?("canceling statement due to statement timeout") ||
        msg.includes?("maximum statement execution time exceeded")
    end
  end
end
