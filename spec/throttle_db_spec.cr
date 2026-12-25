require "spec"
require "../src/saci"
require "../src/saci/throttle_db"

{% if env("PG_URL") %}
  require "pg"
{% end %}

THROTTLE_DB_TMP = "/tmp/saci_throttle_db_spec"

private def throttle_db_path : String
  Dir.mkdir_p(THROTTLE_DB_TMP)
  File.join(THROTTLE_DB_TMP, "throttle_#{Random::Secure.hex(6)}.db")
end

private def throttle_db_cleanup(path : String) : Nil
  ["", "-wal", "-shm"].each { |suffix| File.delete?("#{path}#{suffix}") }
end

class CreateThrottleCountersSpec < Saci::Record::Migration
  def change
    Saci::Throttle::DbStore.create_table(self)
  end
end

private def throttle_store_examples(store : Saci::Throttle::DbStore)
  store.clear
  store.increment("a:1:10", 10_i64, 60_i64, 30).should eq(1)
  store.increment("a:1:10", 10_i64, 60_i64, 30).should eq(2)
  store.increment("a:2:10", 10_i64, 60_i64, 30).should eq(1)
  store.hits("a:1:10").should eq(2)
  store.hits("missing").should eq(0)

  long = "rule:" + "x" * 400 + ":1"
  store.increment(long, 1_i64, 60_i64, 30).should eq(1)
  store.increment(long, 1_i64, 60_i64, 30).should eq(2)

  store.increment("old:1:1", 1_i64, 60_i64, 1).should eq(1)
  store.prune(Time.utc + 5.seconds).should be >= 1
  store.hits("old:1:1").should eq(0)
  store.hits("a:1:10").should eq(2)

  store.clear
  done = Channel(Int32).new
  20.times do
    spawn do
      done.send(store.increment("race:1:1", 1_i64, 60_i64, 30))
    end
  end
  counts = Array.new(20) { done.receive }
  counts.sort.should eq((1..20).to_a)
  store.hits("race:1:1").should eq(20)
  store.clear
end

describe Saci::Throttle::DbStore do
  it "counts hits with one upsert per hit, hashes long buckets and prunes ended windows" do
    path = throttle_db_path
    store = Saci::Throttle::DbStore.new(url: "sqlite3://#{path}")
    begin
      throttle_store_examples(store)
    ensure
      store.close
      throttle_db_cleanup(path)
    end
  end

  it "prunes by itself at most once per prune_interval" do
    path = throttle_db_path
    store = Saci::Throttle::DbStore.new(url: "sqlite3://#{path}", prune_interval: 0.seconds)
    begin
      store.increment("short:1:1", 1_i64, 1_i64, 1)
      sleep 1100.milliseconds
      store.increment("other:1:1", 1_i64, 60_i64, 30)
      store.hits("short:1:1").should eq(0)
      store.hits("other:1:1").should eq(1)
    ensure
      store.close
      throttle_db_cleanup(path)
    end

    path = throttle_db_path
    store = Saci::Throttle::DbStore.new(url: "sqlite3://#{path}", prune_interval: 1.hour)
    begin
      store.increment("first:1:1", 1_i64, 1_i64, 1)
      store.increment("short:1:1", 1_i64, 1_i64, 1)
      sleep 1100.milliseconds
      store.increment("other:1:1", 1_i64, 60_i64, 30)
      store.hits("short:1:1").should eq(1)
    ensure
      store.close
      throttle_db_cleanup(path)
    end
  end

  it "backs Throttle rules and Throttle.hit with the primary database (`store = :db`)" do
    path = throttle_db_path
    previous_db = (Saci::Record.connection.as?(DB::Database) rescue nil)
    previous_store = Saci::Throttle.store
    Saci::Record.assign_primary(DB.open("sqlite3://#{path}"))
    begin
      Saci::Throttle.store = :db
      Saci::Throttle.store.should be_a(Saci::Throttle::DbStore)
      Saci::Throttle.hit("otp/phone", "+5519999", limit: 2, period: 10.minutes).should be_nil
      Saci::Throttle.hit("otp/phone", "+5519999", limit: 2, period: 10.minutes).should be_nil
      retry_after = Saci::Throttle.hit("otp/phone", "+5519999", limit: 2, period: 10.minutes)
      retry_after.should_not be_nil
      retry_after.not_nil!.should be <= 600
      Saci::Throttle.hit("otp/phone", "+5518888", limit: 2, period: 10.minutes).should be_nil

      count = Saci::Record.connection.scalar("SELECT COUNT(*) FROM saci_throttle_counters").as(Int64)
      count.should eq(2)

      Saci::Record::Base.transaction do
        Saci::Throttle.hit("tx", "k", limit: 5, period: 1.minute).should be_nil
      end
      Saci::Throttle.store.as(Saci::Throttle::DbStore).hits("tx:k:#{Time.utc.to_unix // 60}").should eq(1)

      Saci::Throttle.clear_counts!
      Saci::Record.connection.scalar("SELECT COUNT(*) FROM saci_throttle_counters").as(Int64).should eq(0)
    ensure
      Saci::Throttle.store = previous_store
      Saci::Record.connection.as?(DB::Database).try(&.close)
      Saci::Record.assign_primary(previous_db) if previous_db
      throttle_db_cleanup(path)
    end
  end

  it "rejects unknown store symbols and bad table names" do
    expect_raises(ArgumentError, /Unknown throttle store/) { Saci::Throttle.store = :redis }
    expect_raises(ArgumentError, /invalid table name/) { Saci::Throttle::DbStore.new(table: "bad name") }
  end

  it "creates its table from a migration helper" do
    path = throttle_db_path
    db = DB.open("sqlite3://#{path}")
    begin
      Saci::Record::Migrator.migrate(db, [CreateThrottleCountersSpec] of Saci::Record::Migration.class)
      store = Saci::Throttle::DbStore.new(db, auto_schema: false)
      store.increment("m:1:1", 1_i64, 60_i64, 30).should eq(1)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name = 'idx_saci_throttle_counters_expires_at'").as(Int64).should eq(1)
    ensure
      db.close
      throttle_db_cleanup(path)
    end
  end

  {% if env("PG_URL") %}
    it "works on PostgreSQL" do
      db = Saci::Record.establish_connection("throttle_db_spec_pg", ENV["PG_URL"])
      begin
        db.exec("DROP TABLE IF EXISTS saci_throttle_counters")
        store = Saci::Throttle::DbStore.new(database: "throttle_db_spec_pg")
        store.adapter.should eq(:postgres)
        throttle_store_examples(store)
      ensure
        db.exec("DROP TABLE IF EXISTS saci_throttle_counters")
        Saci::Record.remove_connection("throttle_db_spec_pg")
      end
    end
  {% else %}
    pending "PostgreSQL throttle store (set PG_URL at compile time)" do
    end
  {% end %}
end
