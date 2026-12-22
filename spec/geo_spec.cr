require "spec"
require "compress/gzip"
require "../src/saci"
require "../src/saci/geo"

{% if env("PG_URL") %}
  require "pg"
{% end %}

{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

private def square(x0 : Float64, y0 : Float64, size : Float64) : Array(Saci::Geo::Position)
  [[x0, y0], [x0 + size, y0], [x0 + size, y0 + size], [x0, y0 + size], [x0, y0]]
end

private def roundtrip(geom : Saci::Geo::Geometry) : Nil
  Saci::Geo::Geometry.from_wkb(geom.to_ewkb).should eq(geom)
  Saci::Geo::Geometry.from_hex(geom.to_ewkb_hex).should eq(geom)
  iso = Saci::Geo::Geometry.from_wkb(geom.to_wkb)
  iso.srid.should be_nil
  iso.to_wkt.should eq(geom.to_wkt)
end

describe Saci::Geo::WKB do
  it "matches the bytes PostGIS produces for a point" do
    point = Saci::Geo::Point.new(1, 2, srid: 4326)
    point.to_ewkb_hex.should eq("0101000020E6100000000000000000F03F0000000000000040")
    point.to_wkb.hexstring.upcase.should eq("0101000000000000000000F03F0000000000000040")
    Saci::Geo::Point.new(1, 2, 3).to_wkb.hexstring.upcase.should eq("01E9030000000000000000F03F00000000000000400000000000000840")
    Saci::Geo::Point.new(1, 2, 3).to_ewkb.hexstring.upcase.should eq("0101000080000000000000F03F00000000000000400000000000000840")
  end

  it "reads big-endian, ISO and EWKB variants" do
    big = Saci::Geo::Geometry.from_hex("00000000013FF00000000000004000000000000000").as(Saci::Geo::Point)
    {big.x, big.y, big.srid}.should eq({1.0, 2.0, nil})
    z = Saci::Geo::Geometry.from_hex("01E9030000000000000000F03F00000000000000400000000000000840").as(Saci::Geo::Point)
    {z.has_z?, z.z}.should eq({true, 3.0})
    ewkb = Saci::Geo::Geometry.from_hex("\\x0101000020E6100000000000000000F03F0000000000000040")
    ewkb.srid.should eq(4326)
    m = Saci::Geo::Geometry.from_wkb(Saci::Geo::Point.new([1.0, 2.0, 9.0], m: true).to_wkb).as(Saci::Geo::Point)
    {m.has_z?, m.has_m?, m.m}.should eq({false, true, 9.0})
  end

  it "round-trips every geometry type with SRID and dimensions" do
    poly = Saci::Geo::Polygon.new([square(0.0, 0.0, 10.0), square(2.0, 2.0, 1.0)], srid: 4674)
    roundtrip(Saci::Geo::Point.new(-46.99, -22.97, srid: 4674))
    roundtrip(Saci::Geo::Point.new(1, 2, 3, m: 4, srid: 4326))
    roundtrip(Saci::Geo::Point.empty(4326))
    roundtrip(Saci::Geo::LineString.new([[0.0, 0.0, 1.0], [1.5, 2.5, 2.0]], srid: 31983))
    roundtrip(poly)
    roundtrip(Saci::Geo::MultiPoint.new([[0.0, 0.0], [1.0, 1.0]], srid: 4326))
    roundtrip(Saci::Geo::MultiLineString.new([[[0.0, 0.0], [1.0, 1.0]], [[2.0, 2.0], [3.0, 3.0]]]))
    roundtrip(Saci::Geo::MultiPolygon.new([poly.rings, [square(20.0, 20.0, 1.0)]], srid: 4674))
    roundtrip(Saci::Geo::GeometryCollection.new([Saci::Geo::Point.new(1, 2), poly] of Saci::Geo::Geometry, srid: 4674))
    roundtrip(Saci::Geo::MultiPolygon.new([] of Saci::Geo::Polygon, srid: 4674))
  end

  it "gives members the collection's SRID" do
    multi = Saci::Geo::Geometry.from_wkb(Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)]], srid: 4674).to_ewkb).as(Saci::Geo::MultiPolygon)
    multi.srid.should eq(4674)
    multi.polygons.first.srid.should eq(4674)
    multi.srid = 4326
    multi[0].srid.should eq(4326)
  end

  it "rejects truncated, oversized and unknown input" do
    expect_raises(Saci::Geo::ParseError, /end of input/) { Saci::Geo::Geometry.from_hex("0101000000000000000000F03F") }
    expect_raises(Saci::Geo::ParseError, /trailing/) { Saci::Geo::Geometry.from_hex("0101000000000000000000F03F000000000000004000") }
    expect_raises(Saci::Geo::ParseError, /exceeds/) { Saci::Geo::Geometry.from_hex("0102000000FFFFFFFF") }
    expect_raises(Saci::Geo::ParseError, /type 8/) { Saci::Geo::Geometry.from_hex("010800000000000000") }
    expect_raises(Saci::Geo::ParseError, /byte order/) { Saci::Geo::Geometry.from_hex("0501000000") }
    expect_raises(Saci::Geo::ParseError, /hex/) { Saci::Geo::Geometry.from_hex("zz") }
    expect_raises(ArgumentError, /ordinates/) { Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0, 1.0]]) }
  end
