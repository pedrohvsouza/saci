require "spec"
require "../src/saci"
require "../src/saci/recurring"

{% if env("PG_URL") %}
  require "pg"
{% end %}

class PtReading < Saci::Record::Base
  table "pt_readings"
  column id : Int64, primary: true
  column sensor : String
  column value : Float64
  column measured_at : Time
end

class PtCreateReadings < Saci::Record::Migration
  def change
    create_table :pt_readings, partition_by: {range: :measured_at} do |t|
      t.string :sensor, null: false
      t.float :value
      t.timestamptz :measured_at, null: false
      t.index [:sensor, :measured_at]
    end
    create_partition :pt_readings, :pt_readings_2026_11, from: Time.utc(2026, 11, 1), to: Time.utc(2026, 12, 1)
    create_partition :pt_readings, :pt_readings_default, default: true
    create_time_partitions :pt_readings, every: :month, ahead: 1, from: Time.utc(2025, 1, 15)
  end
end

class PtCreateEvents < Saci::Record::Migration
  def change
    create_table :pt_events, id: false, partition_by: {list: :kind} do |t|
      t.string :kind, null: false
      t.text :payload
    end
    create_partition :pt_events, :pt_events_web, in: ["web", "app"]
    create_partition :pt_events, :pt_events_other, default: true, partition_by: {hash: :payload}
    create_partition :pt_events_other, :pt_events_other_0, modulus: 2, remainder: 0
    create_partition :pt_events_other, :pt_events_other_1, modulus: 2, remainder: 1
  end
end

class PtArchiveNovember < Saci::Record::Migration
  def change
    detach_partition :pt_readings, :pt_readings_2026_11, from: Time.utc(2026, 11, 1), to: Time.utc(2026, 12, 1)
  end
end

class PtDetachWithoutBounds < Saci::Record::Migration
  def change
    detach_partition :pt_readings, :pt_readings_2026_11
  end
end

class PtSqliteCreate < Saci::Record::Migration
  def change
    create_table :pt_sqlite, partition_by: {range: :measured_at} do |t|
      t.datetime :measured_at
    end
  end
end

class PtSqlitePartition < Saci::Record::Migration
  def change
    create_partition :pt_sqlite, :pt_sqlite_2026, from: Time.utc(2026, 1, 1), to: Time.utc(2027, 1, 1)
  end
end

alias PtM = Saci::Record::Migration

PT_SQLITE_PATH = "/tmp/saci_partitions_spec_#{Process.pid}.db"

