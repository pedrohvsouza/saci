require "spec"
require "../src/saci"

{% if env("PG_URL") %}
  require "pg"
{% end %}

MV_DB_PATH = "/tmp/saci_materialized_views_spec_#{Process.pid}.db"

class MvSchool < Saci::Record::Base
  table "mv_schools"
  column id : Int64, primary: true
  column sector : String
  column capacity : Int32
end

class MvSectorTotal < Saci::Record::Base
  table "mv_sector_totals"
  read_only
  column sector : String, primary: true
  column capacity : Int64
end

class MvCreateTotals < Saci::Record::Migration
  def change
    create_materialized_view :mv_sector_totals,
      "SELECT sector, SUM(capacity)::bigint AS capacity FROM mv_schools GROUP BY sector",
      with_data: false
    add_index :mv_sector_totals, :sector, unique: true
  end
end

private def mv_sqlite : DB::Database
  Saci::Record.connection.as(DB::Database)
end

describe "read-only models and materialized views" do
  previous_primary = nil.as(DB::Database?)

  before_all do
    previous_primary = Saci::Record.database("primary") rescue nil
    File.delete(MV_DB_PATH) if File.exists?(MV_DB_PATH)
    Saci::Record.connection = DB.open("sqlite3://#{MV_DB_PATH}")
    mv_sqlite.exec("CREATE TABLE mv_schools (id INTEGER PRIMARY KEY AUTOINCREMENT, sector TEXT, capacity INTEGER)")
    mv_sqlite.exec("CREATE VIEW mv_sector_totals AS SELECT sector, SUM(capacity) AS capacity FROM mv_schools GROUP BY sector")
  end

  after_all do
    previous_primary.try { |db| Saci::Record.assign_primary(db) }
    File.delete(MV_DB_PATH) if File.exists?(MV_DB_PATH)
  end

  before_each do
    mv_sqlite.exec("DELETE FROM mv_schools")
    MvSchool.create!(sector: "A", capacity: 100)
    MvSchool.create!(sector: "A", capacity: 50)
    MvSchool.create!(sector: "B", capacity: 10)
  end

  it "queries a read-only model backed by a view" do
    MvSectorTotal.read_only?.should be_true
    MvSchool.read_only?.should be_false
    MvSectorTotal.order(:sector).map { |t| {t.sector, t.capacity} }.should eq([{"A", 150_i64}, {"B", 10_i64}])
    MvSectorTotal.find("B").capacity.should eq(10)
    MvSectorTotal.find_by_sql("SELECT * FROM mv_sector_totals WHERE capacity > ?", [20]).map(&.sector).should eq(["A"])
  end

  it "raises ReadOnlyRecord on every write to a read-only model" do
    total = MvSectorTotal.find("A")
    total.readonly?.should be_true
    total.capacity = 1_i64
    expect_raises(Saci::Record::ReadOnlyRecord, /MvSectorTotal is marked as read-only/) { total.save }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.save! }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.update(capacity: 2_i64) }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.update_columns(capacity: 2_i64) }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.update_column(:capacity, 2_i64) }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.touch }
    expect_raises(Saci::Record::ReadOnlyRecord) { total.destroy }
    expect_raises(Saci::Record::ReadOnlyRecord) { MvSectorTotal.create(sector: "C") }
    MvSectorTotal.count.should eq(2)
  end

  it "marks records loaded through readonly or readonly! as read-only" do
    school = MvSchool.readonly.where(sector: "B").first.not_nil!
    school.readonly?.should be_true
    expect_raises(Saci::Record::ReadOnlyRecord) { school.update(capacity: 1) }
    MvSchool.where(sector: "B").first.not_nil!.readonly?.should be_false
    other = MvSchool.find_by!(sector: "B")
    other.readonly!.readonly?.should be_true
    expect_raises(Saci::Record::ReadOnlyRecord) { other.destroy }
    MvSchool.find_by!(sector: "B").capacity.should eq(10)
  end

  it "checks a view-backed model against the view's columns" do
    warnings = Saci::Record.check_schema!(mv_sqlite, [MvSchool, MvSectorTotal] of Saci::Record::Base.class)
    warnings.should be_empty
    Saci::Record.data_source_exists?("mv_sector_totals", mv_sqlite).should be_true
  end

  it "rejects materialized views outside PostgreSQL with a clear error" do
    Saci::Record.materialized_view_exists?("mv_sector_totals", mv_sqlite).should be_false
    Saci::Record.materialized_views(mv_sqlite).should be_empty
    Saci::Record::Schema.materialized_views(mv_sqlite).should be_empty
    expect_raises(ArgumentError, /Materialized views need PostgreSQL \(got sqlite\)/) do
      Saci::Record::Migrator.migrate(mv_sqlite, [MvCreateTotals] of Saci::Record::Migration.class)
    end
    expect_raises(ArgumentError, /need PostgreSQL/) { MvSectorTotal.refresh_materialized_view }
    expect_raises(ArgumentError, /need PostgreSQL/) { Saci::Record.refresh_materialized_view("x") }
  end

  it "builds PostgreSQL materialized view SQL" do
    m = Saci::Record::Migration
    m.create_materialized_view_sql(:postgres, "mv", "SELECT 1 AS x;", with_data: false).should eq(%(CREATE MATERIALIZED VIEW "mv" AS SELECT 1 AS x WITH NO DATA))
    m.create_materialized_view_sql(:postgres, "mv", "SELECT 1", if_not_exists: true).should eq(%(CREATE MATERIALIZED VIEW IF NOT EXISTS "mv" AS SELECT 1 WITH DATA))
    m.refresh_materialized_view_sql(:postgres, "mv", concurrently: true).should eq(%(REFRESH MATERIALIZED VIEW CONCURRENTLY "mv"))
    m.refresh_materialized_view_sql(:postgres, "mv", with_data: false).should eq(%(REFRESH MATERIALIZED VIEW "mv" WITH NO DATA))
    m.drop_materialized_view_sql(:postgres, "mv", if_exists: true, cascade: true).should eq(%(DROP MATERIALIZED VIEW IF EXISTS "mv" CASCADE))
    expect_raises(ArgumentError, /concurrently/) { m.refresh_materialized_view_sql(:postgres, "mv", concurrently: true, with_data: false) }
  end

  {% if env("PG_URL") %}
    it "creates, refreshes, introspects, dumps and reloads materialized views on PostgreSQL" do
      db = Saci::Record.establish_connection("mv_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP MATERIALIZED VIEW IF EXISTS mv_sector_totals")
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS mv_schools")
        Saci::Record.exec_compat(db, %(DELETE FROM schema_migrations WHERE name = 'MvCreateTotals')) rescue nil
        Saci::Record.exec_compat(db, "CREATE TABLE mv_schools (id BIGSERIAL PRIMARY KEY, sector TEXT, capacity INTEGER)")
        Saci::Record::Migrator.migrate(db, [MvCreateTotals] of Saci::Record::Migration.class)

        Saci::Record.connected_to("mv_pg") do
          MvSchool.create!(sector: "A", capacity: 100)
          MvSchool.create!(sector: "B", capacity: 10)
          Saci::Record.materialized_view_exists?("mv_sector_totals").should be_true
          Saci::Record.materialized_view_exists?("public.mv_sector_totals").should be_true
          Saci::Record.materialized_view_exists?("mv_schools").should be_false
          Saci::Record.data_source_exists?("mv_sector_totals").should be_true
          Saci::Record.table_exists?("mv_sector_totals").should be_false
          info = Saci::Record.materialized_views.find! { |v| v.name == "mv_sector_totals" }
          info.populated.should be_false
          info.sql.should contain("GROUP BY")
          expect_raises(Exception, /has not been populated/) { MvSectorTotal.count }

          MvSectorTotal.refresh_materialized_view
          MvSectorTotal.order(:sector).map { |t| {t.sector, t.capacity} }.should eq([{"A", 100_i64}, {"B", 10_i64}])
          MvSchool.create!(sector: "A", capacity: 1)
          MvSectorTotal.find("A").capacity.should eq(100)
          MvSectorTotal.refresh_materialized_view(concurrently: true)
          MvSectorTotal.find("A").capacity.should eq(101)
          expect_raises(Saci::Record::ReadOnlyRecord) { MvSectorTotal.find("A").destroy }

          Saci::Record.check_schema!(Saci::Record.connection, [MvSchool, MvSectorTotal] of Saci::Record::Base.class, "primary").should be_empty
        end

        snap = Saci::Record::Schema.materialized_views(db).find! { |v| v.name == "mv_sector_totals" }
        snap.with_data.should be_true
        snap.indexes.map { |ix| {ix.name, ix.columns, ix.unique} }.should eq([{"index_mv_sector_totals_on_sector", ["sector"], true}])
        dump = Saci::Record::Schema.dump(db, ENV["PG_URL"])
        dump.should contain("SCHEMA_MATERIALIZED_VIEWS = [")
        dump.should contain(%(Saci::Record::Schema::IndexInfo.new("index_mv_sector_totals_on_sector", ["sector"] of String, true)))
        dump.should contain("Saci::Record::Schema.load_materialized_views(db, SCHEMA_MATERIALIZED_VIEWS)")

        tables = Saci::Record::Schema.introspect(db).select { |t| t.name == "mv_schools" }
        Saci::Record::Schema.load(db, tables)
        Saci::Record.materialized_view_exists?("mv_sector_totals", db).should be_false
        Saci::Record::Schema.load_materialized_views(db, [snap])
        Saci::Record.materialized_view_exists?("mv_sector_totals", db).should be_true
        Saci::Record::Schema.materialized_views(db).find! { |v| v.name == "mv_sector_totals" }.indexes.size.should eq(1)

        Saci::Record::Migrator.rollback(db, [MvCreateTotals] of Saci::Record::Migration.class)
        Saci::Record.materialized_view_exists?("mv_sector_totals", db).should be_false
      ensure
        Saci::Record.exec_compat(db, "DROP MATERIALIZED VIEW IF EXISTS mv_sector_totals")
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS mv_schools")
        Saci::Record.remove_connection("mv_pg")
      end
    end

    it "loads and drops views and materialized views in dependency order" do
      db = Saci::Record.establish_connection("mv_chain_pg", ENV["PG_URL"])
      mv_names = ["mv_chain_z_base", "mv_chain_a_copy", "mv_chain_b_on_view"]
      view_names = ["mv_chain_z_live", "mv_chain_a_on_view", "mv_chain_a_on_mv", "mv_chain_a_on_b_on_view"]
      cleanup = -> do
        mv_names.each { |n| Saci::Record.exec_compat(db, "DROP MATERIALIZED VIEW IF EXISTS #{n} CASCADE") rescue nil }
        view_names.each { |n| Saci::Record.exec_compat(db, "DROP VIEW IF EXISTS #{n} CASCADE") rescue nil }
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS mv_chain_schools CASCADE") rescue nil
      end
      begin
        cleanup.call
        Saci::Record.exec_compat(db, "CREATE TABLE mv_chain_schools (id BIGSERIAL PRIMARY KEY, sector TEXT NOT NULL, capacity INTEGER NOT NULL)")
        Saci::Record.exec_compat(db, "INSERT INTO mv_chain_schools (sector, capacity) VALUES ('A', 100), ('A', 50), ('B', 10)")
        Saci::Record.exec_compat(db, "CREATE MATERIALIZED VIEW mv_chain_z_base AS SELECT sector, SUM(capacity)::bigint AS capacity FROM mv_chain_schools GROUP BY sector WITH DATA")
        Saci::Record.exec_compat(db, "CREATE MATERIALIZED VIEW mv_chain_a_copy AS SELECT sector, capacity FROM mv_chain_z_base WITH DATA")
        Saci::Record.exec_compat(db, "CREATE VIEW mv_chain_z_live AS SELECT sector, capacity FROM mv_chain_schools WHERE capacity > 20")
        Saci::Record.exec_compat(db, "CREATE VIEW mv_chain_a_on_view AS SELECT sector FROM mv_chain_z_live")
        Saci::Record.exec_compat(db, "CREATE VIEW mv_chain_a_on_mv AS SELECT sector, capacity FROM mv_chain_z_base WHERE capacity > 20")
        Saci::Record.exec_compat(db, "CREATE MATERIALIZED VIEW mv_chain_b_on_view AS SELECT COUNT(*)::bigint AS n FROM mv_chain_z_live WITH DATA")
        Saci::Record.exec_compat(db, "CREATE VIEW mv_chain_a_on_b_on_view AS SELECT n FROM mv_chain_b_on_view")

        tables = Saci::Record::Schema.introspect(db).select { |t| t.name == "mv_chain_schools" }
        views = Saci::Record::Schema.views(db).select(&.name.starts_with?("mv_chain_"))
        mvs = Saci::Record::Schema.materialized_views(db).select(&.name.starts_with?("mv_chain_"))
        views.map(&.name).should eq(view_names.sort)
        mvs.map(&.name).should eq(mv_names.sort)
        Saci::Record.scalar_compat(db, "SELECT capacity FROM mv_chain_a_copy WHERE sector = 'A'").should eq(150_i64)
        Saci::Record.scalar_compat(db, "SELECT n FROM mv_chain_b_on_view").should eq(2_i64)
        Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM mv_chain_a_on_b_on_view").should eq(1_i64)

        dump = Saci::Record::Schema.dump(db, ENV["PG_URL"])
        dump.should contain("SCHEMA_VIEWS = [")
        dump.should contain("SCHEMA_MATERIALIZED_VIEWS = [")
        dump.should contain("Saci::Record::Schema.load_relations(db, SCHEMA_VIEWS, SCHEMA_MATERIALIZED_VIEWS)")
        dump.should_not contain("Saci::Record::Schema.load_views(db, SCHEMA_VIEWS)")
        dump.should_not contain("Saci::Record::Schema.load_materialized_views(db")

        # Drop everything and reload exactly like the dumped schema does.
        Saci::Record::Schema.drop_materialized_views(db, mvs)
        Saci::Record::Schema.drop_views(db, views)
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS mv_chain_schools")
        Saci::Record.materialized_view_exists?("mv_chain_z_base", db).should be_false
        Saci::Record::Introspection.view_exists?(db, "mv_chain_z_live").should be_false
        Saci::Record::Schema.load(db, tables)
        Saci::Record.exec_compat(db, "INSERT INTO mv_chain_schools (sector, capacity) VALUES ('A', 100), ('A', 50), ('B', 10)")
        Saci::Record::Schema.load_relations(db, views, mvs)
        Saci::Record::Schema.views(db).select(&.name.starts_with?("mv_chain_")).map(&.name).should eq(view_names.sort)
        Saci::Record::Schema.materialized_views(db).select(&.name.starts_with?("mv_chain_")).map(&.name).should eq(mv_names.sort)
        Saci::Record.scalar_compat(db, "SELECT capacity FROM mv_chain_a_copy WHERE sector = 'A'").should eq(150_i64)
        Saci::Record.scalar_compat(db, "SELECT n FROM mv_chain_b_on_view").should eq(2_i64)
        Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM mv_chain_a_on_b_on_view").should eq(1_i64)
        Saci::Record::Schema.dump(db, ENV["PG_URL"]).should eq(dump)

        # Existing per-kind APIs still resolve dependencies within their kind.
        Saci::Record::Schema.drop_materialized_views(db, mvs)
        Saci::Record::Schema.load_materialized_views(db, mvs)
        Saci::Record.materialized_view_exists?("mv_chain_a_copy", db).should be_true
        Saci::Record.materialized_view_exists?("mv_chain_b_on_view", db).should be_true
        # Dropping the materialized views above cascaded to the views built
        # on them; `load_views` recreates the missing ones.
        Saci::Record::Schema.load_views(db, views)
        Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM mv_chain_a_on_b_on_view").should eq(1_i64)
        Saci::Record::Introspection.view_exists?(db, "mv_chain_a_on_mv").should be_true
      ensure
        cleanup.call
        Saci::Record.remove_connection("mv_chain_pg")
      end
    end
  {% end %}
end