end

describe Saci::Geo::Geometry do
  it "writes WKT and EWKT" do
    Saci::Geo::Point.new(1, 2.5, srid: 4326).to_s.should eq("SRID=4326;POINT(1 2.5)")
    Saci::Geo::Point.new(1, 2, 3).to_wkt.should eq("POINT Z (1 2 3)")
    Saci::Geo::Point.empty.to_wkt.should eq("POINT EMPTY")
    Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)]]).to_wkt.should eq("MULTIPOLYGON(((0 0,1 0,1 1,0 1,0 0)))")
    Saci::Geo::MultiPoint.new([[0.0, 0.0], [1.0, 1.0]]).to_wkt.should eq("MULTIPOINT((0 0),(1 1))")
    collection = Saci::Geo::GeometryCollection.new([Saci::Geo::Point.new(1, 2), Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]])] of Saci::Geo::Geometry)
    collection.to_wkt.should eq("GEOMETRYCOLLECTION(POINT(1 2),LINESTRING(0 0,1 1))")
  end

  it "computes bounding boxes" do
    bbox = Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)], [square(5.0, -3.0, 2.0)]], srid: 4674).bbox.not_nil!
    bbox.to_a.should eq([0.0, -3.0, 7.0, 1.0])
    bbox.srid.should eq(4674)
    Saci::Geo::Point.empty.bbox.should be_nil
    bbox.to_polygon.exterior.not_nil!.size.should eq(5)
  end

  it "compares structurally" do
    a = Saci::Geo::Point.new(1, 2, srid: 4326)
    a.should eq(Saci::Geo::Point.new(1, 2, srid: 4326))
    a.should_not eq(Saci::Geo::Point.new(1, 2, srid: 4674))
    a.hash.should eq(Saci::Geo::Point.new(1, 2, srid: 4326).hash)
  end
end

describe Saci::Geo::BBox do
  it "parses the bbox query parameter" do
    Saci::Geo::BBox.parse?("-47.1,-23.0,-46.9,-22.8").not_nil!.to_a.should eq([-47.1, -23.0, -46.9, -22.8])
    Saci::Geo::BBox.parse?("1,2,3", 4674).should be_nil
    Saci::Geo::BBox.parse?("3,0,1,1").should be_nil
    Saci::Geo::BBox.parse?("a,b,c,d").should be_nil
    Saci::Geo::BBox.parse?(nil).should be_nil
    expect_raises(ArgumentError, /finite/) { Saci::Geo::BBox.new(0, 0, Float64::INFINITY, 1) }
  end
end

