require "spec"
require "../src/saci"
require "../src/saci/recurring"
require "../src/saci/job_dashboard"

{% if env("PG_URL") %}
  require "pg"
{% end %}

RECURRING_DB_TMP = "/tmp/saci_recurring_db_spec"

private def recurring_sqlite_db : DB::Database
  Dir.mkdir_p(RECURRING_DB_TMP)
  path = File.join(RECURRING_DB_TMP, "recurring_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  Saci::Record.establish_connection("recurring_sqlite_#{Random::Secure.hex(4)}", "sqlite3://#{path}")
end

private def recurring_db_setup(db : DB::Database) : Nil
  Saci::Recurring.reset!
  Saci::Recurring.configure(store: :db, db: db)
  Saci::Recurring::Db.clear!(db)
end

private def recurring_restart(db : DB::Database) : Nil
  Saci::Recurring.reset!
  Saci::Recurring.configure(store: :db, db: db)
end

private def recurring_db_examples(db : DB::Database)
  recurring_db_setup(db)
  runs = 0
  entry = Saci::Recurring.cron("0 3 * * *", "etl", time_zone: "America/Sao_Paulo") { runs += 1 }
  slot = Time.utc(2026, 12, 10, 6, 0)
  entry.next_due = slot
  Saci::Recurring.run_due(slot - 1.minute).should eq(0)
  row = Saci::Recurring::Db.fetch(db, "etl").not_nil!
  row.schedule.should eq("cron:0 3 * * *@America/Sao_Paulo")
  row.next_due_ms.should eq(slot.to_unix_ms)

  Saci::Recurring.run_due(slot + 20.seconds).should eq(1)
  runs.should eq(1)
  next_slot = Time.utc(2026, 12, 11, 6, 0)
  entry.next_due.should eq(next_slot)
  row = Saci::Recurring::Db.fetch(db, "etl").not_nil!
  row.next_due_ms.should eq(next_slot.to_unix_ms)
  row.running_by.should be_nil
  row.last_status.should eq("succeeded")

  # Restart right after the run: the stored due time wins, so the slot
  # that already ran is not repeated.
  recurring_restart(db)
  entry = Saci::Recurring.cron("0 3 * * *", "etl", time_zone: "America/Sao_Paulo") { runs += 1 }
  entry.next_due = slot
  Saci::Recurring.run_due(slot + 40.seconds).should eq(0)
  runs.should eq(1)
  entry.next_due.should eq(next_slot)
  entry.last_status.should eq("succeeded")

  # Down across the next slot: it fires once on the first tick back.
  recurring_restart(db)
  Saci::Recurring.cron("0 3 * * *", "etl", time_zone: "America/Sao_Paulo") { runs += 1 }
  later = next_slot + 5.hours
  Saci::Recurring.run_due(later).should eq(1)
  Saci::Recurring.run_due(later + 1.minute).should eq(0)
  runs.should eq(2)

  # A replica with a stale due time loses the claim and adopts the new one.
  entry = Saci::Recurring.find("etl").not_nil!
  stored = entry.next_due
  entry.next_due = next_slot
  Saci::Recurring.run_due(later + 2.minutes).should eq(0)
  runs.should eq(2)
  entry.next_due.should eq(stored)

  # Exactly one of many concurrent claims for the same slot wins.
  wins = Channel(Bool).new
  8.times do
    spawn do
      wins.send(Saci::Recurring::Db.claim(entry, stored, stored + 10.minutes, stored + 1.second))
    end
  end
  Array.new(8) { wins.receive }.count(true).should eq(1)
  row = Saci::Recurring::Db.fetch(db, "etl").not_nil!
  row.running_by.should eq(Saci::Recurring::Db.owner)

  # While it is marked running elsewhere the next slot is skipped; a
  # mark older than lock_timeout is taken over and its run abandoned.
  Saci::Recurring::Db.record_start(Saci::Recurring::Run.new("stuck-run", "etl", stored, stored + 1.second))
  entry.next_due.should eq(stored + 10.minutes)
  Saci::Recurring.run_due(stored + 10.minutes + 1.second).should eq(0)
  Saci::Recurring.tasks(now: stored + 10.minutes + 1.second).find! { |t| t.name == "etl" }.running.should be_true
  Saci::Recurring::Db.lock_timeout = 1.minute
  Saci::Recurring.run_due(stored + 12.minutes).should eq(1)
  runs.should eq(3)
  log = Saci::Recurring.runs("etl")
  log.find { |r| r.id == "stuck-run" }.not_nil!.status.should eq("abandoned")
  log.first.status.should eq("succeeded")

  # Changing the schedule reschedules from now instead of reusing the row.
  recurring_restart(db)
  moved = Saci::Recurring.cron("30 4 * * *", "etl", time_zone: "America/Sao_Paulo") { runs += 1 }
  Saci::Recurring.run_due(Time.utc(2026, 12, 20, 12, 0)).should eq(0)
  moved.next_due.should eq(Time.utc(2026, 12, 21, 7, 30))
  Saci::Recurring::Db.fetch(db, "etl").not_nil!.schedule.should eq("cron:30 4 * * *@America/Sao_Paulo")

  # Run log with status/error, the dashboard view, and pruning.
  Saci::Recurring.remove("etl")
  failing = Saci::Recurring.every(1.hour, "flaky") { raise IO::Error.new("source offline") }
  failing.next_due = Time.utc - 1.second
  Saci::Recurring.run_due.should eq(1)
  failed = Saci::Recurring.last_run("flaky").not_nil!
  failed.status.should eq("failed")
  failed.error.not_nil!.should contain("source offline")
  failed.finished_at.should_not be_nil
  failed.host.should eq(System.hostname)
  tasks = Saci::Recurring.tasks
  tasks.map(&.name).should eq(["etl", "flaky"])
  flaky = tasks.find! { |t| t.name == "flaky" }
  flaky.last_status.should eq("failed")
  flaky.schedule.should eq("every 01:00:00")
  flaky.running.should be_false
  html = Saci::Job::Dashboard.recurring_section(tasks)
  html.should contain("Recurring tasks")
  html.should contain("30 4 * * * (America/Sao_Paulo)")
  html.should contain("failed")
  page = Saci::Job::Dashboard.recurring_page(Saci::Recurring.runs("flaky"), "flaky")
  page.should contain("source offline")

  total = Saci::Recurring.runs(limit: 100).size
  Saci::Recurring::Db.prune(1.day, now: Time.utc(2027, 6, 1)).should eq(total)
  Saci::Recurring.runs.should be_empty
  Saci::Recurring.reset!
end

describe "Saci::Recurring database store" do
  before_each { Saci::Job.on_error { |_, _| } }

  after_each do
    Saci::Recurring.reset!
    Saci::Job.reset_error_handler!
  end

  it "persists due times, claims each slot once, logs runs and prunes on SQLite" do
    db = recurring_sqlite_db
    recurring_db_examples(db)
  end

  it "does not fire entries while the state table cannot be used" do
    errors = [] of String
    Saci::Job.on_error { |job, _| errors << job }
    begin
      db = recurring_sqlite_db
      db.exec("CREATE TABLE saci_recurring_tasks (broken INTEGER)")
      Saci::Recurring.configure(store: :db, db: db)
      runs = 0
      entry = Saci::Recurring.every(1.minute, "offline") { runs += 1 }
      entry.next_due = Time.utc - 1.second
      Saci::Recurring.run_due.should eq(0)
      runs.should eq(0)
      errors.should contain("recurring:offline")
    ensure
      Saci::Job.reset_error_handler!
    end
  end

  {% if env("PG_URL") %}
    it "persists due times, claims each slot once, logs runs and prunes on PostgreSQL" do
      db = Saci::Record.establish_connection("recurring_pg", ENV["PG_URL"])
      recurring_db_examples(db)
    end
  {% else %}
    pending "PostgreSQL recurring store (set PG_URL at compile time)" do
    end
  {% end %}
end
