require "./notifications"
require "./current_attributes"

module Saci
  module Notifications
    @@process_action_subscribers = Atomic(Int32).new(0)
    @@regex_subscribers = Atomic(Int32).new(0)
    @@total_subscribers = Atomic(Int32).new(0)

    # True when at least one subscriber is registered. Checked before
    # building instrumentation payloads on hot paths so the no-observer
    # case stays lock-free and allocation-free.
    def self.any_subscribers? : Bool
      @@total_subscribers.get > 0
    end

    # True when a subscriber can receive `process_action.saci`. Checked before
    # building the request event payload so the common no-observer path does
    # not allocate it.
    def self.process_action_observed? : Bool
      @@process_action_subscribers.get > 0 || @@regex_subscribers.get > 0
    end

    private def self.track_subscription(pattern : String | Regex, delta : Int32) : Nil
      @@total_subscribers.add(delta)
      @@total_subscribers.set(0) if @@total_subscribers.get < 0
      if pattern.is_a?(Regex)
        @@regex_subscribers.add(delta)
        @@regex_subscribers.set(0) if @@regex_subscribers.get < 0
      elsif pattern == "process_action.saci"
        @@process_action_subscribers.add(delta)
        @@process_action_subscribers.set(0) if @@process_action_subscribers.get < 0
      end
    end

    def self.subscribe(pattern : String | Regex, &block : Event ->) : Subscription
      track_subscription(pattern, 1)
      begin
        previous_def(pattern) { |event| block.call(event) }
      rescue ex
        track_subscription(pattern, -1)
        raise ex
      end
    end

    def self.unsubscribe(subscription : Subscription) : Bool
      removed = previous_def
      track_subscription(subscription.pattern, -1) if removed
      removed
    end

    def self.unsubscribe_all : Nil
      previous_def
      @@process_action_subscribers.set(0)
      @@regex_subscribers.set(0)
      @@total_subscribers.set(0)
    end
  end
end