describe Saci::Geo::GeoJSON do
  it "writes RFC 7946 geometry objects" do
    Saci::Geo::Point.new(-46.99, -22.97, srid: 4674).to_geojson.should eq(%({"type":"Point","coordinates":[-46.99,-22.97]}))
    Saci::Geo::Point.new(1, 2, 3, m: 4).to_geojson.should eq(%({"type":"Point","coordinates":[1,2,3]}))
    Saci::Geo::Polygon.new([square(0.0, 0.0, 1.0)]).to_geojson.should eq(%({"type":"Polygon","coordinates":[[[0,0],[1,0],[1,1],[0,1],[0,0]]]}))
    collection = Saci::Geo::GeometryCollection.new([Saci::Geo::Point.new(1, 2)] of Saci::Geo::Geometry)
    collection.to_geojson.should eq(%({"type":"GeometryCollection","geometries":[{"type":"Point","coordinates":[1,2]}]}))
    Saci::Geo::Point.empty.to_geojson.should eq(%({"type":"Point","coordinates":[]}))
  end

  it "reads every geometry type, with an SRID" do
    docs = [
      %({"type":"Point","coordinates":[1,2]}),
      %({"type":"Point","coordinates":[1,2,3]}),
      %({"type":"LineString","coordinates":[[0,0],[1.5,2]]}),
      %({"type":"Polygon","coordinates":[[[0,0],[1,0],[1,1],[0,0]]]}),
      %({"type":"MultiPoint","coordinates":[[0,0],[1,1]]}),
      %({"type":"MultiLineString","coordinates":[[[0,0],[1,1]],[[2,2],[3,3]]]}),
      %({"type":"MultiPolygon","coordinates":[[[[0,0],[1,0],[1,1],[0,0]]],[[[5,5],[6,5],[6,6],[5,5]]]]}),
      %({"type":"GeometryCollection","geometries":[{"type":"Point","coordinates":[1,2]},{"type":"LineString","coordinates":[[0,0],[1,1]]}]}),
    ]
    docs.each do |doc|
      geom = Saci::Geo::Geometry.from_geojson(doc, srid: 4674)
      geom.srid.should eq(4674)
      geom.to_geojson.should eq(doc)
      Saci::Geo::Geometry.from_wkb(geom.to_ewkb).to_geojson.should eq(doc)
    end
    Saci::Geo::Geometry.from_geojson(docs[0]).srid.should eq(4326)
    Saci::Geo::Geometry.from_geojson(docs[1]).has_z?.should be_true
  end

  it "takes the SRID from a legacy crs member and the geometry from a Feature" do
    doc = %({"type":"Point","coordinates":[1,2],"crs":{"type":"name","properties":{"name":"EPSG:4674"}}})
    Saci::Geo::Geometry.from_geojson(doc).srid.should eq(4674)
    urn = %({"type":"Point","coordinates":[1,2],"crs":{"type":"name","properties":{"name":"urn:ogc:def:crs:EPSG::31983"}}})
    Saci::Geo::Geometry.from_geojson(urn).srid.should eq(31983)
    feature = %({"type":"Feature","geometry":{"type":"Point","coordinates":[1,2]},"properties":{}})
    Saci::Geo::Geometry.from_geojson(feature).should be_a(Saci::Geo::Point)
  end

  it "raises ParseError on malformed documents" do
    expect_raises(Saci::Geo::ParseError, /missing geometry type/) { Saci::Geo::Geometry.from_geojson(%({"coordinates":[1,2]})) }
    expect_raises(Saci::Geo::ParseError, /unsupported/) { Saci::Geo::Geometry.from_geojson(%({"type":"Circle","coordinates":[1,2]})) }
    expect_raises(Saci::Geo::ParseError, /2 or 3/) { Saci::Geo::Geometry.from_geojson(%({"type":"Point","coordinates":[1]})) }
    expect_raises(Saci::Geo::ParseError, /non-numeric/) { Saci::Geo::Geometry.from_geojson(%({"type":"Point","coordinates":[1,"x"]})) }
    expect_raises(Saci::Geo::ParseError, /expected an array/) { Saci::Geo::Geometry.from_geojson(%({"type":"LineString","coordinates":5})) }
    expect_raises(Saci::Geo::ParseError) { Saci::Geo::Geometry.from_geojson("{nope") }
  end

  it "serializes as GeoJSON inside other JSON and parses with from_json" do
    {name: "x", geom: Saci::Geo::Point.new(1, 2)}.to_json.should eq(%({"name":"x","geom":{"type":"Point","coordinates":[1,2]}}))
    Saci::Geo::Geometry.from_json(%({"type":"Point","coordinates":[1,2]})).should eq(Saci::Geo::Point.new(1, 2, srid: 4326))
  end

  it "reads and writes features and feature collections" do
    doc = %({"type":"FeatureCollection","features":[{"type":"Feature","id":7,"geometry":{"type":"Point","coordinates":[1,2]},"properties":{"name":"A"}},{"type":"Feature","geometry":null,"properties":{}}]})
    collection = Saci::Geo::FeatureCollection.from_geojson(doc, srid: 4674)
    collection.size.should eq(2)
    first = collection.features[0]
    first.id.should eq(JSON::Any.new(7_i64))
    first.properties["name"].as_s.should eq("A")
    first.geometry.not_nil!.srid.should eq(4674)
    collection.features[1].geometry.should be_nil
    collection.to_geojson.should eq(doc)
    expect_raises(Saci::Geo::ParseError, /FeatureCollection/) { Saci::Geo::FeatureCollection.from_geojson(%({"type":"Feature"})) }
  end
end

describe Saci::Geo::Tile do
  it "validates addresses and computes bounds" do
    tile = Saci::Geo::Tile.new(1, 1, 0)
    tile.envelope_sql.should eq("ST_TileEnvelope(1, 1, 0)")
    bbox = tile.bbox
    bbox.min_x.should eq(0.0)
    bbox.max_x.should eq(180.0)
    bbox.min_y.should be_close(0.0, 1e-9)
    bbox.max_y.should be_close(85.0511287798, 1e-6)
    expect_raises(ArgumentError, /outside/) { Saci::Geo::Tile.new(2, 4, 0) }
    expect_raises(ArgumentError, /zoom/) { Saci::Geo::Tile.new(31, 0, 0) }
    Saci::Geo::Tile.parse?("12", "1517", "2323.mvt").not_nil!.to_s.should eq("12/1517/2323")
    Saci::Geo::Tile.parse?("2", "9", "0").should be_nil
    Saci::Geo::Tile.parse?("a", "0", "0").should be_nil
  end
end

GEO_SQLITE_DB = "geo_sqlite_spec"

class GeoSqlitePlace < Saci::Record::Base
  connects_to GEO_SQLITE_DB
  table "geo_places"
  column id : Int64, primary: true
  column name : String
  column geom : Saci::Geo::Geometry
  column pin : Saci::Geo::Point
end

class GeoSqliteCreate < Saci::Record::Migration
  def change
    create_table :geo_places do |t|
      t.string :name
      t.binary :geom
      t.binary :pin
    end
  end
end

class GeoTilesController < Saci::Controller
  def tile
    render_mvt Saci::Geo::Point.new(1, 2).to_ewkb
  end

  def pregzipped
    render_mvt Saci::Geo.gzip("tile-bytes".to_slice), max_age: 10.minutes, public: false
  end

  def empty
    render_mvt Bytes.empty
  end

  def places
    render_geojson Saci::Record.connected_to(GEO_SQLITE_DB) { GeoSqlitePlace.all.to_a }, geometry: :geom, except: [:pin]
  end

  def point
    render_geojson Saci::Geo::Point.new(1, 2), status: :created
  end
end

def geo_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/tiles/tile", GeoTilesController, :tile
    r.get "/tiles/pregzipped", GeoTilesController, :pregzipped
    r.get "/tiles/empty", GeoTilesController, :empty
    r.get "/places", GeoTilesController, :places
    r.get "/point", GeoTilesController, :point
  end
end

