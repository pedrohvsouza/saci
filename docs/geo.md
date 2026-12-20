# Geo: PostGIS columns, spatial queries and vector tiles

`saci/geo` is an optional module. `require "saci"` does not load it, so
apps that do not need GIS pay nothing for it. It is built on the generic
core pieces (`Saci::Record.register_type`, `sql_type:` columns and
`add_index using: :gist`) and needs PostgreSQL with the PostGIS extension
(3.0 or later for vector tiles).

```crystal
require "pg"
require "saci"
require "saci/geo"
```

`saci new myapp --db=postgres --geo` generates an app that already
requires it, enables PostGIS in its first migration and documents the
helpers in its README. The CLI runners (`saci console`, `runner`, `task`,
`db:seed`) load `saci/geo` too when the app's entrypoint does.

## Migrations

```crystal
class CreateSectors < Saci::Record::Migration
  def change
    enable_extension :postgis
    create_table :sectors do |t|
      t.string :code
      t.geometry :geom, type: :multi_polygon, srid: 4674 # geometry(MultiPolygon,4674)
      t.index :geom, using: :gist
    end
    create_table :schools do |t|
      t.string :name
      t.geography :location, type: :point                # geography(Point,4326)
    end
    add_geometry_column :sectors, :centroid, type: :point, srid: 4674
    add_geography_column :schools, :catchment, type: :polygon
  end
end
```

- `type:` is one of `:geometry` (any type, the default), `:point`,
  `:line_string`, `:polygon`, `:multi_point`, `:multi_line_string`,
  `:multi_polygon` and `:geometry_collection`.
- `srid:` is optional for `geometry` and defaults to 4326 for
  `geography`. `z: true` / `m: true` add dimensions (`PointZ`, `PointZM`).
- `add_geometry_column` / `add_geography_column` are `add_column` with the
  right `sql_type:`; in `change` they roll back by dropping the column.
- The SQL type is written exactly as PostgreSQL prints it, so
  `db:schema:dump` keeps it through `sql_type:` and `db:schema:load`
  recreates the same column; GiST indexes keep `using: "gist"`, and
  `enable_extension :postgis` is part of the dump.
- These helpers are PostgreSQL only: on SQLite, creating the table raises
  `ArgumentError` (SQLite cannot parse `geometry(Point,4326)`), and
  `add_geometry_column` / `add_geography_column` raise as well.

## Model columns

```crystal
class Sector < ApplicationRecord
  column id : Int64, primary: true
  column code : String
  column geom : Saci::Geo::Geometry   # any geometry
  column centroid : Saci::Geo::Point  # or a concrete class
end

sector = Sector.create!(code: "355620105000001", geom: area)
sector.geom.try(&.bbox)               # Saci::Geo::BBox
sector.to_json                        # "geom" is a GeoJSON geometry object
```

Values travel as EWKB: Saci sends hex EWKB (which `geometry` and
`geography` columns both parse) and decodes the EWKB PostgreSQL returns,
including the SRID. Dirty tracking, `where(geom: value)`, bulk inserts and
fixtures go through the same converter. A column declared with a concrete
class (`Saci::Geo::Point`) reads any other geometry type as nil.
Assigning a string accepts hex EWKB or a GeoJSON document.

On SQLite and MySQL the converter stores EWKB in a BLOB column
(`t.binary :geom`), which is enough to keep geometries without spatial
functions; the query helpers below raise there.

## Geometry values

```crystal
point = Saci::Geo::Point.new(-46.99, -22.97, srid: 4674)
line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4326)
poly = Saci::Geo::Polygon.new([[[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 0.0]]], srid: 4326)
multi = Saci::Geo::MultiPolygon.new([poly.rings], srid: 4326)
mixed = Saci::Geo::GeometryCollection.new([point, line] of Saci::Geo::Geometry)
Saci::Geo::MultiPoint.new([[0.0, 0.0], [1.0, 1.0]])
Saci::Geo::Point.new(1, 2, 3)               # Z; m: 4 adds M
```

| Method | Result |
|---|---|
| `to_ewkb` / `to_ewkb_hex` | PostGIS EWKB (SRID and dimension flags), little-endian |
| `to_wkb` | ISO WKB, no SRID |
| `Geometry.from_wkb(bytes)` / `from_hex(str)` | reads WKB, ISO WKB and EWKB, both byte orders |
| `to_geojson` / `to_json` | RFC 7946 geometry object (M values dropped) |
| `Geometry.from_geojson(json, srid: 4326)` | any geometry type; a Feature yields its geometry; a legacy `crs` member sets the SRID |
| `to_wkt` / `to_s` | WKT / EWKT (`SRID=4326;POINT(1 2)`) |
| `bbox` | `Saci::Geo::BBox` (nil when empty) |
| `==` / `hash` | structural (type, SRID, dimensions, coordinates) |

Malformed input raises `Saci::Geo::ParseError` (truncated or trailing
bytes, counts larger than the input, unknown types).

`Saci::Geo::Feature` and `Saci::Geo::FeatureCollection` read and write
GeoJSON features; `FeatureCollection.from_records(records, :geom, only:,
except:, id: true)` builds one from models (id from the primary key,
properties from the other columns).

`Saci::Geo::BBox.new(min_x, min_y, max_x, max_y, srid = 4326)` is a
bounding box; `BBox.parse?(params["bbox"]?)` reads the usual
`min_x,min_y,max_x,max_y` query parameter and `to_polygon` turns it into a
polygon.

