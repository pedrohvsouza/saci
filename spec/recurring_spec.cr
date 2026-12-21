require "spec"
require "../src/saci"
require "../src/saci/recurring"

class RecurringProbeJob < Saci::Job::Base
  def perform(payload : JSON::Any) : Nil
  end
end

describe Saci::Recurring do
  before_each do
    Saci::Recurring.reset!
    Saci::Cache.reset!
    Saci::Job.queue_adapter = :test
    Saci::Job.clear_enqueued!
    Saci::Job.on_error { |_, _| }
  end

  after_each do
    Saci::Recurring.reset!
    Saci::Cache.reset!
    Saci::Job.queue_adapter = :async
    Saci::Job.reset_error_handler!
  end

  it "schedules interval first run one interval out" do
    before = Time.utc
    entry = Saci::Recurring.every(5.minutes, "ribbons") { }
    entry.next_due.should be >= before + 5.minutes
    entry.next_due.should be <= Time.utc + 5.minutes
    entry.last_run.should be_nil
  end

  it "collapses missed interval ticks to one catch-up run" do
    runs = 0
    entry = Saci::Recurring.every(1.minute, "catchup") { runs += 1 }
    entry.next_due = Time.utc - 10.minutes
    Saci::Recurring.run_due.should eq(1)
    runs.should eq(1)
    entry.next_due.should be > Time.utc
    entry.last_run.should_not be_nil
  end

  it "computes cron next-due times" do
    Saci::Recurring.next_after("*/5 * * * *", Time.utc(2026, 1, 1, 10, 3)).should eq(Time.utc(2026, 1, 1, 10, 5))
    Saci::Recurring.next_after("0 9 * * *", Time.utc(2026, 1, 1, 10, 0)).should eq(Time.utc(2026, 1, 2, 9, 0))
    Saci::Recurring.next_after("0 0 1 * *", Time.utc(2026, 1, 15, 12, 0)).should eq(Time.utc(2026, 2, 1, 0, 0))
    Saci::Recurring.next_after("0-30/15 8 * * *", Time.utc(2026, 1, 1, 8, 1)).should eq(Time.utc(2026, 1, 1, 8, 15))
    Saci::Recurring.next_after("10,20 * * * *", Time.utc(2026, 1, 1, 8, 11)).should eq(Time.utc(2026, 1, 1, 8, 20))
  end

  it "precomputes sorted cron hours/minutes and uses the UTC fast path" do
    expr = Saci::Recurring::CronExpr.new(
      Set{30, 0, 15}, Set{23, 0, 7}, nil, nil, nil)
    expr.next_after(Time.utc(2026, 1, 2, 0, 0)).should eq(Time.utc(2026, 1, 2, 0, 15))
    expr.next_after(Time.utc(2026, 1, 2, 23, 30)).should eq(Time.utc(2026, 1, 3, 0, 0))
    Saci::Recurring.next_after("* * * * *", Time.utc(2026, 1, 1, 23, 59, 30)).should eq(Time.utc(2026, 1, 2, 0, 0))
    Saci::Recurring.next_after("0 12 * * *", Time.utc(2026, 5, 1, 13, 0)).should eq(Time.utc(2026, 5, 2, 12, 0))
  end

  it "keeps the day-zero cutoff correct for large zone offsets" do
    # Honolulu is UTC-10: 06:00 local on Dec 10; 08:30 local is still ahead
    # of 16:00 UTC even though its UTC-tagged wall time is earlier than
    # `local - 3h` as an instant.
    Saci::Recurring.next_after("30 8 * * *", Time.utc(2026, 12, 10, 16, 0), "Pacific/Honolulu").should eq(Time.utc(2026, 12, 10, 18, 30))
    # Kiritimati is UTC+14.
    Saci::Recurring.next_after("30 10 * * *", Time.utc(2026, 12, 9, 12, 0), "Pacific/Kiritimati").should eq(Time.utc(2026, 12, 9, 20, 30))
  end

  it "matches either dom or dow when both are restricted" do
    # 2026-01-04 is a Sunday; dom 15 does not match, dow 0 does.
    Saci::Recurring.next_after("0 0 15 * 0", Time.utc(2026, 1, 4, 0, 1)).should eq(Time.utc(2026, 1, 11, 0, 0))
    Saci::Recurring.next_after("0 0 * * 7", Time.utc(2026, 1, 5, 0, 1)).should eq(Time.utc(2026, 1, 11, 0, 0))
    Saci::Recurring.next_after("0 0 * JAN MON", Time.utc(2026, 1, 5, 0, 1)).should eq(Time.utc(2026, 1, 12, 0, 0))
  end

  it "rejects unsupported cron syntax" do
    expect_raises(ArgumentError) { Saci::Recurring.cron("L * * * *", "l") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("*/a * * * *", "a") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("* * * *", "four") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("* * * * * *", "six") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("61 * * * *", "range") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("? * * * *", "q") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("0 0 30 2 *", "never") { } }
    expect_raises(ArgumentError) { Saci::Recurring.cron("0 0 * * #", "hash") { } }
  end

  it "rejects duplicate names and bad spans" do
    Saci::Recurring.every(1.minute, "dup") { }
    expect_raises(ArgumentError) { Saci::Recurring.every(1.minute, "dup") { } }
    expect_raises(ArgumentError) { Saci::Recurring.every(0.seconds, "zero") { } }
    expect_raises(ArgumentError) { Saci::Recurring.start(0.seconds) }
    Saci::Recurring.remove("missing").should be_false
    Saci::Recurring.remove("dup").should be_true
    Saci::Recurring.size.should eq(0)
  end

  it "never overlaps a running key (single-flight)" do
    runs = 0
    entry = Saci::Recurring.every(1.minute, "slow") do
      sleep 100.milliseconds
      runs += 1
    end
    entry.next_due = Time.utc - 1.second
    done = Channel(Nil).new(2)
    2.times do
      spawn do
        Saci::Recurring.run_due
        done.send(nil)
      end
    end
    2.times { done.receive }
    runs.should eq(1)
  end

  it "tolerates misfires: errors report, other entries still fire, guard releases" do
    errors = [] of Tuple(String, Exception)
    Saci::Job.on_error { |job, ex| errors << {job, ex} }
    good = 0
    bad = Saci::Recurring.every(1.minute, "bad") { raise IO::Error.new("boom") }
    Saci::Recurring.every(1.minute, "good") { good += 1 }
    bad.next_due = Time.utc - 1.second
    Saci::Recurring.find("good").not_nil!.next_due = Time.utc - 1.second
    Saci::Recurring.run_due.should eq(2)
    good.should eq(1)
    errors.size.should eq(1)
    errors.first[0].should eq("recurring:bad")
    bad.next_due = Time.utc - 1.second
    Saci::Recurring.run_due.should eq(1)
    errors.size.should eq(2)
  end

  it "enqueues jobs through the public Job API" do
    entry = Saci::Recurring.every(1.minute, "probe") do
      RecurringProbeJob.perform_later({tick: 1})
    end
    entry.next_due = Time.utc - 1.second
    Saci::Recurring.run_due.should eq(1)
    jobs = Saci::Job.enqueued_jobs
    jobs.size.should eq(1)
    jobs.first[:job].should eq("RecurringProbeJob")
  end

  it "runs the supervised loop with start/stop" do
    runs = 0
    Saci::Recurring.every(50.milliseconds, "fast") { runs += 1 }
    Saci::Recurring.running?.should be_false
    Saci::Recurring.start(10.milliseconds)
    Saci::Recurring.start(10.milliseconds) # idempotent
    Saci::Recurring.running?.should be_true
    deadline = Time.utc + 5.seconds
    while runs == 0 && Time.utc < deadline
      sleep 10.milliseconds
    end
    runs.should be > 0
    Saci::Recurring.stop
    Saci::Recurring.running?.should be_false
    settled = runs
    sleep 50.milliseconds
    runs.should eq(settled)
  end

  it "stops the scheduler fiber promptly on stop instead of waiting for a long tick" do
    fibers = [] of Fiber
    mutex = Mutex.new
    Saci::Recurring.every(1.millisecond, "wakeable") do
      current = Fiber.current
      mutex.synchronize do
        fibers << current unless fibers.any? { |f| f.object_id == current.object_id }
      end
    end
    Saci::Recurring.start(500.milliseconds)
    deadline = Time.instant + 2.seconds
    until mutex.synchronize { !fibers.empty? } || Time.instant > deadline
      sleep 5.milliseconds
    end
    mutex.synchronize { fibers.size }.should eq(1)
    Saci::Recurring.stop
    Saci::Recurring.start(50.milliseconds)
    deadline = Time.instant + 2.seconds
    until mutex.synchronize { fibers.size > 1 } || Time.instant > deadline
      sleep 5.milliseconds
    end
    mutex.synchronize { fibers.size }.should eq(2)
    # Wait past the old long tick: a stopped scheduler must not resume and
    # overlap the new one.
    sleep 600.milliseconds
    mutex.synchronize { fibers.size }.should eq(2)
    Saci::Recurring.stop
  end

  it "keeps looping past a raising entry" do
    errors = [] of Tuple(String, Exception)
    Saci::Job.on_error { |job, ex| errors << {job, ex} }
    good = 0
    Saci::Recurring.every(20.milliseconds, "loop-bad") { raise IO::Error.new("tick") }
    Saci::Recurring.every(20.milliseconds, "loop-good") { good += 1 }
    Saci::Recurring.start(10.milliseconds)
    deadline = Time.utc + 5.seconds
    while good == 0 && Time.utc < deadline
      sleep 10.milliseconds
    end
    Saci::Recurring.stop
    good.should be > 0
    errors.size.should be > 0
  end

  it "skips fires claimed in Cache when dedup is on" do
    runs = 0
    Saci::Recurring.cache_dedup = true
    entry = Saci::Recurring.cron("* * * * *", "deduped") { runs += 1 }
    slot = entry.next_due
    Saci::Cache.write(Saci::Recurring.claim_key("deduped", slot), "1", expires_in: 1.hour)
    Saci::Recurring.run_due(Time.utc).should eq(0)
    runs.should eq(0)
    Saci::Cache.clear
    entry.next_due = Time.utc - 1.second
    due_slot = entry.next_due
    Saci::Recurring.run_due(Time.utc).should eq(1)
    runs.should eq(1)
    Saci::Cache.exist?(Saci::Recurring.claim_key("deduped", due_slot)).should be_true
  end

  it "evaluates cron entries in their own time zone" do
    sp = Saci::Recurring.location("America/Sao_Paulo")
    Saci::Recurring.next_after("0 3 * * *", Time.utc(2026, 12, 9, 12, 0), "America/Sao_Paulo").should eq(Time.utc(2026, 12, 10, 6, 0))
    Saci::Recurring.next_after("0 3 * * * America/Sao_Paulo", Time.utc(2026, 12, 9, 12, 0)).should eq(Time.utc(2026, 12, 10, 6, 0))
    Saci::Recurring.next_after("0 3 * * *", Time.utc(2026, 12, 9, 12, 0), sp).should eq(Time.utc(2026, 12, 10, 6, 0))
    Saci::Recurring.next_after("0 3 * * 1", Time.utc(2026, 12, 8, 6, 0), sp).should eq(Time.utc(2026, 12, 14, 6, 0))

    entry = Saci::Recurring.cron("0 3 * * *", "etl:sp", time_zone: "America/Sao_Paulo") { }
    entry.time_zone.name.should eq("America/Sao_Paulo")
    entry.next_due.in(sp).hour.should eq(3)
    entry.schedule.description.should eq("0 3 * * * (America/Sao_Paulo)")

    Saci::Recurring.time_zone = "America/Sao_Paulo"
    Saci::Recurring.cron("0 3 * * *", "etl:default") { }.time_zone.name.should eq("America/Sao_Paulo")
    Saci::Recurring.cron("0 3 * * * UTC", "etl:utc") { }.time_zone.name.should eq("UTC")
  end

  it "registers daily entries from a wall-clock time" do
    Saci::Recurring.daily_expr("03:00").should eq("0 3 * * *")
    Saci::Recurring.daily_expr("7:45 America/Sao_Paulo").should eq("45 7 * * * America/Sao_Paulo")
    entry = Saci::Recurring.daily("03:00 America/Sao_Paulo", "daily") { }
    entry.time_zone.name.should eq("America/Sao_Paulo")
    entry.next_due.in(entry.time_zone).hour.should eq(3)
    expect_raises(ArgumentError, /daily time/) { Saci::Recurring.daily("3am", "bad") { } }
    expect_raises(ArgumentError, /out of range/) { Saci::Recurring.daily("24:00", "bad") { } }
  end

  it "registers monthly entries on a day or on the last day" do
    sp = Saci::Recurring.location("America/Sao_Paulo")
    Saci::Recurring.monthly_expr("03:00").should eq("0 3 1 * *")
    Saci::Recurring.monthly_expr("03:00 America/Sao_Paulo", day: 15).should eq("0 3 15 * * America/Sao_Paulo")

    entry = Saci::Recurring.monthly("03:00 America/Sao_Paulo", "monthly", day: 1) { }
    entry.time_zone.name.should eq("America/Sao_Paulo")
    next_local = entry.schedule.next_after(Time.utc(2026, 1, 31, 12, 0)).in(sp)
    {next_local.month, next_local.day, next_local.hour}.should eq({2, 1, 3})

    entry.next_due = Time.utc(2026, 1, 31, 12, 0)
    Saci::Recurring.run_due(Time.utc(2026, 1, 31, 12, 0)).should eq(1)
    after_local = entry.next_due.in(sp)
    {after_local.month, after_local.day, after_local.hour}.should eq({2, 1, 3})

    last = Saci::Recurring.monthly("03:00 America/Sao_Paulo", "month-end", day: :last) { }
    last.time_zone.name.should eq("America/Sao_Paulo")
    feb = last.schedule.next_after(Time.utc(2026, 1, 31, 12, 0)).in(sp)
    {feb.month, feb.day, feb.hour}.should eq({2, 28, 3})
    leap = last.schedule.next_after(Time.utc(2028, 1, 31, 12, 0)).in(sp)
    {leap.month, leap.day}.should eq({2, 29})

    expect_raises(ArgumentError, /monthly day/) { Saci::Recurring.monthly("03:00", "bad-monthly-0", day: 0) { } }
    expect_raises(ArgumentError, /monthly day/) { Saci::Recurring.monthly("03:00", "bad-monthly-29", day: 29) { } }
    expect_raises(ArgumentError, /monthly day/) { Saci::Recurring.monthly("03:00", "bad-monthly-last", day: :first) { } }
  end

  it "rejects unknown or conflicting zones" do
    expect_raises(ArgumentError, /unknown time zone/) { Saci::Recurring.cron("0 3 * * *", "x", time_zone: "Mars/Olympus") { } }
    expect_raises(ArgumentError, /unknown time zone/) { Saci::Recurring.cron("0 3 * * * Nowhere/City", "y") { } }
    expect_raises(ArgumentError, /names America\/Sao_Paulo/) { Saci::Recurring.cron("0 3 * * * America/Sao_Paulo", "z", time_zone: "UTC") { } }
    expect_raises(ArgumentError) { Saci::Recurring.time_zone = "Mars/Olympus" }
  end

  it "shifts times skipped by a DST change forward and runs repeated times once" do
    ny = "America/New_York"
    # 2026-03-08: 02:00 EST jumps to 03:00 EDT.
    Saci::Recurring.next_after("30 2 * * *", Time.utc(2026, 3, 8, 0, 0), ny).should eq(Time.utc(2026, 3, 8, 7, 30))
    Saci::Recurring.next_after("30 2 * * *", Time.utc(2026, 3, 8, 7, 30), ny).should eq(Time.utc(2026, 3, 9, 6, 30))
    Saci::Recurring.next_after("0 * * * *", Time.utc(2026, 3, 8, 6, 0), ny).should eq(Time.utc(2026, 3, 8, 7, 0))
    Saci::Recurring.next_after("0 * * * *", Time.utc(2026, 3, 8, 7, 0), ny).should eq(Time.utc(2026, 3, 8, 8, 0))
    # 2026-11-01: 02:00 EDT falls back to 01:00 EST, so 01:30 happens twice.
    Saci::Recurring.next_after("30 1 * * *", Time.utc(2026, 11, 1, 0, 0), ny).should eq(Time.utc(2026, 11, 1, 5, 30))
    Saci::Recurring.next_after("30 1 * * *", Time.utc(2026, 11, 1, 5, 30), ny).should eq(Time.utc(2026, 11, 2, 6, 30))
    Saci::Recurring.next_after("30 * * * *", Time.utc(2026, 11, 1, 5, 30), ny).should eq(Time.utc(2026, 11, 1, 6, 30))
    # Sao Paulo used DST until 2019 (midnight transitions).
    Saci::Recurring.next_after("30 0 * * *", Time.utc(2018, 11, 4, 0, 0), "America/Sao_Paulo").should eq(Time.utc(2018, 11, 4, 3, 30))
    Saci::Recurring.next_after("30 23 * * *", Time.utc(2019, 2, 16, 12, 0), "America/Sao_Paulo").should eq(Time.utc(2019, 2, 17, 1, 30))
  end

  it "keeps a bounded in-memory run log with status and error" do
    ok = Saci::Recurring.every(1.minute, "log-ok") { }
    bad = Saci::Recurring.every(1.minute, "log-bad") { raise "kaput" }
    ok.next_due = bad.next_due = Time.utc - 1.second
    Saci::Recurring.run_due.should eq(2)
    Saci::Recurring.last_run("log-ok").not_nil!.status.should eq("succeeded")
    failed = Saci::Recurring.last_run("log-bad").not_nil!
    failed.status.should eq("failed")
    failed.error.not_nil!.should contain("kaput")
    failed.finished_at.should_not be_nil
    bad.last_status.should eq("failed")
    Saci::Recurring.runs.size.should eq(2)
    statuses = Saci::Recurring.tasks.map { |t| {t.name, t.last_status} }
    statuses.should eq([{"log-bad", "failed"}, {"log-ok", "succeeded"}])

    Saci::Recurring.memory_run_limit = 3
    4.times do
      ok.next_due = Time.utc - 1.second
      Saci::Recurring.run_due
    end
    Saci::Recurring.runs.size.should eq(3)
    Saci::Recurring.prune_runs.should eq(0)
  end

  it "rejects unknown stores" do
    expect_raises(ArgumentError, /unknown store/) { Saci::Recurring.store = :redis }
  end
end