private def geo_sqlite_db : DB::Database
  path = File.join(Dir.tempdir, "geo_spec_#{Random::Secure.hex(4)}.db")
  db = Saci::Record.establish_connection(GEO_SQLITE_DB, "sqlite3://#{path}")
  Saci::Record::Migrator.migrate(db, [GeoSqliteCreate] of Saci::Record::Migration.class)
  db
end

describe "Saci::Geo migrations" do
  it "renders geometry and geography column types like PostgreSQL prints them" do
    Saci::Geo.column_sql_type("geometry", :multi_polygon, 4674, false, false).should eq("geometry(MultiPolygon,4674)")
    Saci::Geo.column_sql_type("geometry", :point, nil, true, false).should eq("geometry(PointZ)")
    Saci::Geo.column_sql_type("geometry", :line_string, 4326, true, true).should eq("geometry(LineStringZM,4326)")
    Saci::Geo.column_sql_type("geometry", :geometry, nil, false, false).should eq("geometry")
    Saci::Geo.column_sql_type("geometry", :geometry, 4326, false, false).should eq("geometry(Geometry,4326)")
    Saci::Geo.column_sql_type("geography", :point, 4326, false, false).should eq("geography(Point,4326)")
    expect_raises(ArgumentError, /Unknown geometry type :circle/) { Saci::Geo.column_sql_type("geometry", :circle, nil, false, false) }

    t = Saci::Record::TableDefinition.new
    t.geometry :geom, type: :multi_polygon, srid: 4674, null: false
    t.geography :location, type: :point
    t.columns.map(&.sql_type).should eq(["geometry(MultiPolygon,4674)", "geography(Point,4326)"])
    t.columns.first.to_sql(:postgres).should eq(%("geom" geometry(MultiPolygon,4674) NOT NULL))
  end

  it "raises a clear error on SQLite" do
    db = geo_sqlite_db
    begin
      m = Saci::Record::Migration.new(db)
      expect_raises(ArgumentError, /column geom: SQL type geometry\(Point,4326\) needs PostgreSQL/) do
        m.create_table(:geo_bad) { |t| t.geometry :geom, type: :point, srid: 4326 }
      end
      expect_raises(ArgumentError, /add_geometry_column needs PostgreSQL with PostGIS \(the database is sqlite\)/) do
        m.add_geometry_column(:geo_places, :area, type: :polygon, srid: 4674)
      end
      expect_raises(ArgumentError, /add_geography_column needs PostgreSQL/) do
        m.add_geography_column(:geo_places, :spot, type: :point)
      end
    ensure
      db.close
      Saci::Record.remove_connection(GEO_SQLITE_DB)
    end
  end
end

describe "Saci::Geo model columns on SQLite" do
  it "stores EWKB blobs, reads them back and serializes as GeoJSON" do
    db = geo_sqlite_db
    begin
      area = Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)]], srid: 4674)
      Saci::Record.connected_to(GEO_SQLITE_DB) do
        place = GeoSqlitePlace.create!(name: "A", geom: area, pin: Saci::Geo::Point.new(0.5, 0.5, srid: 4674))
        db.scalar(%(SELECT typeof("geom") FROM "geo_places")).should eq("blob")
        found = GeoSqlitePlace.find(place.id)
        found.geom.should eq(area)
        found.pin.not_nil!.x.should eq(0.5)
        found.changed?.should be_false
        found.pin = Saci::Geo::Point.new(0.7, 0.5, srid: 4674)
        found.pin_changed?.should be_true
        found.save!
        GeoSqlitePlace.find(place.id).pin.not_nil!.x.should eq(0.7)

        json = JSON.parse(found.to_json)
        json["geom"]["type"].as_s.should eq("MultiPolygon")
        json["pin"]["coordinates"].should eq(JSON.parse("[0.7,0.5]"))

        assigned = GeoSqlitePlace.new
        assigned.__saci_set_attr("pin", %({"type":"Point","coordinates":[3,4]}))
        assigned.pin.should eq(Saci::Geo::Point.new(3, 4, srid: 4326))
        assigned.__saci_set_attr("pin", "not a geometry")
        assigned.pin.should be_nil
      end
    ensure
      db.close
      Saci::Record.remove_connection(GEO_SQLITE_DB)
    end
  end

  it "raises a clear error for spatial query helpers off PostgreSQL" do
    db = geo_sqlite_db
    begin
      Saci::Record.connected_to(GEO_SQLITE_DB) do
        point = Saci::Geo::Point.new(0, 0, srid: 4674)
        expect_raises(ArgumentError, /within needs PostgreSQL with PostGIS \(the database is sqlite\)/) { GeoSqlitePlace.within(:geom, point) }
        expect_raises(ArgumentError, /intersects needs PostgreSQL/) { GeoSqlitePlace.intersects(:geom, point) }
        expect_raises(ArgumentError, /in_bbox needs PostgreSQL/) { GeoSqlitePlace.in_bbox(:geom, 0, 0, 1, 1) }
        expect_raises(ArgumentError, /dwithin needs PostgreSQL/) { GeoSqlitePlace.dwithin(:geom, point, 100) }
        expect_raises(ArgumentError, /nearest needs PostgreSQL/) { GeoSqlitePlace.nearest(:geom, point, 3) }
        expect_raises(ArgumentError, /to_mvt needs PostgreSQL/) { GeoSqlitePlace.to_mvt(0, 0, 0) }
      end
    ensure
      db.close
      Saci::Record.remove_connection(GEO_SQLITE_DB)
    end
  end

  it "builds the vector tile SQL for a scope" do
    db = geo_sqlite_db
    begin
      Saci::Record.connected_to(GEO_SQLITE_DB) do
        sql, args = GeoSqlitePlace.where(name: "A").mvt_sql(12, 1513, 2316, columns: [:name], srid: 4674)
        args.should eq(["A"] of Saci::Record::Value)
        sql.should contain(%(ST_AsMVTGeom(ST_Transform("geo_places"."geom"::geometry, 3857), ST_TileEnvelope(12, 1513, 2316), 4096, 64, true) AS mvt_geom, "geo_places"."name"))
        sql.should contain(%("geo_places"."geom" && ST_Transform(ST_TileEnvelope(12, 1513, 2316), 4674)))
        sql.should contain(%(SELECT ST_AsMVT(mvt, 'geo_places', 4096, 'mvt_geom')))
        lookup, _ = GeoSqlitePlace.all.mvt_sql(0, 0, 0, layer: "it's")
        lookup.should contain(%(ST_Transform(ST_TileEnvelope(0, 0, 0), (SELECT ST_SRID("geom") FROM "geo_places" WHERE "geom" IS NOT NULL LIMIT 1))))
        lookup.should contain("'it''s'")
        mercator, _ = GeoSqlitePlace.all.mvt_sql(0, 0, 0, srid: 3857)
        mercator.should contain(%("geo_places"."geom" && ST_TileEnvelope(0, 0, 0)))
        expect_raises(ArgumentError, /outside/) { GeoSqlitePlace.all.mvt_sql(1, 2, 0) }
      end
    ensure
      db.close
      Saci::Record.remove_connection(GEO_SQLITE_DB)
    end
  end
