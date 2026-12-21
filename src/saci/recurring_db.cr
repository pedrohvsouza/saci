module Saci
  module Recurring
    # Database store for `Saci::Recurring` (`Recurring.store = :db` or
    # `Recurring.configure(store: :db)`). Works on SQLite, PostgreSQL and
    # MySQL; the tables are created on first use (`ensure_schema!`).
    #
    # * `saci_recurring_tasks` — one row per entry name: the schedule key,
    #   the next due time (`next_due_ms`, Unix milliseconds) and the mark
    #   of the replica running it. A fire claims its slot with a single
    #   conditional `UPDATE ... WHERE next_due_ms = <slot> AND running_by
    #   IS NULL`, so of all replicas racing for the slot exactly one
    #   wins; the others read the new due time and skip. A running mark
    #   older than `lock_timeout` (default 1 hour) belongs to a dead
    #   process and is taken over (its run is logged as `"abandoned"`).
    # * `saci_recurring_runs` — the run log: start, end, status and error
    #   of every fire, shown by the job dashboard and `Recurring.runs`.
    #   The scheduler deletes finished runs older than `run_retention`
    #   (default 30 days, `nil` keeps everything) at most once an hour;
    #   `prune` does it on demand.
    #
    # On restart an entry reuses the stored due time, so a slot that
    # already ran is not repeated and one that came due while every
    # replica was down fires once. Changing an entry's schedule (cron,
    # zone or interval) reschedules it from the current time. When the
    # database cannot be reached, entries do not fire (the error is
    # reported through `Job.report_error`) rather than risk double runs.
    module Db
      TASKS_TABLE = "saci_recurring_tasks"
      RUNS_TABLE  = "saci_recurring_runs"

      DEFAULT_LOCK_TIMEOUT  = 1.hour
      DEFAULT_RUN_RETENTION = 30.days
      PRUNE_EVERY           = 1.hour

      struct StateRow
        getter name : String
        getter schedule : String
        getter next_due_ms : Int64
        getter running_by : String?
        getter running_since_ms : Int64?
        getter last_run_at : Time?
        getter last_finished_at : Time?
        getter last_status : String?
        getter last_error : String?

        def initialize(@name, @schedule, @next_due_ms, @running_by, @running_since_ms,
                       @last_run_at, @last_finished_at, @last_status, @last_error)
        end
      end

      @@mutex = Mutex.new
      @@db : DB::Database? = nil
      @@lock_timeout : Time::Span? = nil
      @@run_retention : Time::Span? = nil
      @@run_retention_set : Bool? = nil
      @@last_prune : Time? = nil
      @@ready : Set(UInt64)? = nil
      @@owner : String? = nil

      private def self.ready_set : Set(UInt64)
        @@ready ||= Set(UInt64).new
      end

      private def self.lock_timeout_raw : Time::Span
        @@lock_timeout || DEFAULT_LOCK_TIMEOUT
      end

      private def self.run_retention_raw : Time::Span?
        @@run_retention_set == true ? @@run_retention : DEFAULT_RUN_RETENTION
      end

      def self.db=(db : DB::Database?) : Nil
        @@mutex.synchronize { @@db = db }
      end

      # Explicit database, else the primary one (also inside a transaction).
      def self.target_db : DB::Database
        configured = @@mutex.synchronize { @@db }
        return configured if configured
        connection = Record.connection
        if connection.is_a?(DB::Connection)
          Record.tx_database_for(connection) || Record.database(Record.current_database_name)
        else
          connection
        end
      end

      def self.lock_timeout : Time::Span
        @@mutex.synchronize { lock_timeout_raw }
      end

      def self.lock_timeout=(span : Time::Span) : Nil
        raise ArgumentError.new("recurring: lock_timeout must be positive") if span <= Time::Span.zero
        @@mutex.synchronize { @@lock_timeout = span }
      end

      def self.run_retention : Time::Span?
        @@mutex.synchronize { run_retention_raw }
      end

      def self.run_retention=(span : Time::Span?) : Nil
        @@mutex.synchronize do
          @@run_retention = span
          @@run_retention_set = true
        end
      end

      # Identifies this process in `running_by`.
      def self.owner : String
        @@mutex.synchronize { @@owner ||= "#{System.hostname}:#{Process.pid}:#{Random::Secure.hex(4)}" }
      end

      def self.reset! : Nil
        @@mutex.synchronize do
          @@db = nil
          @@lock_timeout = nil
          @@run_retention = nil
          @@run_retention_set = nil
          @@last_prune = nil
          ready_set.clear
        end
      end

      # Creates both tables and their indexes when missing.
      def self.ensure_schema!(db : DB::Database = target_db) : Nil
        return if @@mutex.synchronize { ready_set.includes?(db.object_id) }
        ad = Record.adapter_of(db)
        q = ->(name : String) { Record.quote(name, ad) }
        ts = Record.db_type(:datetime, ad)
        big = Record.db_type(:bigint, ad)
        Record.exec_compat(db, <<-SQL)
          CREATE TABLE IF NOT EXISTS #{q.call(TASKS_TABLE)} (
            #{q.call("name")} VARCHAR(255) NOT NULL PRIMARY KEY,
            #{q.call("schedule")} VARCHAR(255) NOT NULL,
            #{q.call("next_due_ms")} #{big} NOT NULL,
            #{q.call("running_by")} VARCHAR(255),
            #{q.call("running_since_ms")} #{big},
            #{q.call("last_run_at")} #{ts},
            #{q.call("last_finished_at")} #{ts},
            #{q.call("last_status")} VARCHAR(16),
            #{q.call("last_error")} TEXT,
            #{q.call("updated_at")} #{ts} NOT NULL
          )
          SQL
        Record.exec_compat(db, <<-SQL)
          CREATE TABLE IF NOT EXISTS #{q.call(RUNS_TABLE)} (
            #{q.call("id")} VARCHAR(32) NOT NULL PRIMARY KEY,
            #{q.call("name")} VARCHAR(255) NOT NULL,
            #{q.call("scheduled_at")} #{ts},
            #{q.call("started_at")} #{ts} NOT NULL,
            #{q.call("finished_at")} #{ts},
            #{q.call("status")} VARCHAR(16) NOT NULL,
            #{q.call("error")} TEXT,
            #{q.call("host")} VARCHAR(255)
          )
          SQL
        {"idx_saci_recurring_runs_name" => ["name", "started_at"], "idx_saci_recurring_runs_started" => ["started_at"]}.each do |index, cols|
          next if Record.index_exists?(RUNS_TABLE, db: db, name: index)
          Record.exec_compat(db, Record::Migration.create_index_sql(ad, RUNS_TABLE, cols, index, if_not_exists: ad != :mysql))
        end
        @@mutex.synchronize { ready_set << db.object_id }
      end

      # Loads (or creates) the row of `entry` and adopts its due time;
      # reschedules when the stored schedule differs from the entry's.
      def self.sync(entry : Entry, now : Time = Time.utc) : Nil
        db = target_db
        ensure_schema!(db)
        ad = Record.adapter_of(db)
        key = entry.schedule.key
        row = fetch(db, entry.name)
        unless row
          insert = ad == :mysql ? "INSERT IGNORE INTO" : "INSERT INTO"
          conflict = ad == :mysql ? "" : " ON CONFLICT (#{q(ad, "name")}) DO NOTHING"
          Record.exec_compat(db, "#{insert} #{q(ad, TASKS_TABLE)} (#{q(ad, "name")}, #{q(ad, "schedule")}, #{q(ad, "next_due_ms")}, #{q(ad, "updated_at")}) VALUES (?, ?, ?, ?)#{conflict}",
            [entry.name, key, entry.next_due.to_unix_ms, ts(now, ad)] of Record::Value)
          row = fetch(db, entry.name) || raise "recurring: could not create the state row of #{entry.name.inspect}"
        end
        if row.schedule != key
          due = entry.schedule.first_due(now)
          Record.exec_compat(db, "UPDATE #{q(ad, TASKS_TABLE)} SET #{q(ad, "schedule")} = ?, #{q(ad, "next_due_ms")} = ?, #{q(ad, "updated_at")} = ? WHERE #{q(ad, "name")} = ? AND #{q(ad, "schedule")} = ?",
            [key, due.to_unix_ms, ts(now, ad), entry.name, row.schedule] of Record::Value)
          row = fetch(db, entry.name) || row
        end
        adopt(entry, row)
        entry.synced = true
      end

      # Claims the slot `slot` of `entry` for this process, moving the
      # stored due time to `next_due`. False (and the entry refreshed from
      # the database) when another replica got there first or is still
      # running the entry.
      def self.claim(entry : Entry, slot : Time, next_due : Time, now : Time = Time.utc) : Bool
        db = target_db
        ad = Record.adapter_of(db)
        now_ms = now.to_unix_ms
        stale = now_ms - lock_timeout.total_milliseconds.to_i64
        res = Record.exec_compat(db, "UPDATE #{q(ad, TASKS_TABLE)} SET #{q(ad, "next_due_ms")} = ?, #{q(ad, "running_by")} = ?, #{q(ad, "running_since_ms")} = ?, " \
                                     "#{q(ad, "last_run_at")} = ?, #{q(ad, "last_status")} = 'running', #{q(ad, "updated_at")} = ? " \
                                     "WHERE #{q(ad, "name")} = ? AND #{q(ad, "next_due_ms")} = ? AND (#{q(ad, "running_by")} IS NULL OR #{q(ad, "running_since_ms")} < ?)",
          [next_due.to_unix_ms, owner, now_ms, ts(now, ad), ts(now, ad), entry.name, slot.to_unix_ms, stale] of Record::Value)
        if res.rows_affected == 1
          Record.exec_compat(db, "UPDATE #{q(ad, RUNS_TABLE)} SET #{q(ad, "status")} = 'abandoned', #{q(ad, "finished_at")} = ? WHERE #{q(ad, "name")} = ? AND #{q(ad, "status")} = 'running'",
            [ts(now, ad), entry.name] of Record::Value)
          return true
        end
        if row = fetch(db, entry.name)
          adopt(entry, row)
        else
          entry.synced = false
        end
        false
      end

      def self.record_start(run : Run) : Nil
        db = target_db
        ad = Record.adapter_of(db)
        Record.exec_compat(db, "INSERT INTO #{q(ad, RUNS_TABLE)} (#{q(ad, "id")}, #{q(ad, "name")}, #{q(ad, "scheduled_at")}, #{q(ad, "started_at")}, #{q(ad, "status")}, #{q(ad, "host")}) VALUES (?, ?, ?, ?, ?, ?)",
          [run.id, run.name, run.scheduled_at.try { |t| ts(t, ad) }, ts(run.started_at, ad), run.status, run.host] of Record::Value)
      end

      # Stores the outcome of `run` and clears this process's running mark.
      def self.record_finish(entry : Entry, run : Run) : Nil
        db = target_db
        ad = Record.adapter_of(db)
        finished = run.finished_at || Time.utc
        Record.exec_compat(db, "UPDATE #{q(ad, RUNS_TABLE)} SET #{q(ad, "finished_at")} = ?, #{q(ad, "status")} = ?, #{q(ad, "error")} = ? WHERE #{q(ad, "id")} = ?",
          [ts(finished, ad), run.status, run.error, run.id] of Record::Value)
        Record.exec_compat(db, "UPDATE #{q(ad, TASKS_TABLE)} SET #{q(ad, "running_by")} = NULL, #{q(ad, "running_since_ms")} = NULL, #{q(ad, "last_status")} = ?, " \
                               "#{q(ad, "last_error")} = ?, #{q(ad, "last_finished_at")} = ?, #{q(ad, "updated_at")} = ? WHERE #{q(ad, "name")} = ? AND #{q(ad, "running_by")} = ?",
          [run.status, run.error, ts(finished, ad), ts(finished, ad), entry.name, owner] of Record::Value)
      end

      # Run log, newest first.
      def self.runs(name : String? = nil, limit : Int32 = 50, db : DB::Database = target_db) : Array(Run)
        ensure_schema!(db)
        ad = Record.adapter_of(db)
        where = name ? " WHERE #{q(ad, "name")} = ?" : ""
        args = name ? [name.as(Record::Value)] : [] of Record::Value
        out = [] of Run
        Record.query_compat(db, "SELECT #{q(ad, "id")}, #{q(ad, "name")}, #{q(ad, "scheduled_at")}, #{q(ad, "started_at")}, #{q(ad, "finished_at")}, #{q(ad, "status")}, #{q(ad, "error")}, #{q(ad, "host")} " \
                                "FROM #{q(ad, RUNS_TABLE)}#{where} ORDER BY #{q(ad, "started_at")} DESC, #{q(ad, "id")} DESC LIMIT #{limit.to_i}", args) do |rs|
          rs.each do
            id = rs.read(String)
            run_name = rs.read(String)
            scheduled = read_time(rs.read)
            started = read_time(rs.read) || Time.unix(0)
            finished = read_time(rs.read)
            status = rs.read(String)
            error = rs.read(String?)
            host = rs.read(String?)
            out << Run.new(id, run_name, scheduled, started, finished, status, error, host)
          end
        end
        out
      end

      # Every stored task (all replicas), by name.
      def self.tasks(db : DB::Database = target_db, now : Time = Time.utc) : Array(TaskStatus)
        ensure_schema!(db)
        ad = Record.adapter_of(db)
        stale = now.to_unix_ms - lock_timeout.total_milliseconds.to_i64
        rows = [] of StateRow
        Record.query_compat(db, "#{state_select(ad)} ORDER BY #{q(ad, "name")}") do |rs|
          rs.each { rows << read_state(rs) }
        end
        rows.map do |r|
          schedule = Recurring.find(r.name).try(&.schedule.description) || describe_key(r.schedule)
          running = !r.running_by.nil? && (r.running_since_ms || 0_i64) >= stale
          TaskStatus.new(r.name, schedule, Time.unix_ms(r.next_due_ms), r.last_run_at, r.last_status, r.last_error, r.last_finished_at, running)
        end
      end

      # Deletes finished runs that started before `now - older_than`.
      # Returns the number deleted.
      def self.prune(older_than : Time::Span = run_retention || DEFAULT_RUN_RETENTION, now : Time = Time.utc, db : DB::Database = target_db) : Int64
        ensure_schema!(db)
        ad = Record.adapter_of(db)
        res = Record.exec_compat(db, "DELETE FROM #{q(ad, RUNS_TABLE)} WHERE #{q(ad, "started_at")} < ? AND #{q(ad, "status")} != 'running'",
          [ts(now - older_than, ad)] of Record::Value)
        res.rows_affected
      end

      # `prune` with `run_retention`, at most once per `PRUNE_EVERY`.
      def self.prune_if_due(now : Time = Time.utc) : Nil
        retention = run_retention
        return unless retention
        due = @@mutex.synchronize do
          last = @@last_prune
          if last.nil? || now - last >= PRUNE_EVERY
            @@last_prune = now
            true
          else
            false
          end
        end
        prune(retention, now) if due
      rescue ex
        Job.report_error("recurring:prune", ex)
      end

      # Deletes every task row and run (spec helper).
      def self.clear!(db : DB::Database = target_db) : Nil
        ensure_schema!(db)
        ad = Record.adapter_of(db)
        Record.exec_compat(db, "DELETE FROM #{q(ad, RUNS_TABLE)}")
        Record.exec_compat(db, "DELETE FROM #{q(ad, TASKS_TABLE)}")
      end

      def self.fetch(db : DB::Database | DB::Connection, name : String) : StateRow?
        ad = Record.adapter_of(db)
        found = nil.as(StateRow?)
        Record.query_compat(db, "#{state_select(ad)} WHERE #{q(ad, "name")} = ?", [name] of Record::Value) do |rs|
          rs.each { found = read_state(rs) }
        end
        found
      end

      private def self.adopt(entry : Entry, row : StateRow) : Nil
        entry.next_due = Time.unix_ms(row.next_due_ms)
        entry.last_run = row.last_run_at
        entry.last_status = row.last_status
        entry.last_error = row.last_error
        entry.last_finished = row.last_finished_at
      end

      private def self.state_select(ad : Record::Adapter) : String
        cols = %w[name schedule next_due_ms running_by running_since_ms last_run_at last_finished_at last_status last_error]
        "SELECT #{cols.map { |c| q(ad, c) }.join(", ")} FROM #{q(ad, TASKS_TABLE)}"
      end

      private def self.read_state(rs : DB::ResultSet) : StateRow
        name = rs.read(String)
        schedule = rs.read(String)
        next_due = int64(rs.read) || 0_i64
        running_by = rs.read(String?)
        running_since = int64(rs.read)
        last_run = read_time(rs.read)
        last_finished = read_time(rs.read)
        status = rs.read(String?)
        error = rs.read(String?)
        StateRow.new(name, schedule, next_due, running_by, running_since, last_run, last_finished, status, error)
      end

      private def self.describe_key(key : String) : String
        if key.starts_with?("cron:")
          source, _, zone = key[5..].rpartition('@')
          zone == "UTC" ? source : "#{source} (#{zone})"
        elsif key.starts_with?("every:") && (ms = key[6..].rchop("ms").to_i64?)
          "every #{ms.milliseconds}"
        else
          key
        end
      end

      private def self.int64(v) : Int64?
        case v
        when Int    then v.to_i64
        when String then v.to_i64?
        else             nil
        end
      end

      private def self.read_time(v) : Time?
        case v
        when Time   then v.to_utc
        when String then Record.parse_time(v) || (Time.parse_utc(v, "%F %T") rescue nil)
        else             nil
        end
      end

      private def self.ts(time : Time, ad : Record::Adapter) : Record::Value
        ad == :sqlite ? time.to_utc.to_rfc3339(fraction_digits: 9) : Record.to_db(time.to_utc, ad)
      end

      private def self.q(ad : Record::Adapter, name : String) : String
        Record.quote(name, ad)
      end
    end

    # Deletes finished database runs older than `older_than` (see
    # `Recurring::Db.prune`). No-op with the memory store, whose log is
    # bounded by `memory_run_limit`.
    def self.prune_runs(older_than : Time::Span = Db.run_retention || Db::DEFAULT_RUN_RETENTION) : Int64
      return 0_i64 unless store == :db
      Db.prune(older_than)
    end
  end
end
