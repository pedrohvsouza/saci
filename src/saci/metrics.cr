require "crypto/subtle"

module Saci
  # In-process operational metrics + mountable endpoint (no dependencies).
  #
  # Counters are mutex-guarded and cheap; tracking is a no-op when
  # `Saci::Metrics.enabled = false` (one lock acquisition, no allocation
  # of note). `reset!` restores a blank slate (spec isolation).
  #
  # ```
  # class ApplicationController < Saci::Controller
  #   before_action :metrics_begin
  #   after_action :metrics_record
  #
  #   @metrics_started : Time::Instant? = nil
  #
  #   private def metrics_begin
  #     @metrics_started = Time.instant
  #   end
  #
  #   private def metrics_record
  #     if started = @metrics_started
  #       Saci::Metrics.track_request(
  #         "#{self.class}##{action_name}",
  #         response.status_code,
  #         (Time.instant - started).total_milliseconds)
  #     end
  #   end
  # end
  #
  # # Jobs (decoupled — the framework never calls this itself):
  # Saci::Job.on_error { |_, _| Saci::Metrics.job_failed! }
  # # ...and call `Saci::Metrics.job_ok!` where a job completes.
  #
  # # Cache (same deal — wire around your fetch sites):
  # if hit = Saci::Cache.read("k")
  #   Saci::Metrics.cache_hit!
  # else
  #   Saci::Metrics.cache_miss!
  # end
  #
  # router = Saci::Router.new.draw do |r|
  #   # No auth built-in — mount behind your own admin gate.
  #   r.get "/metrics", Saci::Metrics::Controller, :index
  # end
  # ```
  #
  # The endpoint renders JSON by default and Prometheus text exposition
  # when `?format=prom` or `Accept: text/plain` is sent.
  module Metrics
    @@mutex = Mutex.new
    @@enabled : Bool = true
    @@requests_total : Int64 = 0_i64
    @@status_counts = {} of Int32 => Int64
    @@route_counts = {} of String => Int64
    @@route_durations_ms = {} of String => Float64
    @@jobs_ok : Int64 = 0_i64
    @@jobs_failed : Int64 = 0_i64
    @@cache_hits : Int64 = 0_i64
    @@cache_misses : Int64 = 0_i64

    def self.enabled : Bool
      @@mutex.synchronize { @@enabled }
    end

    def self.enabled=(value : Bool) : Nil
      @@mutex.synchronize { @@enabled = value }
    end

    # Blank slate (counters + `enabled = true`) for spec isolation.
    def self.reset! : Nil
      @@mutex.synchronize do
        @@enabled = true
        @@requests_total = 0_i64
        @@status_counts.clear
        @@route_counts.clear
        @@route_durations_ms.clear
        @@jobs_ok = 0_i64
        @@jobs_failed = 0_i64
        @@cache_hits = 0_i64
        @@cache_misses = 0_i64
      end
      reset_diagnostics_settings!
    end

    # Records one request (`route` is `"Controller#action"`). No-op (one
    # lock) when disabled.
    def self.track_request(route : String, status : Int32, elapsed_ms : Float64) : Nil
      @@mutex.synchronize do
        return unless @@enabled
        @@requests_total += 1
        @@status_counts[status] = (@@status_counts[status]? || 0_i64) + 1
        @@route_counts[route] = (@@route_counts[route]? || 0_i64) + 1
        @@route_durations_ms[route] = (@@route_durations_ms[route]? || 0.0) + elapsed_ms
      end
    end

    # Timing helper for non-controller call sites:
    # `Saci::Metrics.time("Worker#run") { work }`.
    def self.time(route : String, status : Int32 = 200, & : -> T) : T forall T
      started = Time.instant
      result = yield
      track_request(route, status, (Time.instant - started).total_milliseconds)
      result
    end

    def self.job_ok! : Nil
      @@mutex.synchronize { @@jobs_ok += 1 if @@enabled }
    end

    def self.job_failed! : Nil
      @@mutex.synchronize { @@jobs_failed += 1 if @@enabled }
    end

    def self.cache_hit! : Nil
      @@mutex.synchronize { @@cache_hits += 1 if @@enabled }
    end

    def self.cache_miss! : Nil
      @@mutex.synchronize { @@cache_misses += 1 if @@enabled }
    end

    def self.requests_total : Int64
      @@mutex.synchronize { @@requests_total }
    end

    def self.status_counts : Hash(Int32, Int64)
      @@mutex.synchronize { @@status_counts.dup }
    end

    def self.route_counts : Hash(String, Int64)
      @@mutex.synchronize { @@route_counts.dup }
    end

    # Mean tracked duration per route (`nil` when untracked).
    def self.route_avg_ms(route : String) : Float64?
      @@mutex.synchronize do
        count = @@route_counts[route]?
        total = @@route_durations_ms[route]?
        count && total ? total / count : nil
      end
    end

    def self.jobs_ok : Int64
      @@mutex.synchronize { @@jobs_ok }
    end

    def self.jobs_failed : Int64
      @@mutex.synchronize { @@jobs_failed }
    end

    def self.cache_hits : Int64
      @@mutex.synchronize { @@cache_hits }
    end

    def self.cache_misses : Int64
      @@mutex.synchronize { @@cache_misses }
    end

    # Best-effort database gauges. Never raises: `nil` when unavailable
    # (no connection, missing queue tables, unsupported adapter, ...).
    # Pending/dead come from the durable job tables; size is the SQLite
    # file bytes, `pg_database_size` on PostgreSQL, or summed table bytes
    # on MySQL.
    def self.db_info : NamedTuple(pending: Int64?, dead: Int64?, size_bytes: Int64?)
      pending = (Job::Db.pending_count rescue nil)
      dead = (Job::Db.dead_count rescue nil)
      size = (database_size_bytes rescue nil)
      {pending: pending, dead: dead, size_bytes: size}
    end

    private def self.database_size_bytes : Int64?
      db = Record.connection
      case Record.adapter_of(db)
      when :sqlite
        sqlite_file_size(db)
      when :postgres
        case v = Record.scalar_compat(db, "SELECT pg_database_size(current_database())")
        when Int64 then v
        when Int32 then v.to_i64
        else            nil
        end
      when :mysql
        case v = Record.scalar_compat(db,
          "SELECT COALESCE(SUM(data_length + index_length), 0) " \
          "FROM information_schema.tables WHERE table_schema = DATABASE()")
        when Int64   then v
        when Int32   then v.to_i64
        when UInt64  then v.to_i64
        when Float64 then v.to_i64
        else              nil
        end
      else
        nil
      end
    rescue
      nil
    end

    private def self.sqlite_file_size(db : DB::Database | DB::Connection) : Int64?
      file = nil.as(String?)
      Record.query_compat(db, "PRAGMA database_list") do |rs|
        rs.each do
          rs.read(Int64)
          rs.read(String)
          path = rs.read(String)
          file ||= path unless path.empty?
        end
      end
      file.try { |path| File.size(path) }
    rescue
      nil
    end

    # Full snapshot rendered by the endpoint (JSON).
    def self.snapshot_json : String
      info = db_info
      JSON.build do |json|
        json.object do
          json.field "enabled", enabled
          json.field "requests" do
            json.object do
              json.field "total", requests_total
              json.field "by_status" do
                json.object do
                  status_counts.each do |status, count|
                    json.field status.to_s, count
                  end
                end
              end
              json.field "routes" do
                json.object do
                  route_counts.each do |route, count|
                    json.field route do
                      json.object do
                        json.field "count", count
                        json.field "avg_ms", route_avg_ms(route)
                      end
                    end
                  end
                end
              end
            end
          end
          json.field "jobs" do
            json.object do
              json.field "ok", jobs_ok
              json.field "failed", jobs_failed
              json.field "pending", info[:pending]
              json.field "dead", info[:dead]
            end
          end
          json.field "cache" do
            json.object do
              json.field "hits", cache_hits
              json.field "misses", cache_misses
            end
          end
          json.field "db" do
            json.object do
              json.field "size_bytes", info[:size_bytes]
            end
          end
        end
      end
    end

    # Prometheus text exposition (`saci_*` series).
    def self.to_prometheus : String
      info = db_info
      String.build do |io|
        io << "# HELP saci_requests_total Total HTTP requests tracked.\n"
        io << "# TYPE saci_requests_total counter\n"
        io << "saci_requests_total " << requests_total << "\n"
        io << "# HELP saci_requests_by_status_total Tracked requests by HTTP status.\n"
        io << "# TYPE saci_requests_by_status_total counter\n"
        status_counts.each do |status, count|
          io << "saci_requests_by_status_total{status=\"" << status << "\"} " << count << "\n"
        end
        io << "# HELP saci_route_requests_total Tracked requests per controller action.\n"
        io << "# TYPE saci_route_requests_total counter\n"
        route_counts.each do |route, count|
          io << "saci_route_requests_total{route=\"" << prom_label(route) << "\"} " << count << "\n"
        end
        io << "# HELP saci_request_duration_ms_sum Total tracked request time per controller action.\n"
        io << "# TYPE saci_request_duration_ms_sum counter\n"
        @@mutex.synchronize { @@route_durations_ms.dup }.each do |route, total|
          io << "saci_request_duration_ms_sum{route=\"" << prom_label(route) << "\"} " << total << "\n"
        end
        io << "# HELP saci_jobs_ok_total Jobs completed without error.\n"
        io << "# TYPE saci_jobs_ok_total counter\n"
        io << "saci_jobs_ok_total " << jobs_ok << "\n"
        io << "# HELP saci_jobs_failed_total Jobs reported through the error hook.\n"
        io << "# TYPE saci_jobs_failed_total counter\n"
        io << "saci_jobs_failed_total " << jobs_failed << "\n"
        io << "# HELP saci_cache_hits_total Cache hits.\n"
        io << "# TYPE saci_cache_hits_total counter\n"
        io << "saci_cache_hits_total " << cache_hits << "\n"
        io << "# HELP saci_cache_misses_total Cache misses.\n"
        io << "# TYPE saci_cache_misses_total counter\n"
        io << "saci_cache_misses_total " << cache_misses << "\n"
        io << "# HELP saci_db_pending_jobs Rows in the durable queue table.\n"
        io << "# TYPE saci_db_pending_jobs gauge\n"
        io << "saci_db_pending_jobs " << (info[:pending] || "NaN") << "\n"
        io << "# HELP saci_db_dead_jobs Rows in the dead-letter table.\n"
        io << "# TYPE saci_db_dead_jobs gauge\n"
        io << "saci_db_dead_jobs " << (info[:dead] || "NaN") << "\n"
        io << "# HELP saci_db_size_bytes Database size in bytes.\n"
        io << "# TYPE saci_db_size_bytes gauge\n"
        io << "saci_db_size_bytes " << (info[:size_bytes] || "NaN") << "\n"
      end
    end

    private def self.prom_label(value : String) : String
      value.gsub(/["\\]/) { |m| "\\#{m}" }
    end

    def self.prometheus_format?(format_param : String?, accept : String?) : Bool
      if f = format_param.try(&.downcase)
        return true if {"prom", "prometheus", "txt", "text"}.includes?(f)
      end
      (accept || "").includes?("text/plain")
    end

    alias PoolStats = NamedTuple(
      open_connections: Int32,
      idle_connections: Int32,
      in_flight_connections: Int32,
      max_connections: Int32,
    )

    @@diagnostics_enabled : Bool? = nil
    @@diagnostics_token : String? = nil
    @@diagnostics_local_only : Bool = true
    @@diagnostics_mutex = Mutex.new

    # Production diagnostics are opt-in and disabled by default.
    def self.diagnostics_enabled? : Bool
      @@diagnostics_mutex.synchronize do
        case value = @@diagnostics_enabled
        when Nil then ENV["SACI_DIAGNOSTICS"]? == "1"
        else          value
        end
      end
    end

    def self.diagnostics_enabled=(value : Bool) : Bool
      @@diagnostics_mutex.synchronize { @@diagnostics_enabled = value }
      value
    end

    def self.diagnostics_token : String?
      @@diagnostics_mutex.synchronize do
        raw = @@diagnostics_token
        raw = ENV["SACI_DIAGNOSTICS_TOKEN"]? if raw.nil?
        raw = raw.try(&.strip)
        raw.nil? || raw.empty? ? nil : raw
      end
    end

    def self.diagnostics_token=(value : String?) : Nil
      @@diagnostics_mutex.synchronize { @@diagnostics_token = value }
    end

    def self.diagnostics_local_only : Bool
      @@diagnostics_mutex.synchronize { @@diagnostics_local_only }
    end

    def self.diagnostics_local_only=(value : Bool) : Nil
      @@diagnostics_mutex.synchronize { @@diagnostics_local_only = value }
    end

    def self.reset_diagnostics_settings! : Nil
      @@diagnostics_mutex.synchronize do
        @@diagnostics_enabled = nil
        @@diagnostics_token = nil
        @@diagnostics_local_only = true
      end
    end

    def self.loopback_address?(address : Socket::Address?) : Bool
      case address
      when Socket::IPAddress
        ip = address.address
        ip == "::1" || ip == "0:0:0:0:0:0:0:1" || ip.starts_with?("127.")
      else
        false
      end
    end

    # A configured token is required when present; otherwise only loopback
    # requests are accepted while `diagnostics_local_only` is true.
    def self.diagnostics_authorized?(context : HTTP::Server::Context) : Bool
      if token = diagnostics_token
        supplied = context.request.headers["X-Saci-Diagnostics-Token"]?
        unless supplied && !supplied.empty?
          supplied = context.request.query_params["token"]?
        end
        return false unless supplied && supplied.bytesize == token.bytesize
        return ::Crypto::Subtle.constant_time_compare(supplied, token)
      end
      return false unless diagnostics_local_only
      loopback_address?(context.remote_address)
    end

    private def self.process_status : Hash(String, Int64)
      result = {} of String => Int64
      begin
        File.each_line("/proc/self/status") do |line|
          key, rest = line.split(':', 2)
          next unless rest
          next unless key == "VmRSS" || key == "VmHWM" || key == "Threads"
          if value = rest.strip.split.first?.try(&.to_i64?)
            result[key] = value
          end
        end
      rescue
      end
      result
    end

    private def self.fiber_count : Int32?
      {% if flag?(:preview_mt) || flag?(:execution_context) %}
        nil
      {% else %}
        begin
          count = 0
          Fiber.each { |_| count += 1 }
          count
        rescue
          nil
        end
      {% end %}
    end

    private def self.db_pool_stats : Hash(String, PoolStats)
      result = {} of String => PoolStats
      names = begin
        Saci::Record.configuration_names
      rescue
        [] of String
      end
      names << "primary" unless names.includes?("primary")
      names.uniq.sort.each do |name|
        begin
          db = Saci::Record.connection_for(name)
          next unless db.is_a?(DB::Database)
          stats = db.pool.stats
          result[name] = {
            open_connections:      stats.open_connections,
            idle_connections:      stats.idle_connections,
            in_flight_connections: stats.in_flight_connections,
            max_connections:       stats.max_connections,
          }
        rescue
        end
      end
      result
    end

    private def self.sql_cache_sizes : Hash(String, Int32)
      sizes = {} of String => Int32
      Saci::Record.models.each do |model|
        size = begin
          model.__saci_sql_cache.size
        rescue
          0
        end
        sizes[model.name] = size
      end
      sizes.to_a.sort { |a, b| b[1] <=> a[1] }.to_h
    end

    private def self.safe_size(& : -> Int32) : Int32?
      yield
    rescue
      nil
    end

    private def self.i18n_translation_count : Int32?
      Saci::I18n.translation_count
    rescue
      nil
    end

    # Snapshot JSON for the opt-in diagnostics endpoint: process RSS/threads,
    # GC heap stats, fiber count (single-thread builds), DB pool stats and the
    # largest in-process caches Saci owns.
    def self.diagnostics_json : String
      process = process_status
      gc = GC.stats
      sql_caches = sql_cache_sizes
      JSON.build do |json|
        json.object do
          json.field "enabled", diagnostics_enabled?
          json.field "process" do
            json.object do
              json.field "pid", Process.pid
              if rss_kb = process["VmRSS"]?
                json.field "rss_kb", rss_kb
                json.field "rss_bytes", rss_kb * 1024
              else
                json.field "rss_kb", nil
                json.field "rss_bytes", nil
              end
              if hwm_kb = process["VmHWM"]?
                json.field "vm_hwm_kb", hwm_kb
                json.field "vm_hwm_bytes", hwm_kb * 1024
              else
                json.field "vm_hwm_kb", nil
                json.field "vm_hwm_bytes", nil
              end
              json.field "threads", process["Threads"]?
            end
          end
          json.field "gc" do
            json.object do
              json.field "heap_size", gc.heap_size
              json.field "free_bytes", gc.free_bytes
              json.field "unmapped_bytes", gc.unmapped_bytes
              json.field "bytes_since_gc", gc.bytes_since_gc
              json.field "total_bytes", gc.total_bytes
            end
          end
          json.field "fibers", fiber_count
          json.field "db" do
            json.object do
              json.field "pools" do
                json.object do
                  db_pool_stats.each do |name, stats|
                    json.field name do
                      json.object do
                        json.field "open_connections", stats[:open_connections]
                        json.field "idle_connections", stats[:idle_connections]
                        json.field "in_flight_connections", stats[:in_flight_connections]
                        json.field "max_connections", stats[:max_connections]
                      end
                    end
                  end
                end
              end
            end
          end
          json.field "caches" do
            json.object do
              json.field "sql" do
                json.object do
                  json.field "models", sql_caches.size
                  json.field "entries", sql_caches.values.sum(0_i64)
                  json.field "by_model" do
                    json.object do
                      sql_caches.each { |name, size| json.field name, size }
                    end
                  end
                end
              end
              json.field "manifests" do
                json.object do
                  json.field "assets", safe_size { Saci::Assets.manifest.size }
                  json.field "vite", safe_size { Saci::Vite.manifest.size }
                  json.field "importmap_pins", safe_size { Saci::Importmap.default.pins.size }
                  json.field "stimulus_controllers", safe_size { Saci::Stimulus.default.stimulus_controllers.size }
                end
              end
              json.field "i18n" do
                json.object do
                  json.field "locales", Saci::I18n.available_locales.size
                  json.field "translations", i18n_translation_count
                end
              end
            end
          end
        end
      end
    end

    # Mountable endpoint (no auth built-in — put it behind an admin gate):
    # `r.get "/metrics", Saci::Metrics::Controller, :index`.
    class Controller < Saci::Controller
      def index
        if Saci::Metrics.prometheus_format?(params["format"]?, request.headers["Accept"]?)
          render text: Saci::Metrics.to_prometheus, content_type: "text/plain; charset=utf-8"
        else
          render text: Saci::Metrics.snapshot_json, content_type: "application/json; charset=utf-8"
        end
      end
    end

    # Opt-in diagnostics endpoint (`diagnostics_enabled = true` or
    # `SACI_DIAGNOSTICS=1`). Mount with:
    # `r.get "/diagnostics", Saci::Metrics::DiagnosticsController, :index`.
    # Disabled by default (404); otherwise token-protected when a token is
    # configured, or loopback-only by default.
    class DiagnosticsController < Saci::Controller
      def index
        unless Saci::Metrics.diagnostics_enabled?
          render text: "Not Found", status: :not_found, content_type: "text/plain; charset=utf-8"
          return
        end
        unless Saci::Metrics.diagnostics_authorized?(context)
          render text: "Forbidden", status: :forbidden, content_type: "text/plain; charset=utf-8"
          return
        end
        render text: Saci::Metrics.diagnostics_json, content_type: "application/json; charset=utf-8"
      end
    end
  end
end