end

describe "Saci::Geo controller helpers" do
  it "sends vector tiles gzipped when accepted, with cache headers and ETag" do
    raw = Saci::Geo::Point.new(1, 2).to_ewkb
    Saci::TestSession.serve(geo_router) do |app|
      zipped = app.get("/tiles/tile", HTTP::Headers{"Accept-Encoding" => "gzip"})
      zipped.status_code.should eq(200)
      zipped.headers["Content-Type"].should eq("application/vnd.mapbox-vector-tile")
      zipped.headers["Content-Encoding"].should eq("gzip")
      zipped.headers["Cache-Control"].should eq("public, max-age=3600")
      zipped.headers["Vary"].should contain("Accept-Encoding")
      Saci::Geo.gunzip(zipped.body.to_slice).should eq(raw)
      etag = zipped.headers["ETag"]
      etag.should start_with("W/")

      plain = app.get("/tiles/tile", HTTP::Headers{"Accept-Encoding" => "identity"})
      plain.headers["Content-Encoding"]?.should be_nil
      plain.body.to_slice.should eq(raw)
      plain.headers["ETag"].should eq(etag)

      app.get("/tiles/tile", HTTP::Headers{"Accept-Encoding" => "gzip", "If-None-Match" => etag}).status_code.should eq(304)

      inflated = app.get("/tiles/pregzipped", HTTP::Headers{"Accept-Encoding" => "identity"})
      inflated.body.should eq("tile-bytes")
      inflated.headers["Cache-Control"].should eq("private, max-age=600")
      passthrough = app.get("/tiles/pregzipped", HTTP::Headers{"Accept-Encoding" => "gzip;q=1"})
      passthrough.headers["Content-Encoding"].should eq("gzip")
      Saci::Geo.gunzip(passthrough.body.to_slice).should eq("tile-bytes".to_slice)

      empty = app.get("/tiles/empty", HTTP::Headers{"Accept-Encoding" => "gzip"})
      empty.status_code.should eq(204)
      empty.headers["Content-Encoding"]?.should be_nil
    end
  end

  it "renders GeoJSON from geometries and records" do
    db = geo_sqlite_db
    begin
      Saci::Record.connected_to(GEO_SQLITE_DB) do
        GeoSqlitePlace.create!(name: "A", geom: Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)]], srid: 4674))
        GeoSqlitePlace.create!(name: "B")
      end
      Saci::TestSession.serve(geo_router) do |app|
        point = app.get("/point")
        point.status_code.should eq(201)
        point.headers["Content-Type"].should eq("application/geo+json")
        point.body.should eq(%({"type":"Point","coordinates":[1,2]}))

        response = app.get("/places")
        response.headers["Content-Type"].should eq("application/geo+json")
        doc = JSON.parse(response.body)
        doc["type"].as_s.should eq("FeatureCollection")
        features = doc["features"].as_a
        features.size.should eq(2)
        features[0]["id"].as_i.should eq(1)
        features[0]["properties"].as_h.keys.should eq(["name"])
        features[0]["geometry"]["type"].as_s.should eq("MultiPolygon")
        features[1]["geometry"].raw.should be_nil
      end
    ensure
      db.close
      Saci::Record.remove_connection(GEO_SQLITE_DB)
    end
  end
end

