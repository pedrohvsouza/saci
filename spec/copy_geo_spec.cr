require "spec"
require "../src/saci"
require "../src/saci/geo"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}

{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

COPY_GEO_PG = "copy_geo_pg"

class CopyGeoEdge < Saci::Record::Base
  table "copy_geo_staging.edges"
  column id : Int64, primary: true
  column geom : Saci::Geo::LineString
end

class CopyGeoBulkEdge < Saci::Record::Base
  table "copy_geo_bulk_edges"
  column id : Int64, primary: true
  column geom : Saci::Geo::LineString
end

describe "Saci::Record.copy_from with geometry values" do
  {% if env("PG_URL") %}
    it "loads LineStrings into a geometry(LineString, 4674) column directly on PostgreSQL" do
      db = Saci::Record.establish_connection(COPY_GEO_PG, ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "CREATE EXTENSION IF NOT EXISTS postgis")
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS copy_geo_staging CASCADE")
        Saci::Record.exec_compat(db, "CREATE SCHEMA copy_geo_staging")
        Saci::Record.exec_compat(db, "CREATE TABLE copy_geo_staging.edges (id BIGSERIAL PRIMARY KEY, geom geometry(LineString, 4674) NOT NULL)")
        line = Saci::Geo::LineString.new([[-46.0, -23.0], [-46.1, -23.1]])
        Saci::Record.copy_from("copy_geo_staging.edges", [:geom], [[line]], db: db).should eq(1)
        Saci::Record.select_rows("SELECT ST_SRID(geom), ST_GeometryType(geom) FROM copy_geo_staging.edges", db: db).should eq([
          [4674, "ST_LineString"] of Saci::Record::Value,
        ])

        # Hash rows infer their columns, and a model geometry column goes
        # through the same EWKT path.
        Saci::Record.exec_compat(db, "TRUNCATE copy_geo_staging.edges")
        Saci::Record.copy_from("copy_geo_staging.edges", [{geom: line}], db: db).should eq(1)
        Saci::Record.connected_to(COPY_GEO_PG) do
          CopyGeoEdge.copy_from([{geom: line}]).should eq(1)
        end
        Saci::Record.select_value("SELECT count(*) FROM copy_geo_staging.edges", db: db).should eq(2)

        Saci::Record.exec_compat(db, "DROP TABLE copy_geo_staging.edges")
        Saci::Record.exec_compat(db, "CREATE TABLE copy_geo_staging.edges (id BIGSERIAL PRIMARY KEY, geom geometry(LineString) NOT NULL)")
        Saci::Record.copy_from("copy_geo_staging.edges", [:geom], [[line]], srid: 4326, db: db).should eq(1)
        Saci::Record.select_value("SELECT ST_SRID(geom) FROM copy_geo_staging.edges", db: db).should eq(4326)

        Saci::Record.exec_compat(db, "TRUNCATE copy_geo_staging.edges")
        explicit = Saci::Geo::LineString.new([[-47.0, -22.0], [-47.1, -22.1]], srid: 4674)
        Saci::Record.copy_from("copy_geo_staging.edges", [:geom], [[explicit]], db: db).should eq(1)
        Saci::Record.select_value("SELECT ST_SRID(geom) FROM copy_geo_staging.edges", db: db).should eq(4674)
        # The geometry's own SRID wins over the srid: option.
        Saci::Record.exec_compat(db, "DROP TABLE copy_geo_staging.edges")
        Saci::Record.exec_compat(db, "CREATE TABLE copy_geo_staging.edges (id BIGSERIAL PRIMARY KEY, geom geometry(LineString, 4674) NOT NULL)")
        Saci::Record.copy_from("copy_geo_staging.edges", [:geom], [[explicit]], srid: 4326, db: db).should eq(1)
        Saci::Record.select_value("SELECT ST_SRID(geom) FROM copy_geo_staging.edges", db: db).should eq(4674)
      ensure
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS copy_geo_staging CASCADE") rescue nil
        Saci::Record.remove_connection(COPY_GEO_PG)
      end
    end
  {% end %}

  it "stores geometry values as EWKB bytes on SQLite" do
    path = "#{SPEC_TMP}/saci_copy_geo_#{Random.rand(1_000_000_000)}.db"
    db = DB.open("sqlite3://#{path}")
    begin
      db.exec("CREATE TABLE copy_geo_edges (id INTEGER PRIMARY KEY AUTOINCREMENT, geom BLOB)")
      line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4674)
      Saci::Record.copy_from("copy_geo_edges", [:geom], [[line]], db: db).should eq(1)
      Saci::Record.copy_from("copy_geo_edges", [{geom: line}], db: db).should eq(1)
      stored = Saci::Record.select_value("SELECT geom FROM copy_geo_edges WHERE id = 1", db: db).as(Bytes)
      stored.should eq(line.to_ewkb)
      Saci::Record.select_value("SELECT count(*) FROM copy_geo_edges", db: db).should eq(2)
    ensure
      db.close rescue nil
      File.delete(path) if File.exists?(path)
    end
  end

  it "bulk-inserts, upserts and copies geometry values on SQLite" do
    path = "#{SPEC_TMP}/saci_copy_geo_bulk_#{Random.rand(1_000_000_000)}.db"
    name = "copy_geo_bulk_sqlite_#{Random.rand(1_000_000_000)}"
    db = Saci::Record.establish_connection(name, "sqlite3://#{path}")
    begin
      db.exec("CREATE TABLE copy_geo_bulk_edges (id INTEGER PRIMARY KEY AUTOINCREMENT, geom BLOB NOT NULL)")
      line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4674)
      line2 = Saci::Geo::LineString.new([[1.0, 1.0], [2.0, 2.0]], srid: 4674)
      line3 = Saci::Geo::LineString.new([[2.0, 2.0], [3.0, 3.0]], srid: 4674)
      Saci::Record.connected_to(name) do
        CopyGeoBulkEdge.insert_all([{geom: line}])
        row = CopyGeoBulkEdge.first.not_nil!
        row.geom.should eq(line)
        CopyGeoBulkEdge.upsert_all([{id: row.id, geom: line2}])
        CopyGeoBulkEdge.find(row.id).geom.should eq(line2)
        CopyGeoBulkEdge.upsert(geom: line3).should be_true
        CopyGeoBulkEdge.copy_from([{geom: line}])
        CopyGeoBulkEdge.count.should eq(3_i64)
      end
    ensure
      Saci::Record.remove_connection(name)
      File.delete(path) if File.exists?(path)
    end
  end

  {% if env("PG_URL") %}
    it "bulk-inserts, upserts and copies geometry values on PostgreSQL" do
      db = Saci::Record.establish_connection("copy_geo_bulk_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "CREATE EXTENSION IF NOT EXISTS postgis")
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS copy_geo_bulk_edges")
        Saci::Record.exec_compat(db, "CREATE TABLE copy_geo_bulk_edges (id BIGSERIAL PRIMARY KEY, geom geometry(LineString, 4674) NOT NULL)")
        line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4674)
        line2 = Saci::Geo::LineString.new([[1.0, 1.0], [2.0, 2.0]], srid: 4674)
        line3 = Saci::Geo::LineString.new([[2.0, 2.0], [3.0, 3.0]], srid: 4674)
        Saci::Record.connected_to("copy_geo_bulk_pg") do
          CopyGeoBulkEdge.insert_all([{geom: line}]).should eq(1_i64)
          row = CopyGeoBulkEdge.first.not_nil!
          row.geom.should eq(line)
          CopyGeoBulkEdge.upsert_all([{id: row.id, geom: line2}])
          CopyGeoBulkEdge.find(row.id).geom.should eq(line2)
          CopyGeoBulkEdge.upsert(geom: line3).should be_true
          CopyGeoBulkEdge.copy_from([{geom: line}])
          CopyGeoBulkEdge.count.should eq(3_i64)
          Saci::Record.select_value("SELECT count(DISTINCT ST_SRID(geom)) FROM copy_geo_bulk_edges", db: db).should eq(1)
        end
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS copy_geo_bulk_edges") rescue nil
        Saci::Record.remove_connection("copy_geo_bulk_pg")
      end
    end
  {% else %}
    pending "PostgreSQL bulk geometry values (set PG_URL at compile time)" do
      raise "needs PG_URL"
    end
  {% end %}

  {% if env("MYSQL_URL") %}
    it "bulk-inserts, upserts and copies geometry values on MySQL" do
      db = Saci::Record.establish_connection("copy_geo_bulk_mysql", ENV["MYSQL_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `copy_geo_bulk_edges`")
        Saci::Record.exec_compat(db, "CREATE TABLE `copy_geo_bulk_edges` (`id` BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY, `geom` LONGBLOB NOT NULL)")
        line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4674)
        line2 = Saci::Geo::LineString.new([[1.0, 1.0], [2.0, 2.0]], srid: 4674)
        line3 = Saci::Geo::LineString.new([[2.0, 2.0], [3.0, 3.0]], srid: 4674)
        Saci::Record.connected_to("copy_geo_bulk_mysql") do
          CopyGeoBulkEdge.insert_all([{geom: line}])
          row = CopyGeoBulkEdge.first.not_nil!
          row.geom.should eq(line)
          CopyGeoBulkEdge.upsert_all([{id: row.id, geom: line2}])
          CopyGeoBulkEdge.find(row.id).geom.should eq(line2)
          CopyGeoBulkEdge.upsert(geom: line3).should be_true
          CopyGeoBulkEdge.copy_from([{geom: line}])
          CopyGeoBulkEdge.count.should eq(3_i64)
        end
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `copy_geo_bulk_edges`") rescue nil
        Saci::Record.remove_connection("copy_geo_bulk_mysql")
      end
    end
  {% else %}
    pending "MySQL bulk geometry values (set MYSQL_URL at compile time)" do
      raise "needs MYSQL_URL"
    end
  {% end %}
end
