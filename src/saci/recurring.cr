require "../saci"
require "./job"
require "mutex"
require "set"

module Saci
  # Registry-form recurring jobs (cron / every-interval). No `Job::Base`
  # edits needed — blocks typically enqueue one job:
  #
  # ```
  # Saci::Recurring.every(5.minutes, "expire-ribbons") do
  #   ExpireRibbonsJob.perform_later({}) # adapter decides (:async/:db/...)
  # end
  # Saci::Recurring.cron("*/5 * * * *", "refresh-stats") do
  #   RefreshStatsJob.perform_later({})
  # end
  # Saci::Recurring.daily("03:00 America/Sao_Paulo", "etl:census") do
  #   CensusImportJob.perform_later({})
  # end
  #
  # Saci::Recurring.configure(store: :db) # optional: shared state + run log
  # Saci::Recurring.start
  # ```
  #
  # Semantics:
  # - Time zones: cron entries are evaluated in their own zone
  #   (`time_zone:`, a sixth cron field, or `Recurring.time_zone`, UTC by
  #   default). DST: a time skipped when clocks go forward runs shifted by
  #   the gap; a time repeated when clocks go back runs once, unless the
  #   hour field is `*` (then it runs in both passes, keeping the cadence).
  # - Missed ticks collapse to a single catch-up run: after firing, the next
  #   due time is computed from *now*, never replayed as a burst. Jobs MUST
  #   still be idempotent (at-least-once, like every other queue).
  # - Single-flight per key: a fire is skipped while its key is already
  #   running (extra ticks skip, never overlap, never queue).
  # - Blocks should be fast (a single `perform_later`): `run_due` executes
  #   blocks inline, so a slow block delays the scheduler tick. Long work
  #   belongs in the job, which can additionally declare
  #   `limits_concurrency to: 1` for its own overlap guard.
  # - Stores: `:memory` (default) keeps state and a bounded run log in the
  #   process; run `start` on ONE replica. `:db` (`Recurring::Db`) keeps
  #   the next due time, the running mark and the run log in the database:
  #   every replica may run `start`, each slot fires once, and a restart
  #   neither re-runs a finished slot nor skips one that came due while
  #   the process was down (it fires once on the next tick).
  # - `cache_dedup = true` (with a shared `RedisStore` Cache) is the older
  #   best-effort multi-replica guard for the memory store: duplicate
  #   fires for the same due-minute collapse to one. The claim is
  #   `exist?`+`write`, so exact-tie races can still double-fire; cache
  #   failures fail OPEN.
  module Recurring
    DEFAULT_TICK        = 30.seconds
    DEFAULT_DEDUP_TTL   = 1.hour
    DEFAULT_MEMORY_RUNS = 200

    # Five-field cron (minute hour dom month dow), parsed stdlib-only.
    # Each field: `*`, `*/n`, `n`, `a-b`, `a-b/n`, lists (`1,15,30`).
    # Month/DOW accept numbers or 3-letter names (`JAN`, `MON`); DOW `0`
    # and `7` are both Sunday. NOT supported (raise `ArgumentError`): `L`,
    # `W`, `#`, `?`, seconds/year fields. Day-of-month vs day-of-week
    # follows standard cron: when both are restricted, either may match.
    class CronExpr
      getter minutes : Set(Int32)?
      getter hours : Set(Int32)?
      getter days : Set(Int32)?
      getter months : Set(Int32)?
      getter weekdays : Set(Int32)?

      MONTH_NAMES = {
        "JAN" => 1, "FEB" => 2, "MAR" => 3, "APR" => 4,
        "MAY" => 5, "JUN" => 6, "JUL" => 7, "AUG" => 8,
        "SEP" => 9, "OCT" => 10, "NOV" => 11, "DEC" => 12,
      }
      DOW_NAMES = {
        "SUN" => 0, "MON" => 1, "TUE" => 2, "WED" => 3,
        "THU" => 4, "FRI" => 5, "SAT" => 6,
      }

      # Days scanned for the next match (~4 years, so Feb 29 resolves).
      SCAN_DAYS = 1462

      @hours_list : Array(Int32)
      @minutes_list : Array(Int32)

      def initialize(@minutes, @hours, @days, @months, @weekdays)
        @hours_list = @hours.try(&.to_a.sort!) || (0..23).to_a
        @minutes_list = @minutes.try(&.to_a.sort!) || (0..59).to_a
      end

      def self.parse(expr : String) : CronExpr
        parts = expr.split
        unless parts.size == 5
          raise ArgumentError.new("recurring: cron needs 5 fields, got #{parts.size} in #{expr.inspect}")
        end
        new(
          parse_field(parts[0], 0, 59),
          parse_field(parts[1], 0, 23),
          parse_field(parts[2], 1, 31),
          parse_field(parts[3], 1, 12, MONTH_NAMES),
          parse_field(parts[4], 0, 7, DOW_NAMES, sunday_seven: true),
        )
      end

      def matches?(time : Time) : Bool
        return false unless date_matches?(time)
        return false if (h = @hours) && !h.includes?(time.hour)
        return false if (m = @minutes) && !m.includes?(time.minute)
        true
      end

      # Next matching wall-clock minute strictly after `after`, evaluated
      # in `location` and returned in UTC. A time that falls in a DST gap
      # runs shifted forward by the gap (02:30 becomes 03:30); a time that
      # repeats when clocks go back runs once, at its first occurrence,
      # unless the hour field is `*`, which runs in both passes.
      def next_after(after : Time, location : Time::Location = Time::Location::UTC) : Time
        after = after.to_utc
        local = after.in(location)
        day0 = Time.utc(local.year, local.month, local.day)
        hours = @hours_list
        minutes = @minutes_list
        # On day 0, skip wall times earlier than `local - 3.hours`: even
        # with a DST shift they cannot map to an instant after `after`.
        cutoff_seconds = local.hour * 3600 + local.minute * 60 + local.second - 3 * 3600

        if location == Time::Location::UTC
          # UTC has no DST gaps or repeats: wall time is the instant.
          SCAN_DAYS.times do |offset|
            day = day0 + offset.days
            next unless date_matches?(day)
            hours.each do |hour|
              minutes.each do |minute|
                next if offset == 0 && hour * 3600 + minute * 60 < cutoff_seconds
                wall = Time.utc(day.year, day.month, day.day, hour, minute)
                return wall if wall > after
              end
            end
          end
          raise ArgumentError.new("recurring: cron expression has no match within #{SCAN_DAYS} days")
        end

        best = nil.as(Time?)
        SCAN_DAYS.times do |offset|
          day = day0 + offset.days
          if (b = best) && day - 1.day > b
            return b
          end
          next unless date_matches?(day)
          hours.each do |hour|
            minutes.each do |minute|
              next if offset == 0 && hour * 3600 + minute * 60 < cutoff_seconds
              wall = Time.utc(day.year, day.month, day.day, hour, minute)
              lower = wall_instants(wall, location) do |instant|
                best = instant if instant > after && ((b = best).nil? || instant < b)
              end
              if (b = best) && lower > b + 3.hours
                return b
              end
            end
          end
        end
        if b = best
          return b
        end
        raise ArgumentError.new("recurring: cron expression has no match within #{SCAN_DAYS} days")
      end

      # Yields the instants a wall-clock time maps to in `location` and
      # returns the earliest instant any later wall time could map to.
      private def wall_instants(wall : Time, location : Time::Location, & : Time ->) : Time
        before = location.lookup(wall - 1.day).offset
        after = location.lookup(wall + 1.day).offset
        first = wall - before.seconds
        first_ok = location.lookup(first).offset == before
        if before == after
          yield first
        else
          second = wall - after.seconds
          second_ok = location.lookup(second).offset == after
          if first_ok && second_ok
            early, late = first < second ? {first, second} : {second, first}
            yield early
            yield late if @hours.nil?
          elsif first_ok
            yield first
          elsif second_ok
            yield second
          else
            yield first
          end
        end
        wall - Math.max(before, after).seconds
      end

      private def date_matches?(time : Time) : Bool
        return false if (mo = @months) && !mo.includes?(time.month)
        dom = @days
        dow = @weekdays
        wday = time.day_of_week.value % 7 # Crystal: Monday=1..Sunday=7; cron: Sunday=0
        case
        when dom.nil? && dow.nil? then true
        when dom.nil?             then dow.not_nil!.includes?(wday)
        when dow.nil?             then dom.includes?(time.day)
        else                           dom.includes?(time.day) || dow.includes?(wday)
        end
      end

      private def self.parse_field(raw : String, min : Int32, max : Int32,
                                   names : Hash(String, Int32)? = nil,
                                   sunday_seven : Bool = false) : Set(Int32)?
        raise ArgumentError.new("recurring: empty cron field") if raw.empty?
        return nil if raw == "*"
        values = Set(Int32).new
        raw.split(",").each do |part|
          range_src = part
          step = 1
          if part.includes?("/")
            bits = part.split("/")
            unless bits.size == 2
              raise ArgumentError.new("recurring: bad cron step #{part.inspect} (expected <range>/<n>)")
            end
            range_src = bits[0]
            step = bits[1].to_i?
            if step.nil? || step < 1
              raise ArgumentError.new("recurring: bad cron step #{part.inspect} (n must be >= 1)")
            end
          end
          lo = min
          hi = max
          unless range_src == "*"
            if range_src.includes?("-")
              bounds = range_src.split("-")
              unless bounds.size == 2
                raise ArgumentError.new("recurring: bad cron range #{range_src.inspect}")
              end
              lo = field_num(bounds[0], names)
              hi = field_num(bounds[1], names)
              if lo.nil? || hi.nil?
                raise ArgumentError.new("recurring: bad cron value #{range_src.inspect} (L/W/#/? unsupported — numbers, ranges, steps, lists only)")
              end
            else
              n = field_num(range_src, names)
              if n.nil?
                raise ArgumentError.new("recurring: bad cron value #{range_src.inspect} (L/W/#/? unsupported — numbers, ranges, steps, lists only)")
              end
              lo = hi = n
            end
          end
          unless lo >= min && hi <= max && lo <= hi
            raise ArgumentError.new("recurring: cron value out of range #{range_src.inspect} (expected #{min}..#{max})")
          end
          v = lo
          while v <= hi
            values << (sunday_seven && v == 7 ? 0 : v)
            v += step.not_nil!
          end
        end
        raise ArgumentError.new("recurring: empty cron field") if values.empty?
        values
      end

      private def self.field_num(token : String, names : Hash(String, Int32)?) : Int32?
        if names && (mapped = names[token.upcase]?)
          return mapped
        end
        token.to_i?
      end
    end

    abstract class Schedule
      abstract def next_after(after : Time) : Time

      # Due time of a freshly registered (or rescheduled) entry.
      abstract def first_due(now : Time) : Time

      # Identifies the schedule in the database store: a changed key
      # reschedules the entry instead of reusing the stored due time.
      abstract def key : String

      abstract def description : String
    end

    # Fixed cadence. First fire is one interval after registration
    # (no immediate run); missed ticks collapse to one catch-up run.
    class Interval < Schedule
      getter span : Time::Span

      def initialize(@span : Time::Span)
        raise ArgumentError.new("recurring: interval must be positive") if @span <= Time::Span.zero
      end

      def next_after(after : Time) : Time
        after + @span
      end

      def first_due(now : Time) : Time
        now + @span
      end

      def key : String
        "every:#{@span.total_milliseconds.to_i64}ms"
      end

      def description : String
        "every #{@span}"
      end
    end

    # Wall-clock cron schedule evaluated in `location` (UTC unless the
    # entry names a zone). Registration is due for the current minute
    # when it matches, so a matching minute fires on the first tick.
    class Cron < Schedule
      getter expr : CronExpr
      getter source : String
      getter location : Time::Location

      # `source` may end with an IANA zone (`"0 3 * * * America/Sao_Paulo"`);
      # it must agree with `location` when both are given.
      def initialize(source : String, location : Time::Location? = nil)
        parts = source.split
        if parts.size == 6
          zone = Recurring.location(parts.pop)
          if location && location.name != zone.name
            raise ArgumentError.new("recurring: cron #{source.inspect} names #{zone.name} but time_zone: is #{location.name}")
          end
          location = zone
        end
        @source = parts.join(" ")
        @location = location || Time::Location::UTC
        @expr = CronExpr.parse(@source)
      end

      def next_after(after : Time) : Time
        @expr.next_after(after, @location)
      end

      def first_due(now : Time) : Time
        next_after(now - 1.minute)
      end

      def key : String
        "cron:#{@source}@#{@location.name}"
      end

      def description : String
        @location.name == "UTC" ? @source : "#{@source} (#{@location.name})"
      end
    end

    class Entry
      getter name : String
      getter schedule : Schedule
      getter block : Proc(Nil)
      property last_run : Time?
      property next_due : Time
      property last_status : String?
      property last_error : String?
      property last_finished : Time?
      property? synced : Bool = false

      def initialize(@name : String, @schedule : Schedule, @block : Proc(Nil), @next_due : Time)
      end

      def time_zone : Time::Location
        s = @schedule
        s.is_a?(Cron) ? s.location : Time::Location::UTC
      end
    end

    # One execution of an entry, from the run log. `status` is
    # `"running"`, `"succeeded"`, `"failed"` or `"abandoned"` (the process
    # died mid-run and a later fire took over).
    struct Run
      getter id : String
      getter name : String
      getter scheduled_at : Time?
      getter started_at : Time
      getter finished_at : Time?
      getter status : String
      getter error : String?
      getter host : String?

      def initialize(@id : String, @name : String, @scheduled_at : Time?, @started_at : Time,
                     @finished_at : Time? = nil, @status : String = "running",
                     @error : String? = nil, @host : String? = nil)
      end

      def duration : Time::Span?
        @finished_at.try { |f| f - @started_at }
      end

      def finish(at : Time, error : String?) : Run
        Run.new(@id, @name, @scheduled_at, @started_at, at, error ? "failed" : "succeeded", error, @host)
      end
    end

    # Current state of one recurring task, as the dashboard shows it.
    # In the database store this reflects every replica.
    struct TaskStatus
      getter name : String
      getter schedule : String
      getter next_due : Time?
      getter last_run : Time?
      getter last_status : String?
      getter last_error : String?
      getter last_finished : Time?
      getter running : Bool

      def initialize(@name : String, @schedule : String, @next_due : Time?, @last_run : Time?,
                     @last_status : String?, @last_error : String?, @last_finished : Time?, @running : Bool)
      end
    end

    STORES = {:memory, :db}

    @@entries : Hash(String, Entry)? = nil
    @@inflight : Set(String)? = nil
    @@mutex = Mutex.new
    @@running : Bool? = nil
    @@cache_dedup : Bool? = nil
    @@dedup_ttl : Time::Span? = nil
    @@time_zone : Time::Location? = nil
    @@store : Symbol? = nil
    @@memory_runs : Array(Run)? = nil
    @@memory_run_limit : Int32? = nil
    @@stop_channel : Channel(Nil)? = nil

    private def self.entries_map : Hash(String, Entry)
      @@entries ||= {} of String => Entry
    end

    private def self.inflight_set : Set(String)
      @@inflight ||= Set(String).new
    end

    private def self.memory_runs_list : Array(Run)
      @@memory_runs ||= [] of Run
    end

    private def self.dedup_ttl_raw : Time::Span
      @@dedup_ttl || DEFAULT_DEDUP_TTL
    end

    private def self.time_zone_raw : Time::Location
      @@time_zone || Time::Location::UTC
    end

    private def self.store_raw : Symbol
      @@store || :memory
    end

    private def self.memory_run_limit_raw : Int32
      @@memory_run_limit || DEFAULT_MEMORY_RUNS
    end

    # Fixed-cadence entry. `name` must be unique (else `ArgumentError`).
    def self.every(span : Time::Span, name : String, &block : ->) : Entry
      register(name, Interval.new(span), &block)
    end

    # Cron entry (`"*/5 * * * *"`). The expression is evaluated in
    # `time_zone:` (an IANA name or a `Time::Location`), in a zone named
    # as a sixth field (`"0 3 * * * America/Sao_Paulo"`), or else in
    # `Recurring.time_zone` (UTC by default). Raises `ArgumentError` on
    # bad syntax, an unknown zone, or an expression with no match in ~4
    # years (e.g. Feb 30).
    def self.cron(expr : String, name : String, time_zone : String | Time::Location | Nil = nil, &block : ->) : Entry
      register(name, Cron.new(expr, schedule_location(expr, time_zone)), &block)
    end

    # Daily entry at a wall-clock time: `daily("03:00", "etl")` or
    # `daily("03:00 America/Sao_Paulo", "etl")`. Same as the matching
    # `cron("0 3 * * *", ...)`.
    def self.daily(at : String, name : String, time_zone : String | Time::Location | Nil = nil, &block : ->) : Entry
      cron(daily_expr(at), name, time_zone, &block)
    end

    # Monthly entry at a wall-clock time on day *day* (`1..28`, or `:last`
    # for the last day of each month): `monthly("03:00", "billing", day: 1)`
    # or `monthly("03:00 America/Sao_Paulo", "billing", day: 15, time_zone: ...)`.
    # Same as the matching cron expression for numbered days.
    def self.monthly(at : String, name : String, day : Int | Symbol = 1,
                     time_zone : String | Time::Location | Nil = nil, &block : ->) : Entry
      case day
      when Int
        unless 1 <= day <= 28
          raise ArgumentError.new("recurring: monthly day must be 1..28 or :last (got #{day})")
        end
        cron(monthly_expr(at, day.to_i32), name, time_zone, &block)
      when Symbol
        unless day == :last
          raise ArgumentError.new("recurring: monthly day must be 1..28 or :last (got #{day.inspect})")
        end
        expr = daily_expr(at)
        register(name, MonthlyLast.new(expr, schedule_location(expr, time_zone)), &block)
      else
        raise ArgumentError.new("recurring: monthly day must be 1..28 or :last (got #{day.inspect})")
      end
    end

    # `monthly` schedule for `day: :last`: a daily cron that skips ahead
    # until the occurrence falls on the month's last day.
    class MonthlyLast < Cron
      def next_after(after : Time) : Time
        t = after
        loop do
          candidate = super(t)
          local = candidate.in(@location)
          return candidate if local.day == Time.days_in_month(local.year, local.month)
          t = candidate
        end
      end

      def key : String
        "cron:last:#{@source}@#{@location.name}"
      end

      def description : String
        base = "last day of month at #{@source}"
        @location.name == "UTC" ? base : "#{base} (#{@location.name})"
      end
    end

    # `"03:00 America/Sao_Paulo"` with day 1 → `"0 3 1 * * America/Sao_Paulo"`.
    def self.monthly_expr(at : String, day : Int32 = 1) : String
      unless 1 <= day <= 28
        raise ArgumentError.new("recurring: monthly day must be 1..28 or :last (got #{day})")
      end
      parts = daily_expr(at).split
      parts[2] = day.to_s
      parts.join(" ")
    end

    # Keeps the time partitions of `table` (made with `create_table ...,
    # partition_by: {range: :column}`) created ahead of time: registers a
    # cron entry, `"partitions:<table>"` by default, that runs
    # `Record.create_time_partitions(table, every:, ahead:)`. Periods and
    # the cron schedule use `time_zone` (UTC by default). Create the first
    # partitions in the migration as well, since the entry only fires on
    # its schedule:
    #
    # ```
    # Saci::Recurring.maintain_partitions(:readings, every: :month, ahead: 3)
    # ```
    def self.maintain_partitions(table : String | Symbol, *, every period : Symbol = :month, ahead : Int32 = 3,
                                 cron expr : String = "0 0 * * *", time_zone : String | Time::Location | Nil = nil,
                                 name : String? = nil, db : DB::Database? = nil) : Entry
      unless Record::TIME_PARTITION_PERIODS.includes?(period)
        raise ArgumentError.new("recurring: partition period must be one of #{Record::TIME_PARTITION_PERIODS.join(", ")} (got #{period.inspect})")
      end
      zone = time_zone.try { |tz| location(tz) }
      boundaries = zone || Time::Location::UTC
      cron(expr, name || "partitions:#{table}", zone) do
        target = db || Record.connection
        Record.create_time_partitions(table, every: period, ahead: ahead, time_zone: boundaries, db: target)
        nil
      end
    end

    # `"03:00 America/Sao_Paulo"` → `"0 3 * * * America/Sao_Paulo"`.
    def self.daily_expr(at : String) : String
      parts = at.split
      unless (parts.size == 1 || parts.size == 2) && (m = parts[0].match(/\A(\d{1,2}):(\d{2})\z/))
        raise ArgumentError.new("recurring: daily time must look like \"03:00\" or \"03:00 America/Sao_Paulo\" (got #{at.inspect})")
      end
      hour, minute = m[1].to_i, m[2].to_i
      unless hour < 24 && minute < 60
        raise ArgumentError.new("recurring: daily time out of range #{at.inspect}")
      end
      (["#{minute} #{hour} * * *"] + parts[1..]).join(" ")
    end

    # Next time strictly after `after` matching `expr`, in `time_zone`
    # (or a zone named in `expr`); UTC by default.
    def self.next_after(expr : String, after : Time, time_zone : String | Time::Location | Nil = nil) : Time
      Cron.new(expr, time_zone.try { |tz| location(tz) }).next_after(after)
    end

    # Loads an IANA zone (`"America/Sao_Paulo"`, `"UTC"`). Raises
    # `ArgumentError` for unknown names.
    def self.location(zone : String | Time::Location) : Time::Location
      return zone if zone.is_a?(Time::Location)
      return Time::Location::UTC if zone == "UTC" || zone == "Etc/UTC"
      Time::Location.load(zone)
    rescue ex : Time::Location::InvalidLocationNameError | Time::Location::InvalidTZDataError | File::NotFoundError
      raise ArgumentError.new("recurring: unknown time zone #{zone.inspect}")
    end

    # Default zone for cron entries registered without one.
    def self.time_zone : Time::Location
      @@mutex.synchronize { time_zone_raw }
    end

    def self.time_zone=(zone : String | Time::Location) : Nil
      loc = location(zone)
      @@mutex.synchronize { @@time_zone = loc }
    end

    # Where schedule state and the run log live: `:memory` (default, one
    # process) or `:db` (see `Recurring::Db`).
    def self.store : Symbol
      @@mutex.synchronize { store_raw }
    end

    def self.store=(value : Symbol) : Nil
      unless STORES.includes?(value)
        raise ArgumentError.new("recurring: unknown store #{value.inspect} (expected :memory or :db)")
      end
      @@mutex.synchronize do
        @@store = value
        entries_map.each_value { |e| e.synced = false }
      end
    end

    # One-call setup for the database store:
    #
    # ```
    # Saci::Recurring.configure(store: :db, run_retention: 90.days)
    # ```
    #
    # `db:` defaults to the primary database; `lock_timeout:` and
    # `run_retention:` are described on `Recurring::Db`. Options left out
    # keep their current value.
    def self.configure(store : Symbol? = nil, db : DB::Database? = nil,
                       lock_timeout : Time::Span? = nil, run_retention : Time::Span? = nil,
                       time_zone : String | Time::Location | Nil = nil) : Nil
      Db.db = db if db
      Db.lock_timeout = lock_timeout if lock_timeout
      Db.run_retention = run_retention if run_retention
      self.time_zone = time_zone if time_zone
      self.store = store if store
    end

    def self.entries : Array(Entry)
      @@mutex.synchronize { entries_map.values.dup }
    end

    def self.find(name : String) : Entry?
      @@mutex.synchronize { entries_map[name]? }
    end

    def self.size : Int32
      @@mutex.synchronize { entries_map.size }
    end

    # Removes `name`. Returns false when missing.
    def self.remove(name : String) : Bool
      @@mutex.synchronize do
        return false unless entries_map.has_key?(name)
        entries_map.delete(name)
        true
      end
    end

    # Drops all entries and in-flight marks (keeps loop/dedup settings).
    def self.clear : Nil
      @@mutex.synchronize do
        entries_map.clear
        inflight_set.clear
      end
    end

    # Spec isolation: stops the loop, clears entries and the in-memory run
    # log, and resets dedup, time zone and store options.
    def self.reset! : Nil
      channel = @@mutex.synchronize do
        @@running = false
        ch = @@stop_channel
        @@stop_channel = nil
        entries_map.clear
        inflight_set.clear
        @@cache_dedup = false
        @@dedup_ttl = nil
        @@time_zone = nil
        @@store = nil
        memory_runs_list.clear
        @@memory_run_limit = nil
        ch
      end
      signal_stop(channel)
      Db.reset!
    end

    def self.cache_dedup : Bool
      @@mutex.synchronize { @@cache_dedup || false }
    end

    def self.cache_dedup=(value : Bool) : Nil
      @@mutex.synchronize { @@cache_dedup = value }
    end

    def self.dedup_ttl : Time::Span
      @@mutex.synchronize { dedup_ttl_raw }
    end

    def self.dedup_ttl=(ttl : Time::Span) : Nil
      @@mutex.synchronize { @@dedup_ttl = ttl }
    end

    # Runs kept by the in-memory store (oldest dropped first).
    def self.memory_run_limit : Int32
      @@mutex.synchronize { memory_run_limit_raw }
    end

    def self.memory_run_limit=(limit : Int32) : Nil
      @@mutex.synchronize do
        @@memory_run_limit = limit
        trim_memory_runs
      end
    end

    def self.running? : Bool
      @@mutex.synchronize { @@running || false }
    end

    # Fires every entry with `next_due <= now` (default `Time.utc`),
    # inline. Returns the number fired. A fire advances `next_due` past
    # now first (missed ticks collapse to ONE catch-up run), skips while
    # its key is already running (single-flight), and reports block
    # errors through `Saci::Job.report_error` without failing the tick.
    # Every fire is recorded in the run log.
    #
    # With the `:db` store the due slot is claimed in the database first
    # (see `Recurring::Db`), so across any number of replicas each slot
    # runs once; a replica that loses the claim picks up the new due time
    # and skips.
    def self.run_due(now : Time = Time.utc) : Int32
      db_store = store == :db
      if db_store
        Db.prune_if_due(now)
        @@mutex.synchronize { entries_map.values.reject(&.synced?) }.each do |entry|
          begin
            Db.sync(entry, now)
          rescue ex
            Job.report_error("recurring:#{entry.name}", ex)
          end
        end
      end
      due = @@mutex.synchronize { entries_map.values.select { |e| (!db_store || e.synced?) && e.next_due <= now } }
      fired = 0
      due.each do |entry|
        claimed = @@mutex.synchronize do
          if inflight_set.includes?(entry.name)
            false
          else
            inflight_set << entry.name
            true
          end
        end
        next unless claimed
        begin
          if cache_dedup
            unless cache_claim(entry.name, entry.next_due)
              next
            end
          end
          slot = entry.next_due
          next_due = entry.schedule.next_after(now)
          if db_store
            begin
              next unless Db.claim(entry, slot, next_due, now)
            rescue ex
              Job.report_error("recurring:#{entry.name}", ex)
              next
            end
          end
          entry.last_run = now
          entry.next_due = next_due
          entry.last_status = "running"
          run = start_run(entry, slot, now, db_store)
          error = nil.as(String?)
          begin
            entry.block.call
          rescue ex
            error = "#{ex.class}: #{ex.message}"
            Job.report_error("recurring:#{entry.name}", ex)
          end
          finish_run(entry, run, error, db_store)
          fired += 1
        ensure
          @@mutex.synchronize { inflight_set.delete(entry.name) }
        end
      end
      fired
    end

    # Recent runs, newest first (optionally for one entry). Reads the
    # database run log with the `:db` store, otherwise the in-memory log.
    def self.runs(name : String? = nil, limit : Int32 = 50) : Array(Run)
      return Db.runs(name, limit) if store == :db
      @@mutex.synchronize do
        list = memory_runs_list.reverse
        list = list.select { |r| r.name == name } if name
        list.first(limit)
      end
    end

    # The newest run of `name`, if any.
    def self.last_run(name : String) : Run?
      runs(name, 1).first?
    end

    # Status of every task: registered entries, plus (with the `:db`
    # store) tasks other replicas registered.
    def self.tasks(now : Time = Time.utc) : Array(TaskStatus)
      return Db.tasks(now: now) if store == :db
      entries.sort_by(&.name).map do |e|
        running = @@mutex.synchronize { inflight_set.includes?(e.name) }
        TaskStatus.new(e.name, e.schedule.description, e.next_due, e.last_run, e.last_status, e.last_error, e.last_finished, running)
      end
    end

    # Supervised scheduler loop: `run_due` every `tick` (default 30s).
    # Idempotent while running. The loop never dies on entry errors
    # (`run_due` rescues per entry; a last-resort rescue guards the tick).
    def self.start(tick : Time::Span = DEFAULT_TICK) : Nil
      raise ArgumentError.new("recurring: tick must be positive") if tick <= Time::Span.zero
      stop_channel = Channel(Nil).new(1)
      @@mutex.synchronize do
        return if @@running == true
        @@running = true
        @@stop_channel = stop_channel
      end
      spawn do
        while scheduler_active?(stop_channel)
          begin
            run_due
          rescue ex
            Job.report_error("recurring:scheduler", ex)
          end
          break unless scheduler_active?(stop_channel)
          select
          when stop_channel.receive
            break
          when timeout(tick)
          end
        end
      end
    end

    def self.stop : Nil
      channel = @@mutex.synchronize do
        @@running = false
        ch = @@stop_channel
        @@stop_channel = nil
        ch
      end
      signal_stop(channel)
    end

    private def self.scheduler_active?(channel : Channel(Nil)) : Bool
      @@mutex.synchronize do
        return false unless @@running == true
        current = @@stop_channel
        !current.nil? && current.object_id == channel.object_id
      end
    end

    private def self.signal_stop(channel : Channel(Nil)?) : Nil
      return unless channel
      select
      when channel.send(nil)
      else
      end
    end

    # Multi-replica lease key for (`name`, due-minute slot). Public so
    # specs/ops can inspect the claim left by a fire.
    def self.claim_key(name : String, slot : Time) : String
      "recurring:#{name}:#{Time.utc(slot.year, slot.month, slot.day, slot.hour, slot.minute).to_unix}"
    end

    private def self.schedule_location(expr : String, time_zone : String | Time::Location | Nil) : Time::Location?
      return location(time_zone) if time_zone
      return nil if expr.split.size == 6
      self.time_zone
    end

    private def self.register(name : String, schedule : Schedule, &block : ->) : Entry
      @@mutex.synchronize do
        raise ArgumentError.new("recurring: duplicate entry #{name.inspect}") if entries_map.has_key?(name)
        entry = Entry.new(name, schedule, block, schedule.first_due(Time.utc))
        entries_map[name] = entry
        entry
      end
    end

    private def self.start_run(entry : Entry, slot : Time, now : Time, db_store : Bool) : Run
      run = Run.new(Random::Secure.hex(16), entry.name, slot, now, host: System.hostname)
      if db_store
        begin
          Db.record_start(run)
        rescue ex
          Job.report_error("recurring:#{entry.name}", ex)
        end
      else
        @@mutex.synchronize do
          memory_runs_list << run
          trim_memory_runs
        end
      end
      run
    end

    private def self.finish_run(entry : Entry, run : Run, error : String?, db_store : Bool) : Nil
      finished = run.finish(Time.utc, error)
      entry.last_status = finished.status
      entry.last_error = error
      entry.last_finished = finished.finished_at
      if db_store
        begin
          Db.record_finish(entry, finished)
        rescue ex
          Job.report_error("recurring:#{entry.name}", ex)
        end
      else
        @@mutex.synchronize do
          if idx = memory_runs_list.index { |r| r.id == run.id }
            memory_runs_list[idx] = finished
          end
        end
      end
    end

    private def self.trim_memory_runs : Nil
      runs = memory_runs_list
      excess = runs.size - memory_run_limit_raw
      runs.shift(excess) if excess > 0
    end

    # Best-effort cross-replica claim via Cache (see module docs).
    private def self.cache_claim(name : String, slot : Time) : Bool
      key = claim_key(name, slot)
      ttl = @@mutex.synchronize { dedup_ttl_raw }
      begin
        return false if Cache.exist?(key)
        Cache.write(key, "1", expires_in: ttl)
        true
      rescue
        true
      end
    end
  end
end

require "./recurring_db"
require "./recurring_dashboard"