{% if env("PG_URL") %}
  GEO_PG_DB = "geo_pg_spec"

  class GeoPgSector < Saci::Record::Base
    connects_to GEO_PG_DB
    table "geo_sectors"
    column id : Int64, primary: true
    column name : String
    column geom : Saci::Geo::Geometry
    column centroid : Saci::Geo::Point
  end

  class GeoPgPlace < Saci::Record::Base
    connects_to GEO_PG_DB
    table "geo_places"
    column id : Int64, primary: true
    column name : String
    column location : Saci::Geo::Point
  end

  class GeoPgCreate < Saci::Record::Migration
    def change
      enable_extension :postgis
      create_table :geo_sectors do |t|
        t.string :name
        t.geometry :geom, type: :multi_polygon, srid: 4674
        t.index :geom, using: :gist
      end
      add_geometry_column :geo_sectors, :centroid, type: :point, srid: 4674
      create_table :geo_places do |t|
        t.string :name
        t.geography :location, type: :point
        t.geometry :anything
      end
      add_geography_column :geo_places, :area, type: :polygon, srid: 4326, z: true
      add_index :geo_places, :location, using: :gist
    end
  end

  class GeoPgTilesController < Saci::Controller
    def show
      tile = Saci::Geo::Tile.parse?(params["z"]?, params["x"]?, params["y"]?)
      return head(:not_found) unless tile
      render_mvt GeoPgSector.to_mvt(tile.z, tile.x, tile.y, columns: [:name]), max_age: 1.day
    end
  end

  private def geo_pg_reset(db) : Nil
    db.exec("DROP TABLE IF EXISTS geo_sectors, geo_places CASCADE")
    db.exec("DELETE FROM schema_migrations WHERE name = 'GeoPgCreate'") rescue nil
  end

  private def geo_pg_square(lon : Float64, lat : Float64, size : Float64) : Saci::Geo::MultiPolygon
    Saci::Geo::MultiPolygon.new([[square(lon, lat, size)]], srid: 4674)
  end

  describe "Saci::Geo on PostGIS (live)" do
    it "creates geometry and geography columns that dump and reload exactly" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(GEO_PG_DB, url)
      begin
        geo_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [GeoPgCreate] of Saci::Record::Migration.class)
        types = {} of String => String?
        {"geo_sectors", "geo_places"}.each do |table|
          Saci::Record::Introspection.columns(db, table).each { |c| types["#{table}.#{c.name}"] = c.sql_type }
        end
        types["geo_sectors.geom"].should eq("geometry(MultiPolygon,4674)")
        types["geo_sectors.centroid"].should eq("geometry(Point,4674)")
        types["geo_places.location"].should eq("geography(Point,4326)")
        types["geo_places.anything"].should eq("geometry")
        types["geo_places.area"].should eq("geography(PolygonZ,4326)")

        tables = Saci::Record::Schema.introspect(db).select(&.name.in?("geo_sectors", "geo_places"))
        dump = Saci::Record::Schema.dump(db, url)
        dump.should contain(%(sql_type: "geometry(MultiPolygon,4674)"))
        dump.should contain(%(sql_type: "geography(PolygonZ,4326)"))
        db.exec("DROP TABLE geo_sectors, geo_places")
        Saci::Record::Schema.load(db, tables)
        Saci::Record::Schema.dump(db, url).should eq(dump)
        Saci::Record::Introspection.indexes(db, "geo_sectors").find! { |i| i.name == "index_geo_sectors_on_geom" }.using.should eq("gist")

        Saci::Record::Migrator.rollback(db, [GeoPgCreate] of Saci::Record::Migration.class)
        Saci::Record::Introspection.table_exists?(db, "geo_sectors").should be_false
      ensure
        geo_pg_reset(db)
        db.close
        Saci::Record.remove_connection(GEO_PG_DB)
      end
    end

    it "round-trips geometries through models and agrees with PostGIS on EWKB and GeoJSON" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(GEO_PG_DB, url)
      begin
        geo_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [GeoPgCreate] of Saci::Record::Migration.class)
        area = Saci::Geo::MultiPolygon.new([[square(-47.0, -23.0, 0.5), square(-46.75, -22.75, 0.25)]], srid: 4674)
        Saci::Record.connected_to(GEO_PG_DB) do
          sector = GeoPgSector.create!(name: "Centro", geom: area, centroid: Saci::Geo::Point.new(-46.975, -22.975, srid: 4674))
          found = GeoPgSector.find(sector.id)
          found.geom.should eq(area)
          found.centroid.should eq(Saci::Geo::Point.new(-46.975, -22.975, srid: 4674))
          found.changed?.should be_false

          Saci::Record.select_value("SELECT upper(encode(ST_AsEWKB(geom, 'NDR'), 'hex')) FROM geo_sectors").should eq(area.to_ewkb_hex)
          Saci::Record.select_value("SELECT ST_AsText(geom) FROM geo_sectors").should eq(area.to_wkt)
          pg_json = Saci::Record.select_value("SELECT ST_AsGeoJSON(geom) FROM geo_sectors").as(String)
          Saci::Geo::Geometry.from_geojson(pg_json, srid: 4674).should eq(area)
          Saci::Record.select_value("SELECT ST_SRID(centroid) FROM geo_sectors").should eq(4674)

          via_sql = Saci::Record.select_value("SELECT ST_GeomFromGeoJSON(?)", [area.to_geojson] of Saci::Record::Value)
          Saci::Geo::Geometry.from_wkb(via_sql.as(Bytes)).to_wkt.should eq(area.to_wkt)

          place = GeoPgPlace.create!(name: "Prefeitura", location: Saci::Geo::Point.new(-46.9956, -22.9707, srid: 4326))
          GeoPgPlace.find(place.id).location.should eq(Saci::Geo::Point.new(-46.9956, -22.9707, srid: 4326))
          db.exec("UPDATE geo_places SET area = 'SRID=4326;POLYGON Z ((0 0 1,1 0 1,1 1 1,0 0 1))' WHERE id = $1", place.id)
          z = Saci::Geo::Geometry.from_wkb(Saci::Record.select_value("SELECT area FROM geo_places").as(Bytes))
          {z.geometry_type, z.has_z?, z.srid}.should eq({"Polygon", true, 4326})

          JSON.parse(found.to_json)["geom"]["type"].as_s.should eq("MultiPolygon")
          GeoPgSector.where(geom: area).count.should eq(1)

          found.centroid = Saci::Geo::Point.new(-46.97, -22.97, srid: 4674)
          found.save!
          GeoPgSector.find(sector.id).centroid.not_nil!.x.should eq(-46.97)
        end
      ensure
        geo_pg_reset(db)
        db.close
        Saci::Record.remove_connection(GEO_PG_DB)
      end
    end

    it "filters with within, intersects, in_bbox, dwithin and nearest" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(GEO_PG_DB, url)
      begin
        geo_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [GeoPgCreate] of Saci::Record::Migration.class)
        Saci::Record.connected_to(GEO_PG_DB) do
          GeoPgSector.create!(name: "A", geom: geo_pg_square(-47.0, -23.0, 0.01), centroid: Saci::Geo::Point.new(-46.995, -22.995, srid: 4674))
          GeoPgSector.create!(name: "B", geom: geo_pg_square(-46.98, -23.0, 0.01), centroid: Saci::Geo::Point.new(-46.975, -22.995, srid: 4674))
          GeoPgSector.create!(name: "C", geom: geo_pg_square(-46.0, -22.0, 0.01), centroid: Saci::Geo::Point.new(-45.995, -21.995, srid: 4674))

          region = Saci::Geo::BBox.new(-47.01, -23.01, -46.96, -22.98, 4674)
          GeoPgSector.within(:geom, region).order(:name).map(&.name).should eq(["A", "B"])
          GeoPgSector.within(:geom, region.to_polygon).count.should eq(2)
          GeoPgSector.within(:centroid, geo_pg_square(-47.0, -23.0, 0.01)).map(&.name).should eq(["A"])

          crossing = Saci::Geo::LineString.new([[-46.995, -23.1], [-46.995, -22.9]], srid: 4674)
          GeoPgSector.intersects(:geom, crossing).map(&.name).should eq(["A"])
          GeoPgSector.intersects(:geom, Saci::Geo::BBox.new(-46.985, -23.0, -46.97, -22.99, 4674)).map(&.name).should eq(["B"])
          GeoPgSector.in_bbox(:geom, -46.1, -22.1, -45.9, -21.9, 4674).map(&.name).should eq(["C"])
          GeoPgSector.where(name: ["A", "C"]).in_bbox(:geom, region).map(&.name).should eq(["A"])

          origin = Saci::Geo::Point.new(-46.995, -22.995, srid: 4674)
          GeoPgSector.dwithin(:centroid, origin, 100).map(&.name).should eq(["A"])
          GeoPgSector.dwithin(:centroid, origin, 2_500).order(:name).map(&.name).should eq(["A", "B"])
          GeoPgSector.dwithin(:centroid, origin, 0.03, geography: false).count.should eq(2)
          GeoPgSector.nearest(:centroid, Saci::Geo::Point.new(-46.0, -22.0, srid: 4674), 2).map(&.name).should eq(["C", "B"])
          GeoPgSector.where(name: ["A", "B"]).nearest(:geom, origin, 5).map(&.name).should eq(["A", "B"])

          GeoPgPlace.create!(name: "Prefeitura", location: Saci::Geo::Point.new(-46.9956, -22.9707, srid: 4326))
          GeoPgPlace.create!(name: "Rodoviária", location: Saci::Geo::Point.new(-46.9980, -22.9740, srid: 4326))
          GeoPgPlace.create!(name: "Campinas", location: Saci::Geo::Point.new(-47.0626, -22.9056, srid: 4326))
          here = Saci::Geo::Point.new(-46.9957, -22.9708, srid: 4326)
          GeoPgPlace.dwithin(:location, here, 50).map(&.name).should eq(["Prefeitura"])
          GeoPgPlace.dwithin(:location, here, 1_000).count.should eq(2)
          GeoPgPlace.nearest(:location, here, 3).map(&.name).should eq(["Prefeitura", "Rodoviária", "Campinas"])
          GeoPgPlace.intersects(:location, Saci::Geo::BBox.new(-47.1, -23.0, -47.0, -22.9)).map(&.name).should eq(["Campinas"])
        end
      ensure
        geo_pg_reset(db)
        db.close
        Saci::Record.remove_connection(GEO_PG_DB)
      end
    end

    it "builds vector tiles for a scope and serves them" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(GEO_PG_DB, url)
      begin
        geo_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [GeoPgCreate] of Saci::Record::Migration.class)
        tile = Saci::Geo::Tile.containing(-46.995, -22.995, 12)
        Saci::Record.connected_to(GEO_PG_DB) do
          GeoPgSector.create!(name: "Centro", geom: geo_pg_square(-47.0, -23.0, 0.01))
          GeoPgSector.create!(name: "Ortizes", geom: geo_pg_square(-46.99, -23.0, 0.01))

          bytes = GeoPgSector.to_mvt(tile.z, tile.x, tile.y, columns: [:name])
          bytes.should_not be_empty
          text = String.new(bytes)
          text.should contain("geo_sectors")
          text.should contain("Centro")
          text.should contain("Ortizes")

          GeoPgSector.where(name: "Centro").to_mvt(tile.z, tile.x, tile.y, columns: [:name], srid: 4674, layer: "sectors").tap do |scoped|
            String.new(scoped).should contain("sectors")
            String.new(scoped).should_not contain("Ortizes")
          end
          GeoPgSector.to_mvt(tile.z, 0, 0).should be_empty
          GeoPgSector.none.to_mvt(tile.z, tile.x, tile.y).should be_empty
          wide = Saci::Geo::Tile.containing(-46.995, -22.995, 9)
          GeoPgSector.to_mvt(wide.z, wide.x, wide.y, columns: [:id]).should_not be_empty
        end

        router = Saci::Router.new.draw { |r| r.get "/tiles/:z/:x/:y", GeoPgTilesController, :show }
        Saci::TestSession.serve(router) do |app|
          response = app.get("/tiles/#{tile.z}/#{tile.x}/#{tile.y}.mvt", HTTP::Headers{"Accept-Encoding" => "gzip"})
          response.status_code.should eq(200)
          response.headers["Content-Type"].should eq("application/vnd.mapbox-vector-tile")
          response.headers["Cache-Control"].should eq("public, max-age=86400")
          String.new(Saci::Geo.gunzip(response.body.to_slice)).should contain("Ortizes")
          app.get("/tiles/#{tile.z}/0/0.mvt").status_code.should eq(204)
          app.get("/tiles/3/9/0.mvt").status_code.should eq(404)
        end
      ensure
        geo_pg_reset(db)
        db.close
        Saci::Record.remove_connection(GEO_PG_DB)
      end
    end
  end
{% else %}
  pending "live PostGIS round trip (set PG_URL at compile time, e.g. postgres://saci:saci@127.0.0.1:55432/saci_test)" do
    raise "needs PG_URL"
  end
{% end %}

