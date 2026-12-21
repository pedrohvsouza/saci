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
      Saci::Notifications::Payload{
        "sql"     => sql,
        "adapter" => adapter_of(db).to_s,
        "binds"   => args.size,
      }
    end
  end
end