describe "table partitioning" do
  it "renders partition keys and bounds" do
    PtM.partition_key({range: :measured_at}).not_nil!.to_sql(:postgres).should eq(%(RANGE ("measured_at")))
    PtM.partition_key({list: [:region, :kind]}).not_nil!.to_sql(:postgres).should eq(%(LIST ("region", "kind")))
    PtM.partition_key({hash: "id"}).not_nil!.to_sql(:postgres).should eq(%(HASH ("id")))
    PtM.partition_key({range: "date_trunc('day', measured_at)"}).not_nil!.to_sql(:postgres).should eq(%(RANGE ((date_trunc('day', measured_at)))))
    PtM.partition_key("RANGE (measured_at)").not_nil!.to_sql(:postgres).should eq("RANGE (measured_at)")
    PtM.partition_key(nil).should be_nil
    expect_raises(ArgumentError, /exactly one of range:, list: or hash:/) { PtM.partition_key({interval: :x}) }
    expect_raises(ArgumentError, /exactly one of/) { PtM.partition_key({range: :a, list: :b}) }
    expect_raises(ArgumentError, /must start with RANGE, LIST or HASH/) { PtM.partition_key("measured_at") }

    sp = Time::Location.load("America/Sao_Paulo")
    PtM.partition_bound_sql(Time.utc(2026, 12, 1), Time.utc(2027, 1, 1)).should eq("FOR VALUES FROM ('2026-12-01 00:00:00+00:00') TO ('2027-01-01 00:00:00+00:00')")
    PtM.partition_bound_sql(Time.local(2026, 12, 1, location: sp), :maxvalue).should eq("FOR VALUES FROM ('2026-12-01 00:00:00-03:00') TO (MAXVALUE)")
    PtM.partition_bound_sql([1, :minvalue], [10, :maxvalue]).should eq("FOR VALUES FROM (1, MINVALUE) TO (10, MAXVALUE)")
    PtM.partition_bound_sql(values: ["web", "o'brien"]).should eq("FOR VALUES IN ('web', 'o''brien')")
    PtM.partition_bound_sql(modulus: 4, remainder: 3).should eq("FOR VALUES WITH (MODULUS 4, REMAINDER 3)")
    PtM.partition_bound_sql(default: true).should eq("DEFAULT")
    expect_raises(ArgumentError, /exactly one of/) { PtM.partition_bound_sql }
    expect_raises(ArgumentError, /exactly one of/) { PtM.partition_bound_sql(1, 2, default: true) }
    expect_raises(ArgumentError, /needs both from: and to:/) { PtM.partition_bound_sql(1) }
    expect_raises(ArgumentError, /remainder < modulus/) { PtM.partition_bound_sql(modulus: 2, remainder: 2) }
    expect_raises(ArgumentError, /:minvalue or :maxvalue/) { PtM.partition_bound_sql(:min, 1) }

    PtM.create_partition_sql(:postgres, "staging.readings", "readings_2026", "DEFAULT").should eq(%(CREATE TABLE "staging"."readings_2026" PARTITION OF "staging"."readings" DEFAULT))
    PtM.create_partition_sql(:postgres, :events, :events_x, "DEFAULT", if_not_exists: true, partition_by: {hash: :id}).should eq(%(CREATE TABLE IF NOT EXISTS "events_x" PARTITION OF "events" DEFAULT PARTITION BY HASH ("id")))
    PtM.detach_partition_sql(:postgres, :readings, :readings_2026, concurrently: true).should eq(%(ALTER TABLE "readings" DETACH PARTITION "readings_2026" CONCURRENTLY))
    PtM.attach_partition_sql(:postgres, :readings, :readings_2026, "DEFAULT").should eq(%(ALTER TABLE "readings" ATTACH PARTITION "readings_2026" DEFAULT))
    PtM.create_hypertable_sql(:readings, :measured_at, 7.days, if_not_exists: true).should eq(
      %(SELECT create_hypertable('"readings"'::regclass, 'measured_at', chunk_time_interval => INTERVAL '604800 seconds', if_not_exists => TRUE)))
  end

  it "computes time partition periods and names" do
    t = Time.utc(2026, 12, 9, 15, 30)
    Saci::Record.partition_period_start(t, :month).should eq(Time.utc(2026, 12, 1))
    Saci::Record.partition_period_start(t, :year).should eq(Time.utc(2026, 1, 1))
    Saci::Record.partition_period_start(t, :day).should eq(Time.utc(2026, 12, 9))
    Saci::Record.partition_period_start(t, :week).should eq(Time.utc(2026, 12, 7))
    sp = Time::Location.load("America/Sao_Paulo")
    Saci::Record.partition_period_start(Time.utc(2026, 12, 1, 2, 0), :month, sp).should eq(Time.local(2026, 11, 1, location: sp))
    Saci::Record.time_partition_name("staging.readings", Time.utc(2026, 12, 1), :month).should eq("readings_2026_12")
    Saci::Record.time_partition_name(:readings, Time.utc(2026, 12, 7), :week).should eq("readings_2026_12_07")
    Saci::Record.time_partition_name(:readings, Time.utc(2026, 1, 1), :year).should eq("readings_2026")
    expect_raises(ArgumentError, /partition period/) { Saci::Record.partition_period_start(t, :hour) }
  end

  it "raises a clear error on SQLite" do
    db = Saci::Record.establish_connection("pt_sqlite", "sqlite3://#{PT_SQLITE_PATH}")
    begin
      expect_raises(ArgumentError, /table partitioning needs PostgreSQL \(adapter: sqlite\)/) { PtSqliteCreate.new(db).up }
      Saci::Record.table_exists?("pt_sqlite", db).should be_false
      expect_raises(ArgumentError, /needs PostgreSQL/) { PtSqlitePartition.new(db).up }
      expect_raises(ArgumentError, /needs PostgreSQL/) { Saci::Record.create_time_partitions(:pt_sqlite, db: db) }
      expect_raises(ArgumentError, /needs PostgreSQL/) { Saci::Record.prune_time_partitions(:pt_sqlite, older_than: 1.month, db: db) }
      expect_raises(ArgumentError, /needs PostgreSQL/) { Saci::Record.detach_partition(:a, :b, db: db) }
      expect_raises(ArgumentError, /TimescaleDB needs PostgreSQL/) { Saci::Record.create_hypertable(:a, :t, db: db) }
      Saci::Record.partitioned?("anything", db).should be_false
      Saci::Record.partitions("anything", db).should be_empty
      Saci::Record.timescaledb?(db).should be_false
      table = Saci::Record::Schema::TableInfo.new("pt_x", [Saci::Record::ColumnDef.new("t", :datetime, false, nil, false)], partition_by: "RANGE (t)")
      expect_raises(ArgumentError, /Partitioned tables \(pt_x\) can only be loaded into PostgreSQL/) { Saci::Record::Schema.load(db, [table]) }
    ensure
      db.close
      File.delete?(PT_SQLITE_PATH)
    end
  end

  it "loads composite primary keys as a table constraint" do
    db = Saci::Record.establish_connection("pt_sqlite_pk", "sqlite3://#{PT_SQLITE_PATH}")
    begin
      cols = [
        Saci::Record::ColumnDef.new("a", :integer, false, nil, true),
        Saci::Record::ColumnDef.new("b", :string, false, nil, true),
      ]
      Saci::Record::Schema.load(db, [Saci::Record::Schema::TableInfo.new("pt_pairs", cols)])
      Saci::Record.exec_compat(db, "INSERT INTO pt_pairs (a, b) VALUES (1, 'x'), (1, 'y')")
      Saci::Record.select_value("SELECT sql FROM sqlite_master WHERE name = 'pt_pairs'", db: db).to_s.should contain(%(PRIMARY KEY ("a", "b")))
      Saci::Record.columns("pt_pairs", db).select(&.primary_key).map(&.name).should eq(["a", "b"])
    ensure
      db.close
      File.delete?(PT_SQLITE_PATH)
    end
  end

  {% if env("PG_URL") %}
    it "creates, fills, introspects, detaches, attaches, dumps, reloads and cleans partitioned tables on PostgreSQL" do
      db = Saci::Record.establish_connection("pt_pg", ENV["PG_URL"])
      drop = -> do
        %w[pt_readings pt_readings_2026_11 pt_events].each { |t| Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS #{t} CASCADE") }
        Saci::Record.exec_compat(db, "DELETE FROM schema_migrations WHERE name LIKE 'Pt%'") rescue nil
        nil
      end
      drop.call
      begin
        migrations = [PtCreateReadings, PtCreateEvents] of Saci::Record::Migration.class
        Saci::Record::Migrator.migrate(db, migrations)

        Saci::Record.partitioned?("pt_readings", db).should be_true
        Saci::Record.partitioned?("pt_readings_2026_11", db).should be_false
        Saci::Record.partition_key("pt_readings", db).should eq("RANGE (measured_at)")
        Saci::Record.partitions("pt_readings", db).map { |p| {p.name, p.bound} }.should eq([
          {"pt_readings_2025_01", "FOR VALUES FROM ('2025-01-01 00:00:00+00') TO ('2025-02-01 00:00:00+00')"},
          {"pt_readings_2025_02", "FOR VALUES FROM ('2025-02-01 00:00:00+00') TO ('2025-03-01 00:00:00+00')"},
          {"pt_readings_2026_11", "FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00')"},
          {"pt_readings_default", "DEFAULT"},
        ])
        Saci::Record.partitions("pt_events", db).map { |p| {p.name, p.parent, p.partition_by} }.should eq([
          {"pt_events_other", "pt_events", "HASH (payload)"},
          {"pt_events_other_0", "pt_events_other", nil},
          {"pt_events_other_1", "pt_events_other", nil},
          {"pt_events_web", "pt_events", nil},
        ])
        Saci::Record.table_exists?("pt_readings", db).should be_true
        Saci::Record.columns("pt_readings", db).select(&.primary_key).map(&.name).should eq(["id", "measured_at"])

        Saci::Record.connected_to("pt_pg") do
          PtReading.create!(sensor: "a", value: 1.0, measured_at: Time.utc(2026, 11, 15))
          PtReading.create!(sensor: "a", value: 2.0, measured_at: Time.utc(2027, 3, 1))
          PtReading.count.should eq(2)
          PtReading.where(sensor: "a").order(:measured_at).map(&.value).should eq([1.0, 2.0])
        end
        Saci::Record.select_value("SELECT count(*) FROM pt_readings_2026_11", db: db).should eq(1)
        Saci::Record.select_value("SELECT count(*) FROM pt_readings_default", db: db).should eq(1)
        Saci::Record.exec_compat(db, "INSERT INTO pt_events (kind, payload) VALUES ('web', 'x'), ('sms', 'y'), ('sms', 'z')")
        Saci::Record.select_value("SELECT count(*) FROM pt_events_other_0", db: db).as(Int64).should be < 3

        expect_raises(ArgumentError, /not a partitioned table/) { Saci::Record.create_time_partitions(:pt_readings_2026_11, db: db) }
        Saci::Record.exec_compat(db, "DELETE FROM pt_readings_default")
        created = Saci::Record.create_time_partitions(:pt_readings, every: :month, ahead: 2, from: Time.utc(2026, 11, 20), db: db)
        created.should eq(["pt_readings_2026_12", "pt_readings_2027_01"])
        Saci::Record.create_time_partitions(:pt_readings, ahead: 2, from: Time.utc(2026, 11, 20), db: db).should be_empty
        Saci::Record.exec_compat(db, "INSERT INTO pt_readings (sensor, value, measured_at) VALUES ('b', 3, '2027-01-31 23:00:00+00')")
        Saci::Record.select_value("SELECT count(*) FROM pt_readings_2027_01", db: db).should eq(1)

        Saci::Record.exec_compat(db, "CREATE INDEX pt_readings_2027_01_value ON pt_readings_2027_01 (value)")
        dump = Saci::Record::Schema.dump(db, ENV["PG_URL"])
        dump.should contain(%(partition_by: "RANGE (measured_at)"))
        dump.should contain(%q[Saci::Record::Schema::PartitionInfo.new("pt_readings_2027_01", "pt_readings", "FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00')", indexes: ] + "[")
        dump.should contain(%(Saci::Record::Schema::PartitionInfo.new("pt_events_other", "pt_events", "DEFAULT", partition_by: "HASH (payload)")))
        dump.should_not contain("TableInfo.new(\n    \"pt_readings_2026_11\"")
        snapshot = Saci::Record::Schema.introspect(db).select { |t| t.name.starts_with?("pt_") }
        snapshot.map(&.name).should eq(["pt_events", "pt_readings"])
        readings = snapshot.find! { |t| t.name == "pt_readings" }
        readings.partitions.map(&.name).should eq(["pt_readings_2025_01", "pt_readings_2025_02", "pt_readings_2026_11", "pt_readings_2026_12", "pt_readings_2027_01", "pt_readings_default"])
        readings.partitions.find! { |p| p.name == "pt_readings_2027_01" }.indexes.map(&.name).should eq(["pt_readings_2027_01_value"])
        readings.indexes.map(&.columns).should eq([["sensor", "measured_at"]])

        Saci::Record::Schema.load(db, snapshot)
        Saci::Record.partitions("pt_readings", db).size.should eq(6)
        Saci::Record.partitions("pt_events", db).size.should eq(4)
        Saci::Record.index_exists?("pt_readings_2027_01", db: db, name: "pt_readings_2027_01_value").should be_true
        Saci::Record.columns("pt_readings", db).select(&.primary_key).map(&.name).should eq(["id", "measured_at"])
        reloaded = Saci::Record::Schema.introspect(db).select { |t| t.name.starts_with?("pt_") }
        Saci::Record::Schema.dump(db, ENV["PG_URL"]).should eq(dump)
        reloaded.find! { |t| t.name == "pt_readings" }.partitions.map(&.bound).should eq(readings.partitions.map(&.bound))

        Saci::Record.exec_compat(db, "INSERT INTO pt_readings (sensor, value, measured_at) VALUES ('a', 1, '2026-11-02 00:00:00+00'), ('a', 1, '2026-12-02 00:00:00+00')")
        Saci::Record::Migrator.migrate(db, [PtArchiveNovember] of Saci::Record::Migration.class)
        Saci::Record.partitions("pt_readings", db).map(&.name).should_not contain("pt_readings_2026_11")
        Saci::Record.table_exists?("pt_readings_2026_11", db).should be_true
        Saci::Record.select_value("SELECT count(*) FROM pt_readings", db: db).should eq(1)
        Saci::Record::Schema.introspect(db).map(&.name).should contain("pt_readings_2026_11")

        Saci::Record.clean_database!(db)
        Saci::Record.select_value("SELECT count(*) FROM pt_readings_2026_11", db: db).should eq(0)
        Saci::Record.select_value("SELECT count(*) FROM pt_readings_2026_12", db: db).should eq(0)
        Saci::Record.select_value("SELECT count(*) FROM pt_events", db: db).should eq(0)

        Saci::Record::Migrator.rollback(db, [PtArchiveNovember] of Saci::Record::Migration.class)
        Saci::Record.partitions("pt_readings", db).map(&.name).should contain("pt_readings_2026_11")
        Saci::Record.detach_partition(:pt_readings, :pt_readings_2026_11, db: db)
        Saci::Record.attach_partition(:pt_readings, :pt_readings_2026_11, from: Time.utc(2026, 11, 1), to: Time.utc(2026, 12, 1), db: db)
        Saci::Record.partitions("pt_readings", db).size.should eq(6)
        expect_raises(Saci::Record::IrreversibleMigration, /without its bounds/) { PtDetachWithoutBounds.new(db).down }

        Saci::Record::Migrator.rollback(db, migrations, steps: 2)
        Saci::Record.table_exists?("pt_readings", db).should be_false
        Saci::Record.table_exists?("pt_events_web", db).should be_false
      ensure
        drop.call
      end
    end

    it "prunes old time partitions with dry-run and detach modes on PostgreSQL" do
      db = Saci::Record.establish_connection("pt_ret_pg", ENV["PG_URL"])
      cleanup = -> do
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS pt_ret_readings CASCADE")
        %w[pt_ret_readings_2025_01 pt_ret_readings_2025_02 pt_ret_readings_2025_03
          pt_ret_readings_2025_04 pt_ret_readings_2025_05 pt_ret_readings_2025_06].each do |t|
          Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS #{t} CASCADE")
        end
        nil
      end
      cleanup.call
      begin
        Saci::Record.exec_compat(db, "CREATE TABLE pt_ret_readings (measured_at TIMESTAMPTZ NOT NULL) PARTITION BY RANGE (measured_at)")
        created = Saci::Record.create_time_partitions(:pt_ret_readings, every: :month, ahead: 5, from: Time.utc(2025, 1, 15), db: db)
        created.should eq(%w[pt_ret_readings_2025_01 pt_ret_readings_2025_02 pt_ret_readings_2025_03 pt_ret_readings_2025_04 pt_ret_readings_2025_05 pt_ret_readings_2025_06])

        planned = Saci::Record.prune_time_partitions(:pt_ret_readings, older_than: 3.months, now: Time.utc(2025, 5, 1), dry_run: true, db: db)
        planned.should eq(["pt_ret_readings_2025_01"])
        Saci::Record.table_exists?("pt_ret_readings_2025_01", db).should be_true

        dropped = Saci::Record.prune_time_partitions(:pt_ret_readings, older_than: 3.months, now: Time.utc(2025, 5, 1), db: db)
        dropped.should eq(["pt_ret_readings_2025_01"])
        Saci::Record.table_exists?("pt_ret_readings_2025_01", db).should be_false

        detached = Saci::Record.prune_time_partitions(:pt_ret_readings, before: Time.utc(2025, 4, 1), detach: true, db: db)
        detached.should eq(%w[pt_ret_readings_2025_02 pt_ret_readings_2025_03])
        Saci::Record.partitions("pt_ret_readings", db).map(&.name).should eq(%w[pt_ret_readings_2025_04 pt_ret_readings_2025_05 pt_ret_readings_2025_06])
        Saci::Record.table_exists?("pt_ret_readings_2025_02", db).should be_true
        Saci::Record.table_exists?("pt_ret_readings_2025_03", db).should be_true

        Saci::Record.drop_time_partitions(:pt_ret_readings, 1.month, now: Time.utc(2025, 6, 1), db: db).should eq(["pt_ret_readings_2025_04"])
      ensure
        cleanup.call
        Saci::Record.remove_connection("pt_ret_pg")
      end
    end

    it "keeps partitions created ahead from a recurring entry on PostgreSQL" do
      db = Saci::Record.establish_connection("pt_pg", ENV["PG_URL"])
      Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS pt_ticks CASCADE")
      Saci::Recurring.reset!
      begin
        Saci::Record.exec_compat(db, "CREATE TABLE pt_ticks (at date NOT NULL) PARTITION BY RANGE (at)")
        entry = Saci::Recurring.maintain_partitions(:pt_ticks, every: :day, ahead: 1, cron: "0 1 * * *", time_zone: "America/Sao_Paulo", db: db)
        entry.name.should eq("partitions:pt_ticks")
        entry.time_zone.name.should eq("America/Sao_Paulo")
        entry.next_due = Time.utc - 1.second
        Saci::Recurring.run_due.should eq(1)
        Saci::Recurring.last_run("partitions:pt_ticks").not_nil!.status.should eq("succeeded")
        today = Time.utc.in(Time::Location.load("America/Sao_Paulo"))
        names = Saci::Record.partitions("pt_ticks", db).map(&.name)
        names.size.should eq(2)
        names.first.should eq("pt_ticks_#{today.to_s("%Y_%m_%d")}")
        Saci::Record.exec_compat(db, "INSERT INTO pt_ticks (at) VALUES (?)", [today.to_s("%Y-%m-%d")] of Saci::Record::Value)
        expect_raises(ArgumentError, /partition period/) { Saci::Recurring.maintain_partitions(:pt_ticks, every: :hour) }
      ensure
        Saci::Recurring.reset!
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS pt_ticks CASCADE")
      end
    end

    it "guards create_hypertable behind the timescaledb extension" do
      db = Saci::Record.establish_connection("pt_pg", ENV["PG_URL"])
      unless Saci::Record.timescaledb?(db)
        expect_raises(ArgumentError, /timescaledb extension is not installed/) { Saci::Record.create_hypertable(:pt_readings, :measured_at, db: db) }
      end
    end
  {% else %}
    pending "PostgreSQL partitioning (set PG_URL at compile time)" do
    end
  {% end %}
end