{% if env("MYSQL_URL") %}
  GEO_MYSQL_DB = "geo_mysql_spec"

  class GeoMysqlPlace < Saci::Record::Base
    connects_to GEO_MYSQL_DB
    table "geo_mysql_places"
    column id : Int64, primary: true
    column name : String
    column geom : Saci::Geo::Geometry
    column pin : Saci::Geo::Point
  end

  class GeoMysqlCreate < Saci::Record::Migration
    def change
      create_table :geo_mysql_places do |t|
        t.string :name
        t.column :geom, sql_type: "LONGBLOB"
        t.column :pin, sql_type: "LONGBLOB"
      end
    end
  end

  describe "Saci::Geo model columns on MySQL" do
    it "stores EWKB blobs, reads them back and serializes as GeoJSON" do
      url = ENV["MYSQL_URL"]
      db = Saci::Record.establish_connection(GEO_MYSQL_DB, url)
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `geo_mysql_places`")
        Saci::Record.exec_compat(db, "DELETE FROM `schema_migrations` WHERE `name` = 'GeoMysqlCreate'") rescue nil
        Saci::Record::Migrator.migrate(db, [GeoMysqlCreate] of Saci::Record::Migration.class)
        area = Saci::Geo::MultiPolygon.new([[square(0.0, 0.0, 1.0)]], srid: 4674)
        Saci::Record.connected_to(GEO_MYSQL_DB) do
          place = GeoMysqlPlace.create!(name: "A", geom: area, pin: Saci::Geo::Point.new(0.5, 0.5, srid: 4674))
          found = GeoMysqlPlace.find(place.id)
          found.geom.should eq(area)
          found.pin.not_nil!.x.should eq(0.5)
          found.changed?.should be_false
          found.pin = Saci::Geo::Point.new(0.7, 0.5, srid: 4674)
          found.pin_changed?.should be_true
          found.save!
          GeoMysqlPlace.find(place.id).pin.not_nil!.x.should eq(0.7)
          JSON.parse(found.to_json)["geom"]["type"].as_s.should eq("MultiPolygon")
          assigned = GeoMysqlPlace.new
          assigned.__saci_set_attr("pin", %({"type":"Point","coordinates":[3,4]}))
          assigned.pin.should eq(Saci::Geo::Point.new(3, 4, srid: 4326))
        end
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `geo_mysql_places`") rescue nil
        db.close
        Saci::Record.remove_connection(GEO_MYSQL_DB)
      end
    end
  end
{% else %}
  pending "live MySQL geometry columns (set MYSQL_URL at compile time)" do
    raise "needs MYSQL_URL"
  end
{% end %}

describe "saci/geo" do
  it "is opt-in: require \"saci\" does not load it" do
    File.read(File.join(__DIR__, "..", "src", "saci.cr")).should_not contain("geo")
  end
end
