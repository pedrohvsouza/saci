require "spec"
require "../src/saci"
require "../src/saci/support/instrumentation"

{% if env("PG_URL") %}
  require "pg"
{% end %}

RAW_SQL_DB_PATH = "/tmp/saci_raw_sql_spec_#{Process.pid}.db"

class RawSqlSchool < Saci::Record::Base
  table "raw_sql_schools"
  column id : Int64, primary: true
  column name : String
  column capacity : Int32
  column public : Bool
  column opened_at : Time
end

class RawSqlVehicle < Saci::Record::Base
  table "raw_sql_vehicles"
  column id : Int64, primary: true
  column type : String
  column name : String
end

class RawSqlCar < RawSqlVehicle
end

private def raw_sql_capture(&) : Array(String)
  seen = [] of String
  sub = Saci::Notifications.subscribe("sql.saci") { |e| seen << e["sql"].to_s }
  begin
    yield
  ensure
    Saci::Notifications.unsubscribe(sub)
  end
  seen
end

describe "Saci::Record raw SQL helpers" do
  previous_primary = nil.as(DB::Database?)

  before_all do
    previous_primary = Saci::Record.database("primary") rescue nil
    File.delete(RAW_SQL_DB_PATH) if File.exists?(RAW_SQL_DB_PATH)
    Saci::Record.connection = DB.open("sqlite3://#{RAW_SQL_DB_PATH}")
    db = Saci::Record.connection.as(DB::Database)
    db.exec("CREATE TABLE raw_sql_schools (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, capacity INTEGER, public INTEGER, opened_at TEXT)")
    db.exec("CREATE TABLE raw_sql_vehicles (id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, name TEXT)")
  end

  after_all do
    previous_primary.try { |db| Saci::Record.assign_primary(db) }
    File.delete(RAW_SQL_DB_PATH) if File.exists?(RAW_SQL_DB_PATH)
  end

  before_each do
    Saci::Record.connection.as(DB::Database).exec("DELETE FROM raw_sql_schools")
    Saci::Record.connection.as(DB::Database).exec("DELETE FROM raw_sql_vehicles")
    RawSqlSchool.create!(name: "Central", capacity: 300, public: true, opened_at: Time.utc(2020, 1, 2))
    RawSqlSchool.create!(name: "Norte", capacity: 120, public: false)
  end

  it "select_all returns one hash per row keyed by column name" do
    rows = Saci::Record.select_all("SELECT name, capacity FROM raw_sql_schools WHERE capacity > ? ORDER BY name", [100])
    rows.size.should eq(2)
    rows[0].should eq({"name" => "Central", "capacity" => 300_i64} of String => Saci::Record::Value)
    rows[1].should eq({"name" => "Norte", "capacity" => 120_i64} of String => Saci::Record::Value)
    Saci::Record.select_all("SELECT name FROM raw_sql_schools WHERE name = ?", "Norte").size.should eq(1)
    Saci::Record.select_all("SELECT name FROM raw_sql_schools WHERE 1 = 0").should be_empty
  end

  it "select_value returns the first column of the first row or nil" do
    Saci::Record.select_value("SELECT count(*) FROM raw_sql_schools").should eq(2_i64)
    Saci::Record.select_value("SELECT name FROM raw_sql_schools WHERE capacity = ?", 120).should eq("Norte")
    Saci::Record.select_value("SELECT name FROM raw_sql_schools WHERE capacity = ?", [999]).should be_nil
  end

  it "select_values returns the first column of every row" do
    Saci::Record.select_values("SELECT name FROM raw_sql_schools ORDER BY name").should eq(["Central", "Norte"] of Saci::Record::Value)
  end

  it "select_rows returns generic arrays or typed tuples" do
    Saci::Record.select_rows("SELECT name, capacity FROM raw_sql_schools ORDER BY name").should eq([
      ["Central", 300_i64] of Saci::Record::Value,
      ["Norte", 120_i64] of Saci::Record::Value,
    ])
    typed = Saci::Record.select_rows("SELECT name, capacity * 1.5 FROM raw_sql_schools ORDER BY name", as: {String, Float64})
    typed.should eq([{"Central", 450.0}, {"Norte", 180.0}])
    typed.first[0].upcase.should eq("CENTRAL")
    named = Saci::Record.select_rows("SELECT name, opened_at FROM raw_sql_schools WHERE capacity < ?", [200], as: {name: String, opened_at: String?})
    named.should eq([{name: "Norte", opened_at: nil}])
  end

  it "encodes binds per adapter" do
    Saci::Record.select_value("SELECT count(*) FROM raw_sql_schools WHERE public = ?", [true]).should eq(1_i64)
  end

  it "publishes sql.saci events for every helper" do
    seen = raw_sql_capture do
      Saci::Record.select_all("SELECT 1 AS a")
      Saci::Record.select_value("SELECT 2")
      Saci::Record.select_rows("SELECT 3", as: {Int64})
      Saci::Record.exec_script(Saci::Record.connection, "SELECT 4")
      RawSqlSchool.find_by_sql("SELECT * FROM raw_sql_schools")
    end
    seen.should eq(["SELECT 1 AS a", "SELECT 2", "SELECT 3", "SELECT 4", "SELECT * FROM raw_sql_schools"])
  end

  it "find_by_sql loads typed models and keeps extra columns" do
    schools = RawSqlSchool.find_by_sql("SELECT *, capacity * 2 AS doubled FROM raw_sql_schools WHERE capacity > ? ORDER BY name", [50])
    schools.map(&.name).should eq(["Central", "Norte"])
    central = schools.first
    central.capacity.should eq(300)
    central.public.should be_true
    central.opened_at.should eq(Time.utc(2020, 1, 2))
    central["doubled"].should eq(600_i64)
    central.persisted?.should be_true
    central.changed?.should be_false
    RawSqlSchool.find_by_sql("SELECT * FROM raw_sql_schools WHERE name = ?", "Norte").first.public.should be_false
  end

  it "find_by_sql instantiates STI subclasses" do
    RawSqlCar.create!(name: "Fusca")
    RawSqlVehicle.create!(name: "Cart")
    loaded = RawSqlVehicle.find_by_sql("SELECT * FROM raw_sql_vehicles ORDER BY name")
    loaded.map(&.class.name).should eq(["RawSqlVehicle", "RawSqlCar"])
  end

  it "honors connected_to and transactions" do
    other_path = "/tmp/saci_raw_sql_spec_other_#{Process.pid}.db"
    File.delete(other_path) if File.exists?(other_path)
    other = Saci::Record.establish_connection("raw_sql_other", "sqlite3://#{other_path}")
    other.exec("CREATE TABLE raw_sql_schools (id INTEGER PRIMARY KEY, name TEXT, capacity INTEGER, public INTEGER, opened_at TEXT)")
    other.exec("INSERT INTO raw_sql_schools (name) VALUES ('Elsewhere')")
    begin
      Saci::Record.connected_to("raw_sql_other") do
        Saci::Record.select_values("SELECT name FROM raw_sql_schools").should eq(["Elsewhere"] of Saci::Record::Value)
        RawSqlSchool.find_by_sql("SELECT * FROM raw_sql_schools").map(&.name).should eq(["Elsewhere"])
      end
      Saci::Record.select_value("SELECT count(*) FROM raw_sql_schools", db: other).should eq(1_i64)
    ensure
      Saci::Record.remove_connection("raw_sql_other")
      File.delete(other_path) if File.exists?(other_path)
    end

    Saci::Record.transaction do
      RawSqlSchool.create!(name: "Inside")
      Saci::Record.select_value("SELECT count(*) FROM raw_sql_schools").should eq(3_i64)
      raise DB::Rollback.new
    end
    Saci::Record.select_value("SELECT count(*) FROM raw_sql_schools").should eq(2_i64)
  end

  {% if env("PG_URL") %}
    it "works on PostgreSQL with ? placeholders, bytea and json" do
      db = Saci::Record.establish_connection("raw_sql_pg", ENV["PG_URL"])
      begin
        Saci::Record.connected_to("raw_sql_pg") do
          Saci::Record.select_value("SELECT ?::int + ?::int", 2, 3).should eq(5)
          Saci::Record.select_value("SELECT 'a?b' || ?", ["c"]).should eq("a?bc")
          Saci::Record.select_value("SELECT json_build_object('k', ?::text)", "v").should eq(%({"k":"v"}))
          Saci::Record.select_value("SELECT decode('ff00', 'hex')").should eq(Bytes[255, 0])
          rows = Saci::Record.select_rows("SELECT g, g * 0.5 FROM generate_series(1, ?) g", [3], as: {Int32, PG::Numeric})
          rows.map { |r| r[1].to_f }.should eq([0.5, 1.0, 1.5])
          Saci::Record.select_all("SELECT ?::boolean AS t, ?::timestamptz AS at", [true, Time.utc(2024, 1, 1)]).first.should eq(
            {"t" => true, "at" => Time.utc(2024, 1, 1)} of String => Saci::Record::Value)
          Saci::Record.exec_compat(Saci::Record.connection, "DROP TABLE IF EXISTS raw_sql_schools")
          Saci::Record.exec_compat(Saci::Record.connection, "CREATE TABLE raw_sql_schools (id BIGSERIAL PRIMARY KEY, name TEXT, capacity INTEGER, public BOOLEAN, opened_at TIMESTAMP)")
          RawSqlSchool.create!(name: "PG", capacity: 10, public: true)
          RawSqlSchool.find_by_sql("SELECT *, capacity::float8 / 4 AS q FROM raw_sql_schools WHERE public = ?", [true]).map { |s| {s.name, s.capacity, s["q"]} }.should eq([{"PG", 10, 2.5}])
          Saci::Record.exec_compat(Saci::Record.connection, "DROP TABLE raw_sql_schools")
        end
      ensure
        Saci::Record.remove_connection("raw_sql_pg")
      end
    end

    it "decodes PostgreSQL numeric aggregates as BigDecimal and converts with as: Float64" do
      db = Saci::Record.establish_connection("raw_sql_num_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS raw_sql_money")
        Saci::Record.exec_compat(db, "CREATE TABLE raw_sql_money (x NUMERIC(14,2) NOT NULL)")
        Saci::Record.exec_compat(db, "INSERT INTO raw_sql_money (x) VALUES (1000.56), (234.00)")
        Saci::Record.select_value("SELECT SUM(x) FROM raw_sql_money", db: db).should eq(BigDecimal.new("1234.56"))
        Saci::Record.select_value("SELECT SUM(x) FROM raw_sql_money", as: Float64, db: db).should eq(1234.56)
        Saci::Record.select_rows("SELECT SUM(x) FROM raw_sql_money", db: db).should eq([
          [BigDecimal.new("1234.56")] of Saci::Record::Value,
        ])
        Saci::Record.select_rows("SELECT SUM(x) FROM raw_sql_money", as: {Float64}, db: db).should eq([{1234.56}])
        Saci::Record.select_rows("SELECT SUM(x) AS total FROM raw_sql_money", as: {total: Float64}, db: db).should eq([{total: 1234.56}])
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS raw_sql_money") rescue nil
        Saci::Record.remove_connection("raw_sql_num_pg")
      end
    end
  {% end %}
end