## Queries

```crystal
Sector.within(:geom, region)                       # ST_Within (geometry or BBox)
Sector.intersects(:geom, road)                     # ST_Intersects
Sector.in_bbox(:geom, -47.1, -23.0, -46.9, -22.8)  # && ST_MakeEnvelope, index only
School.dwithin(:location, point, 500)              # within 500 meters
School.nearest(:location, point, 5)                # 5 closest, nearest first (<->)
Sector.where(city_id: id).intersects(:geom, bbox).order(:code)
```

- All helpers are chainable `Query` methods and model class methods.
- The geometry you pass must use the column's SRID (`ST_Transform` is
  not applied for you); a `BBox` carries its own SRID (4326 by default).
- `dwithin` casts both sides to `geography`, so the distance is in meters
  for any lon/lat SRID. To let an index serve it on a `geometry` column,
  add `add_index :schools, "(location::geography)", using: :gist`, or use
  `geography: false` to compare in the column's own units.
- `nearest` orders by the `<->` operator and limits to `k`; with a GiST
  index this is an index-assisted KNN search.
- On SQLite and MySQL they raise `ArgumentError`.

## Vector tiles

`Query#to_mvt(z, x, y, columns:)` (and `Model.to_mvt`) runs one
`ST_AsMVT` query through `Record.select_value` and returns the tile bytes:

```crystal
Sector.where(city_id: id).to_mvt(12, 1513, 2316, columns: [:code, :name])
```

The scope's conditions, joins, order and limit apply; rows are filtered
with `geom && ST_Transform(ST_TileEnvelope(z, x, y), srid)` (GiST index)
and clipped with `ST_AsMVTGeom`. Options: `geom:` (column, default
`:geom`), `layer:` (default: the table name), `extent:` (4096),
`buffer:` (64) and `srid:` (the column's SRID; looked up from the table
when omitted, `3857` skips the transforms). `mvt_sql(...)` returns the SQL
and binds without running it. An invalid tile address raises
`ArgumentError`; `Saci::Geo::Tile.parse?(z, x, y)` validates route
parameters (a `.mvt`/`.pbf` suffix on `y` is accepted) and
`Tile.containing(lon, lat, z)` finds the tile for a point.

## Controllers

```crystal
class TilesController < ApplicationController
  def show
    tile = Saci::Geo::Tile.parse?(params["z"]?, params["x"]?, params["y"]?)
    return head(:not_found) unless tile
    render_mvt Sector.to_mvt(tile.z, tile.x, tile.y, columns: [:code]), max_age: 1.day
  end

  def index
    bbox = Saci::Geo::BBox.parse?(params["bbox"]?, 4674)
    scope = bbox ? Sector.in_bbox(:geom, bbox) : Sector.none
    render_geojson scope, geometry: :geom, only: [:code]
  end
end
```

`render_mvt(bytes)`:
- sends `Content-Type: application/vnd.mapbox-vector-tile`;
- gzips the body when the request accepts gzip (`Content-Encoding: gzip`,
  `Vary: Accept-Encoding`); bytes that are already gzipped (a tile cache)
  are sent as they are, or inflated for clients that refuse gzip;
- sets `Cache-Control` (`max_age:` default 1 hour, `public:` default true,
  or a literal `cache_control:`) and a weak `ETag`, and answers a
  matching `If-None-Match` with 304 (`etag: false` turns this off);
- answers an empty tile with `204 No Content` (`empty_status:`).

The gzip middleware never compresses the response a second time, since it
already carries `Content-Encoding`.

`render_geojson` takes a `FeatureCollection`, `Feature` or `Geometry`, or
any enumerable of records (a `Query`, an array), and answers
`application/geo+json` (`status:` as in `render`).

## Map front end and CSP

MapLibre GL's navigation and attribution controls draw their icons as
`data:` SVG images, so the generated default policy (`default-src 'self'`)
blocks them. The generated
`config/initializers/content_security_policy.cr` carries a commented
`img-src 'self' data:` line for this; uncomment it in apps that render a
map.

MapLibre GL also creates its tile worker from a `blob:` URL and the
default bundle uses dynamic code, which a nonce-based policy without
`'unsafe-eval'` rejects. Serve the CSP build instead: `maplibre-gl-csp.js`
plus `maplibre-gl-csp-worker.js` from the `maplibre-gl` package (v6
packages ship the same worker as `maplibre-gl-worker.mjs`). Copy both into
the app's own assets or bundle them with Vite, so the worker is
same-origin, and point MapLibre at it before creating the map:

```js
maplibregl.setWorkerUrl("/assets/maplibre-gl-csp-worker.js");
```

The CSP for that setup is:

```
default-src 'self'; script-src 'self' 'nonce';
img-src 'self' data:; worker-src 'self'
```

- `img-src 'self' data:` allows local images and MapLibre's control icons.
- `worker-src 'self'` allows only the same-origin worker that `setWorkerUrl`
  registers (no `blob:`; `child-src 'self'` is the older fallback used by
  browsers without `worker-src`).
- Add tile, glyph, sprite or API origins to `connect-src` / `img-src` when
  they are not served by this app; PMTiles and vector tiles served by Saci
  are same-origin.

The generated policy already has `script-src 'self' 'nonce'` for
`importmap_tags`; the CSP build needs no `'unsafe-inline'`, `'unsafe-eval'`
or `blob:` allowance.
