module Saci
  module Job
    # MissionControl-lite job dashboard (read-only stats + dead-letter ops).
    #
    # ```
    # router = Saci::Router.new.draw do |r|
    #   r.get "/saci/jobs", Saci::Job::DashboardController, :index
    #   r.get "/saci/jobs/dead", Saci::Job::DashboardController, :dead
    #   r.post "/saci/jobs/dead/:id/retry", Saci::Job::DashboardController, :retry_dead
    #   r.post "/saci/jobs/dead/:id/drop", Saci::Job::DashboardController, :drop_dead
    #   r.get "/saci/jobs/recurring", Saci::Job::DashboardController, :recurring
    # end
    # ```
    #
    # Enabled by default outside production (`Dashboard.enabled = Saci.env
    # != "production"`); every action 404s when disabled. No auth is
    # built-in — mount behind an admin gate if you enable it outside
    # development (same contract as `Saci::Mailer::Preview`).
    #
    # Built only on public API (`pending_count`/`dead_count`/`dead_jobs`/
    # `retry_dead`/`drop_dead` of `Job::Db` or `Job::Redis`, plus a
    # class/queue breakdown — no new tables). Works with the `:db` and
    # `:redis` adapters; any other adapter renders an empty state (never a
    # 500). Every page also lists the `Saci::Recurring` tasks (schedule,
    # last run and its status, next due time); `recurring` shows their run
    # log, filtered by `?name=`. Those work with any queue adapter.
    module Dashboard
      @@mutex = Mutex.new
      @@enabled_override : Bool? = nil

      # Live env-derived default (`Saci.env != "production"`) unless
      # overridden; assign explicitly to force on/off.
      def self.enabled : Bool
        @@mutex.synchronize do
          override = @@enabled_override
          override.nil? ? Saci.env != "production" : override
        end
      end

      def self.enabled=(value : Bool) : Nil
        @@mutex.synchronize { @@enabled_override = value }
      end

      # Spec isolation: restores the env-derived `enabled` default.
      def self.reset! : Nil
        @@mutex.synchronize { @@enabled_override = nil }
      end

      def self.db_adapter? : Bool
        Job.queue_adapter == :db
      end

      def self.redis_adapter? : Bool
        Job.queue_adapter == :redis
      end

      # True for the adapters the dashboard can read (`:db`, `:redis`).
      def self.supported_adapter? : Bool
        db_adapter? || redis_adapter?
      end

      alias DeadRow = NamedTuple(id: Int64, job: String, attempts: Int64, error: String)

      def self.dead_jobs : Array(DeadRow)
        redis_adapter? ? Redis.dead_jobs : Db.dead_jobs
      end

      def self.retry_dead(id : Int64) : Bool
        redis_adapter? ? Redis.retry_dead(id) : Db.retry_dead(id)
      end

      def self.drop_dead(id : Int64) : Bool
        redis_adapter? ? Redis.drop_dead(id) : Db.drop_dead(id)
      end

      # `db_adapter` is true whenever the adapter is one the dashboard
      # reads (see `supported_adapter?`); the name predates `:redis`.
      alias Stats = NamedTuple(
        db_adapter: Bool,
        pending: Int64?,
        dead: Int64?,
        by_class: Hash(String, Int64),
        by_queue: Hash(String, Int64),
        oldest_pending_age: Time::Span?)

      def self.empty_stats(adapter : Bool) : Stats
        {
          db_adapter:         adapter,
          pending:            nil.as(Int64?),
          dead:               nil.as(Int64?),
          by_class:           {} of String => Int64,
          by_queue:           {} of String => Int64,
          oldest_pending_age: nil.as(Time::Span?),
        }
      end

      # Read-only snapshot. Empty state when the adapter isn't supported;
      # degraded (`nil` counts, empty breakdowns) rather than raising when
      # the queue tables are missing or the store is unreachable.
      def self.stats : Stats
        return empty_stats(false) unless supported_adapter?
        return redis_stats if redis_adapter?
        dead = Db.dead_count
        pending = 0_i64
        by_class = {} of String => Int64
        by_queue = {} of String => Int64
        oldest : Time? = nil
        db = Db.target_db
        ad = Record.adapter_of(db)
        q = ->(name : String) { Record.quote(name, ad) }
        Record.query_compat(db,
          "SELECT #{q.call("job_class")}, #{q.call("queue")}, COUNT(*), MIN(#{q.call("created_at")}) " \
          "FROM #{q.call(Db::JOBS_TABLE)} " \
          "GROUP BY #{q.call("job_class")}, #{q.call("queue")}") do |rs|
          rs.each do
            cls = rs.read(String)
            queue = rs.read(String)
            count = rs.read(Int64)
            created = ad == :sqlite ? Record.parse_time(rs.read(String?)) : rs.read(Time?)
            by_class[cls] = (by_class[cls]? || 0_i64) + count
            by_queue[queue] = (by_queue[queue]? || 0_i64) + count
            pending += count
            if created
              o = oldest
              oldest = created if o.nil? || created < o
            end
          end
        end
        age = oldest.try { |t| Time.utc - t }
        {
          db_adapter:         true,
          pending:            pending,
          dead:               dead,
          by_class:           by_class,
          by_queue:           by_queue,
          oldest_pending_age: age,
        }
      rescue
        empty_stats(true)
      end

      private def self.redis_stats : Stats
        summary = Redis.pending_summary
        {
          db_adapter:         true,
          pending:            Redis.pending_count.as(Int64?),
          dead:               Redis.dead_count.as(Int64?),
          by_class:           summary[:by_class],
          by_queue:           summary[:by_queue],
          oldest_pending_age: summary[:oldest].try { |t| Time.utc - t },
        }
      rescue
        empty_stats(true)
      end

      def self.format_age(span : Time::Span?) : String
        return "—" if span.nil?
        total = span.total_seconds.to_i
        total = 0 if total < 0
        return "#{total}s" if total < 60
        minutes, secs = total.divmod(60)
        return "#{minutes}m #{secs}s" if minutes < 60
        hours, mins = minutes.divmod(60)
        "#{hours}h #{mins}m"
      end

      def self.empty_state_page : String
        "<!doctype html><html><head><meta charset=\"utf-8\">" \
        "<title>Job dashboard</title></head><body>" \
        "<h1>Job dashboard</h1>" \
        "<p>The job dashboard needs the <code>:db</code> or <code>:redis</code> queue adapter " \
        "(current: <code>#{HTML.escape(Job.queue_adapter.to_s)}</code>). " \
        "Nothing to show — set <code>Saci::Job.queue_adapter = :db</code> " \
        "to persist jobs in <code>saci_jobs</code>.</p>" + recurring_section + "</body></html>"
      end

      def self.index_page(s : Stats) : String
        return empty_state_page unless s[:db_adapter]
        String.build do |io|
          io << "<!doctype html><html><head><meta charset=\"utf-8\">" \
                "<title>Job dashboard</title></head><body>"
          io << "<h1>Job dashboard</h1>"
          io << "<p>Pending: <strong>" << (s[:pending]?.try(&.to_s) || "unavailable") << "</strong>"
          io << " · Dead: <strong><a href=\"/saci/jobs/dead\">" << (s[:dead]?.try(&.to_s) || "unavailable") << "</a></strong>"
          io << " · Oldest pending: " << HTML.escape(format_age(s[:oldest_pending_age]?)) << "</p>"
          io << "<h2>Pending by queue</h2>"
          io << breakdown_table(s[:by_queue])
          io << "<h2>Pending by class</h2>"
          io << breakdown_table(s[:by_class])
          io << recurring_section
          io << "</body></html>"
        end
      end

      def self.dead_page(rows : Array(NamedTuple(id: Int64, job: String, attempts: Int64, error: String))) : String
        String.build do |io|
          io << "<!doctype html><html><head><meta charset=\"utf-8\">" \
                "<title>Dead jobs</title></head><body>"
          io << "<h1>Dead jobs</h1>"
          io << "<p><a href=\"/saci/jobs\">Back to dashboard</a></p>"
          if rows.empty?
            io << "<p>No dead jobs.</p>"
          else
            io << "<table><thead><tr><th>id</th><th>class</th><th>attempts</th><th>error</th><th></th><th></th></tr></thead><tbody>"
            rows.each do |row|
              io << "<tr><td>" << row[:id] << "</td>"
              io << "<td>" << HTML.escape(row[:job]) << "</td>"
              io << "<td>" << row[:attempts] << "</td>"
              io << "<td>" << HTML.escape(row[:error]) << "</td>"
              io << "<td><form method=\"post\" action=\"/saci/jobs/dead/" << row[:id] << "/retry\">" \
                                                                                         "<button type=\"submit\">Retry</button></form></td>"
              io << "<td><form method=\"post\" action=\"/saci/jobs/dead/" << row[:id] << "/drop\">" \
                                                                                         "<button type=\"submit\">Drop</button></form></td></tr>"
            end
            io << "</tbody></table>"
          end
          io << "</body></html>"
        end
      end

      def self.recurring_tasks : Array(Recurring::TaskStatus)
        Recurring.tasks
      rescue
        [] of Recurring::TaskStatus
      end

      def self.recurring_runs(name : String?) : Array(Recurring::Run)
        Recurring.runs(name, 100)
      rescue
        [] of Recurring::Run
      end

      # "Recurring tasks" table (empty when nothing is registered).
      def self.recurring_section(tasks : Array(Recurring::TaskStatus) = recurring_tasks) : String
        return "" if tasks.empty?
        String.build do |io|
          io << "<h2>Recurring tasks</h2>"
          io << "<p><a href=\"/saci/jobs/recurring\">Run log</a></p>"
          io << "<table><thead><tr><th>name</th><th>schedule</th><th>last run</th><th>status</th><th>next due</th></tr></thead><tbody>"
          tasks.each do |t|
            status = t.running ? "running" : (t.last_status || "—")
            io << "<tr><td><a href=\"/saci/jobs/recurring?name=" << URI.encode_www_form(t.name) << "\">" << HTML.escape(t.name) << "</a></td>"
            io << "<td>" << HTML.escape(t.schedule) << "</td>"
            io << "<td>" << format_time(t.last_run) << "</td>"
            io << "<td title=\"" << HTML.escape(t.last_error || "") << "\">" << HTML.escape(status) << "</td>"
            io << "<td>" << format_time(t.next_due) << "</td></tr>"
          end
          io << "</tbody></table>"
        end
      end

      def self.recurring_page(runs : Array(Recurring::Run), name : String? = nil) : String
        String.build do |io|
          io << "<!doctype html><html><head><meta charset=\"utf-8\">" \
                "<title>Recurring runs</title></head><body>"
          io << "<h1>Recurring runs" << (name ? " of #{HTML.escape(name)}" : "") << "</h1>"
          io << "<p><a href=\"/saci/jobs\">Back to dashboard</a></p>"
          if runs.empty?
            io << "<p>No runs recorded.</p>"
          else
            io << "<table><thead><tr><th>name</th><th>scheduled</th><th>started</th><th>finished</th><th>duration</th><th>status</th><th>error</th><th>host</th></tr></thead><tbody>"
            runs.each do |r|
              io << "<tr><td>" << HTML.escape(r.name) << "</td>"
              io << "<td>" << format_time(r.scheduled_at) << "</td>"
              io << "<td>" << format_time(r.started_at) << "</td>"
              io << "<td>" << format_time(r.finished_at) << "</td>"
              io << "<td>" << (r.duration.try { |d| "#{d.total_milliseconds.round(1)}ms" } || "—") << "</td>"
              io << "<td>" << HTML.escape(r.status) << "</td>"
              io << "<td>" << HTML.escape(r.error || "") << "</td>"
              io << "<td>" << HTML.escape(r.host || "") << "</td></tr>"
            end
            io << "</tbody></table>"
          end
          io << "</body></html>"
        end
      end

      def self.format_time(t : Time?) : String
        t ? t.to_utc.to_s("%Y-%m-%d %H:%M:%S UTC") : "—"
      end

      private def self.breakdown_table(counts : Hash(String, Int64)) : String
        return "<p>None.</p>" if counts.empty?
        String.build do |io|
          io << "<table><thead><tr><th>name</th><th>pending</th></tr></thead><tbody>"
          counts.to_a.sort_by(&.[0]).each do |(name, count)|
            io << "<tr><td>" << HTML.escape(name) << "</td><td>" << count << "</td></tr>"
          end
          io << "</tbody></table>"
        end
      end
    end

    # Mountable dashboard UI (see `Dashboard` for routes). `index` shows
    # pending/dead counts, oldest pending age and per-queue/per-class
    # breakdowns; `dead` lists the dead-letter table; `retry_dead`/
    # `drop_dead` requeue or discard one dead row (redirecting back to
    # `dead`). All four 404 when `Dashboard.enabled` is false.
    class DashboardController < Saci::Controller
      def index
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        render html: Dashboard.index_page(Dashboard.stats)
      end

      def dead
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        unless Dashboard.supported_adapter?
          render html: Dashboard.empty_state_page
          return
        end
        rows = Dashboard.dead_jobs rescue [] of Dashboard::DeadRow
        render html: Dashboard.dead_page(rows)
      end

      def recurring
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        name = params["name"]?.presence
        render html: Dashboard.recurring_page(Dashboard.recurring_runs(name), name)
      end

      def retry_dead
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        id = params["id"]?.try(&.to_i64?)
        ok = !id.nil? && Dashboard.supported_adapter? && ((Dashboard.retry_dead(id.not_nil!) rescue false))
        unless ok
          if Dashboard.supported_adapter?
            render text: "No such dead job", status: :not_found
          else
            redirect_to "/saci/jobs/dead"
          end
          return
        end
        redirect_to "/saci/jobs/dead"
      end

      def drop_dead
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        id = params["id"]?.try(&.to_i64?)
        ok = !id.nil? && Dashboard.supported_adapter? && ((Dashboard.drop_dead(id.not_nil!) rescue false))
        unless ok
          if Dashboard.supported_adapter?
            render text: "No such dead job", status: :not_found
          else
            redirect_to "/saci/jobs/dead"
          end
          return
        end
        redirect_to "/saci/jobs/dead"
      end
    end
  end
end