# Framework instrumentation hooks. This file reopens framework classes so it
# must be required after `saci` itself (the coordinator adds it at the end of
# `src/saci.cr`; specs require it explicitly).
#
# Events are published manually (rather than through `Notifications.instrument`)
# around `previous_def` calls to keep Crystal's method-reopening machinery
# simple and predictable.
module Saci
  class Router
    # Wraps controller dispatch with:
    # * `process_action.saci` notifications (controller class + action),
    # * request-scoped `Current` attributes,
    # * an optional per-request zone (`X-Time-Zone` header or `time_zone`
    #   param), which is restored after the action.
    private def dispatch(controller : Controller.class, action : Symbol, ctx : HTTP::Server::Context, params : Params) : Nil
      observed = Saci::Notifications.process_action_observed?
      request = ctx.request
      request_id = request.headers["X-Request-Id"]?
      zone_name = request.headers["X-Time-Zone"]? || params["time_zone"]?
      zone = zone_name ? Saci::TimeZone.find?(zone_name) : nil

      payload : Saci::Notifications::Payload? = nil
      started : Time::Instant? = nil
      if observed
        payload = Saci::Notifications::Payload{
          "controller" => controller.name,
          "action"     => action.to_s,
          "method"     => request.method,
          "path"       => request.path || "/",
        }
        started = Time.instant
      end

      Saci::Current.reset
      Saci::Current.request = ctx
      Saci::Current.request_id = request_id if request_id
      Saci::Current.locale = Saci::I18n.locale
      Saci::Current.time_zone = zone.name if zone

      begin
        Saci::UnitOfWork.run_request(controller.name, action) do
          if zone
            Saci::TimeZone.with_zone(zone) { previous_def }
          else
            previous_def
          end
        end
      rescue ex
        if p = payload
          p["exception"] = ex.class.name
          p["exception_message"] = ex.message
        end
        raise ex
      ensure
        if p = payload
          Saci::Notifications.publish("process_action.saci", p, (Time.instant - started.not_nil!).total_milliseconds)
        end
        Saci::Current.reset
      end
    end
  end

  module Job
    # `perform.saci` / `enqueue.saci` (Active Job style names with the Saci
    # suffix). Payload includes the job class and queue.
    def self.enqueue(job_class : Base.class, payload_json : String,
                     wait : Time::Span? = nil, queue : String? = nil,
                     priority : Int32? = nil, wait_until : Time? = nil,
                     batch_id : String? = nil, unique_mode : Symbol? = nil,
                     unique_key : String? = nil) : Bool
      unless Saci::Notifications.any_subscribers? && Saci::Notifications.subscribed?("enqueue.saci")
        return previous_def(job_class, payload_json, wait, queue, priority, wait_until,
          batch_id, unique_mode, unique_key)
      end
      started = Time.instant
      payload = Saci::Notifications::Payload{
        "job"   => job_class.name,
        "queue" => job_class.queue_name,
      }
      begin
        previous_def(job_class, payload_json, wait, queue, priority, wait_until,
          batch_id, unique_mode, unique_key)
      ensure
        Saci::Notifications.publish("enqueue.saci", payload, (Time.instant - started).total_milliseconds)
      end
    end

    # `perform.saci` is published through the job observer hook (calls inside
    # `job.cr` bind before reopens, so a `previous_def` override would miss
    # inline executions).
    Saci::Job.add_perform_observer ->(job_class : Base.class, payload_json : String, attempt : Int32) do
      return nil unless Saci::Notifications.any_subscribers? && Saci::Notifications.subscribed?("perform.saci")
      Saci::Notifications.publish("perform.saci", Saci::Notifications::Payload{
        "job"     => job_class.name,
        "queue"   => job_class.queue_name,
        "attempt" => attempt,
      }, 0.0)
      nil
    end
  end

  module Mailer
    class Mail
      # `deliver.saci` wraps actual delivery; `deliver_later` goes through the
      # job adapter and therefore emits `enqueue.saci`/`perform.saci` too.
      def deliver_now : Nil
        started = Time.instant
        payload = Saci::Notifications::Payload{
          "mailer"  => "Saci::Mailer::Mail",
          "to"      => @to.join(","),
          "from"    => @from,
          "subject" => @subject,
        }
        begin
          previous_def
        rescue ex
          payload["exception"] = ex.class.name
          payload["exception_message"] = ex.message
          raise ex
        ensure
          Saci::Notifications.publish("deliver.saci", payload, (Time.instant - started).total_milliseconds)
        end
      end
    end
  end

  module Record
    # `sql.saci` events around writes and reads. `exec_compat`/`query_compat`
    # are the single placeholders-normalizing choke points, so wrapping them
    # covers the ORM without touching every call site.
    def self.exec_compat(db : DB::Database | DB::Connection, sql : String, args : Array(Value) = [] of Value) : DB::ExecResult
      started = Time.instant
      begin
        result = previous_def
        if Saci::Notifications.subscribed?("sql.saci")
          Saci::Notifications.publish_owned("sql.saci", sql_payload(db, sql, args), (Time.instant - started).total_milliseconds)
        end
        result
      rescue ex
        if Saci::Notifications.subscribed?("sql.saci")
          Saci::Notifications.publish_owned("sql.saci", sql_payload(db, sql, args), (Time.instant - started).total_milliseconds)
        end
        raise ex
      end
    end

    def self.query_compat(db : DB::Database | DB::Connection, sql : String, args : Array(Value) = [] of Value, &block : DB::ResultSet ->) : Nil
      started = Time.instant
      begin
        previous_def(db, sql, args) { |rs| block.call(rs) }
      ensure
        if Saci::Notifications.subscribed?("sql.saci")
          Saci::Notifications.publish_owned("sql.saci", sql_payload(db, sql, args), (Time.instant - started).total_milliseconds)
        end
      end
    end

    def self.copy_in_compat(db : DB::Database | DB::Connection, sql : String, &block : IO ->) : Int64
      started = Time.instant
      begin
        previous_def(db, sql) { |io| block.call(io) }
      ensure
        if Saci::Notifications.subscribed?("sql.saci")
          Saci::Notifications.publish_owned("sql.saci", Saci::Notifications::Payload{
            "sql"     => sql,
            "adapter" => adapter_of(db).to_s,
            "binds"   => 0,
          }, (Time.instant - started).total_milliseconds)
        end
      end
    end

    private def self.sql_payload(db : DB::Database | DB::Connection, sql : String, args : Array(Value)) : Saci::Notifications::Payload
      payload = Saci::Notifications::Payload{
        "sql"     => sql,
        "adapter" => adapter_of(db).to_s,
        "binds"   => args.size,
      }
      if !args.empty? && Saci.log_query_binds?
        payload["logged_sql"] = interpolate_sql_binds(sql, args)
      end
      payload
    end

    MAX_LOG_BIND_BYTES = 1024

    # Replaces `?` and `$N` placeholders outside SQL strings and comments with
    # readable SQL literals for development query logging. The database always
    # executes the parameterized statement; this string is for logs only.
    def self.interpolate_sql_binds(sql : String, args : Array(Value)) : String
      return sql if args.empty?
      bytes = sql.to_slice
      size = bytes.size
      pos = 0
      String.build(size + args.size * 12) do |io|
        i = 0
        while i < size
          b = bytes[i]
          if b == 39_u8 # single-quoted string literal
            io.write_byte(b)
            i += 1
            while i < size
              c = bytes[i]
              io.write_byte(c)
              i += 1
              if c == 39_u8
                if i < size && bytes[i] == 39_u8
                  io.write_byte(39_u8)
                  i += 1
                else
                  break
                end
              end
            end
          elsif b == 34_u8 # double-quoted identifier
            io.write_byte(b)
            i += 1
            while i < size
              c = bytes[i]
              io.write_byte(c)
              i += 1
              if c == 34_u8
                if i < size && bytes[i] == 34_u8
                  io.write_byte(34_u8)
                  i += 1
                else
                  break
                end
              end
            end
          elsif b == 45_u8 && i + 1 < size && bytes[i + 1] == 45_u8 # "--" line comment
            while i < size
              c = bytes[i]
              io.write_byte(c)
              i += 1
              break if c == 10_u8
            end
          elsif b == 47_u8 && i + 1 < size && bytes[i + 1] == 42_u8 # "/*" block comment
            io.write_byte(47_u8)
            io.write_byte(42_u8)
            i += 2
            while i < size
              c = bytes[i]
              io.write_byte(c)
              i += 1
              if c == 42_u8 && i < size && bytes[i] == 47_u8
                io.write_byte(47_u8)
                i += 1
                break
              end
            end
          elsif b == 36_u8 && i + 1 < size && bytes[i + 1] == 36_u8 # "$$" dollar-quoted string
            io.write_byte(36_u8)
            io.write_byte(36_u8)
            i += 2
            while i < size
              c = bytes[i]
              io.write_byte(c)
              i += 1
              if c == 36_u8 && i < size && bytes[i] == 36_u8
                io.write_byte(36_u8)
                i += 1
                break
              end
            end
          elsif b == 63_u8 # '?'
            nxt = i + 1 < size ? bytes[i + 1] : 0_u8
            if nxt == 63_u8 || nxt == 124_u8 || nxt == 38_u8 # ??, ?|, ?& JSONB operators
              io.write_byte(63_u8)
              io.write_byte(nxt)
              i += 2
            elsif pos < args.size
              format_sql_bind(io, args[pos])
              pos += 1
              i += 1
            else
              io.write_byte(63_u8)
              i += 1
            end
          elsif b == 36_u8 && i + 1 < size && bytes[i + 1] >= 49_u8 && bytes[i + 1] <= 57_u8 # '$1'..'$N'
            j = i + 1
            idx = 0
            while j < size && bytes[j] >= 48_u8 && bytes[j] <= 57_u8
              idx = idx * 10 + (bytes[j] - 48_u8)
              j += 1
            end
            if idx >= 1 && idx <= args.size && !(j < size && sql_ident_byte?(bytes[j]))
              format_sql_bind(io, args[idx - 1])
              i = j
            else
              io.write(bytes[i, j - i])
              i = j
            end
          else
            io.write_byte(b)
            i += 1
          end
        end
      end
    end

    private def self.sql_ident_byte?(b : UInt8) : Bool
      (b >= 65_u8 && b <= 90_u8) || (b >= 97_u8 && b <= 122_u8) || b == 95_u8 || b == 36_u8
    end

    private def self.format_sql_bind(io : IO, value : Value) : Nil
      case value
      when Nil
        io << "NULL"
      when Bool
        io << (value ? "TRUE" : "FALSE")
      when Int16, Int32, Int64, Float32, Float64, BigDecimal
        io << value
      when String
        write_sql_string_bind(io, value)
      when UUID
        io << '\'' << value << '\''
      when Time
        io << '\'' << value << '\''
      when Bytes
        if value.size <= 32
          io << "'\\x" << value.hexstring << '\''
        else
          io << "'<" << value.size << " bytes>'"
        end
      when Array(String)
        io << "ARRAY["
        value.each_with_index do |item, idx|
          io << ", " if idx > 0
          write_sql_string_bind(io, item)
        end
        io << ']'
      when Array(Int32), Array(Int64), Array(Float64)
        io << "ARRAY["
        value.each_with_index do |item, idx|
          io << ", " if idx > 0
          io << item
        end
        io << ']'
      when Hash(String, String)
        write_sql_string_bind(io, value.to_json)
      else
        write_sql_string_bind(io, value.to_s)
      end
    end

    private def self.write_sql_string_bind(io : IO, text : String) : Nil
      io << '\''
      if text.bytesize > MAX_LOG_BIND_BYTES
        written = 0
        text.each_char do |ch|
          break if written >= 512
          write_escaped_sql_char(io, ch)
          written += ch.bytesize
        end
        io << "... (" << text.bytesize << " bytes)"
      else
        text.each_char { |ch| write_escaped_sql_char(io, ch) }
      end
      io << '\''
    end

    private def self.write_escaped_sql_char(io : IO, ch : Char) : Nil
      case ch
      when '\'' then io << "''"
      when '\n' then io << "\\n"
      when '\r' then io << "\\r"
      else           io << ch
      end
    end
  end
end
