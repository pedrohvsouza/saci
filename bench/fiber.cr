ENV["APP_ENV"] ||= "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"
require "../src/saci/testing/queries"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

def measure(name : String, &) : Nil
  warmup = 100
  n = QUICK ? 2000 : 10000
  warmup.times { yield }

  GC.collect
  before = GC.stats.total_bytes
  n.times { yield }
  bytes_per_op = (GC.stats.total_bytes - before).to_f / n

  best_ops = 0.0
  3.times do
    start = Time.instant
    n.times { yield }
    elapsed = (Time.instant - start).total_seconds
    ops = n / elapsed
    best_ops = ops if ops > best_ops
  end

  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [name, bytes_per_op, best_ops]
end

measure("current reset/set/get") do
  Saci::Current.reset
  Saci::Current.request_id = "req"
  Saci::Current.request_id?
end

measure("current set/get") do
  Saci::Current.request_id = "req"
  Saci::Current.request_id?
end
Saci::Current.reset

zone = Saci::TimeZone.find("Asia/Tokyo")
measure("time_zone with_zone") do
  Saci::TimeZone.with_zone(zone) { Saci::TimeZone.current }
end
Saci::TimeZone.clear!

measure("record no_touching") do
  Saci::Record.no_touching { Saci::Record.no_touching? }
end

event_context = {"trace" => "abc"}
measure("event with_context") do
  Saci.event.with_context(event_context) { }
end

mailer_context = Saci::Mailer::Context.new
measure("mailer context with") do
  Saci::Mailer::Context.with(mailer_context) { Saci::Mailer::Context.current }
end

Saci::Testing::Queries.start
measure("testing queries record") do
  Saci::Testing::Queries.record("SELECT 1")
end
Saci::Testing::Queries.finish
