module Saci
  module Job
    module Dashboard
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
      def self.recurring_section : String
        recurring_section(recurring_tasks)
      end

      def self.recurring_section(tasks : Array(Recurring::TaskStatus)) : String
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
    end

    class DashboardController < Saci::Controller
      def recurring
        unless Dashboard.enabled
          render text: "Not found", status: :not_found
          return
        end
        name = params["name"]?.presence
        render html: Dashboard.recurring_page(Dashboard.recurring_runs(name), name)
      end
    end
  end
end
