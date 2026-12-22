# Geo and PostGIS

`saci/geo` adds PostGIS geometry and geography column types, spatial migrations, WKB/EWKB/WKT/GeoJSON codecs, spatial query helpers, Mapbox Vector Tile (`ST_AsMVT`) generation, and controller rendering helpers. It is an opt-in module: `require "saci"` does not load it, so applications that do not need GIS compile without it. It requires PostgreSQL with the PostGIS extension (PostGIS 3.0 or later for `ST_TileEnvelope` vector tiles).

```crystal
require "pg"
require "saci"
require "saci/geo"
```

If your application uses `require "saci/all"`, `saci/geo` is already loaded (you still need `require "pg"` to connect to PostgreSQL).

## Project setup

Run `saci new myapp --db=postgres --geo` to generate a PostgreSQL application that requires `saci/geo` in its entrypoint and enables the `postgis` extension in its initial migration. The CLI runners (`saci console`, `saci runner`, `saci task`, `saci db:seed`) automatically load `saci/geo` when your application entrypoint requires it.

See [Databases](databases.md) for PostgreSQL connection configuration.

## Migrations and spatial indexes

`saci/geo` extends `Saci::Record::TableDefinition` with `t.geometry` and `t.geography`, and extends `Saci::Record::Migration` with `add_geometry_column` and `add_geography_column`. Enable PostGIS with `enable_extension :postgis` and add GiST indexes with `using: :gist`.

```crystal
class CreateZonesAndLocations < Saci::Record::Migration
  def change
    enable_extension :postgis

    create_table :zones do |t|
      t.string :code, null: false
      t.geometry :geom, type: :multi_polygon, srid: 4326 # geometry(MultiPolygon,4326)
      t.index :geom, using: :gist
    end

    create_table :places do |t|
      t.string :name, null: false
      t.geography :location, type: :point # geography(Point,4326)
      t.index :location, using: :gist
    end

    add_geometry_column :zones, :centroid, type: :point, srid: 4326
    add_geography_column :places, :catchment, type: :polygon
  end
end
```

### Column options

| Option | Default | Description |
| --- | --- | --- |
| `type` | `:geometry` | OGC geometry subtype: `:geometry`, `:point`, `:line_string`, `:polygon`, `:multi_point`, `:multi_line_string`, `:multi_polygon`, or `:geometry_collection`. |
| `srid` | `nil` (`geometry`), `4326` (`geography`) | Spatial Reference System Identifier (for example `4326`, `3857`, or `4674`). |
| `z` | `false` | Adds a Z dimension (for example `PointZ`). |
| `m` | `false` | Adds an M measure dimension (for example `PointM`, or `PointZM` with `z: true`). |
| `null` | `true` | Whether the column allows `NULL`. |
| `if_not_exists` | `false` | Only on `add_geometry_column` and `add_geography_column`; skips adding the column if it already exists. |

- `add_geometry_column` and `add_geography_column` are reversible in `change` (rolling back drops the column).
- Column SQL types are formatted the way PostgreSQL prints them (`geometry(MultiPolygon,4326)`, `geography(PointZ,4326)`, `geometry`), so `db:schema:dump` preserves them via `sql_type:`, GiST indexes keep `using: "gist"`, `enable_extension :postgis` is included, and `db:schema:load` recreates the exact schema. See [Migrations](migrations.md).
- These migration helpers are PostgreSQL-only: calling them on SQLite raises `ArgumentError`.

## Model columns

Declare spatial columns on models using `Saci::Geo::Geometry` (accepts any geometry subtype) or a concrete subclass such as `Saci::Geo::Point`, `Saci::Geo::LineString`, `Saci::Geo::Polygon`, `Saci::Geo::MultiPoint`, `Saci::Geo::MultiLineString`, `Saci::Geo::MultiPolygon`, or `Saci::Geo::GeometryCollection`.

```crystal
class Zone < ApplicationRecord
  column id : Int64, primary: true
  column code : String
  column geom : Saci::Geo::Geometry
  column centroid : Saci::Geo::Point
end

zone = Zone.create!(code: "Z-01", geom: area, centroid: center)
zone.geom.try(&.bbox) # => Saci::Geo::BBox?
zone.to_json          # "geom" and "centroid" serialize as GeoJSON objects
```

Behavior across operations:

- On PostgreSQL, Saci encodes geometries as uppercase hex EWKB (which both `geometry` and `geography` columns parse) and decodes the EWKB PostgreSQL returns, preserving SRID and Z/M dimensions.
- Dirty tracking, `where(geom: value)`, `insert_all`, `upsert_all`, `upsert`, `copy_from`, and fixtures all go through the same column converter. When calling `Record.copy_from` or `Model.copy_from`, you can pass `srid:` to fill in an SRID for geometries that do not carry one (a geometry's own SRID takes precedence).
- A column declared with a concrete class (such as `Saci::Geo::Point`) decodes values of any other geometry subtype as `nil`.
- Assigning a raw string attribute accepts hex EWKB (with or without a `\x` prefix) or a GeoJSON document.
- On SQLite (`BLOB`) and MySQL (`LONGBLOB`), geometry columns store raw EWKB bytes in a binary column (`t.binary :geom` or `sql_type: "LONGBLOB"`). Values round-trip through models and JSON, while PostGIS spatial query helpers raise `ArgumentError`.

## Geometry values and bounding boxes

Every geometry class inherits from `Saci::Geo::Geometry` and stores coordinates as `Saci::Geo::Position` (`Array(Float64)`, with longitude/X first and latitude/Y second for geographic SRIDs).

```crystal
point = Saci::Geo::Point.new(-46.99, -22.97, srid: 4326)
point_3d = Saci::Geo::Point.new(1, 2, 3, m: 4, srid: 4326)
empty_point = Saci::Geo::Point.empty(srid: 4326)

line = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]], srid: 4326)
ring = [[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0], [0.0, 0.0]]
poly = Saci::Geo::Polygon.new([ring], srid: 4326)

multi_point = Saci::Geo::MultiPoint.new([[0.0, 0.0], [1.0, 1.0]], srid: 4326)
multi_line = Saci::Geo::MultiLineString.new([[[0.0, 0.0], [1.0, 1.0]]], srid: 4326)
multi_poly = Saci::Geo::MultiPolygon.new([poly.rings], srid: 4326)
mixed = Saci::Geo::GeometryCollection.new([point, line] of Saci::Geo::Geometry, srid: 4326)
```

Useful geometry accessors and predicates:

- `geometry_type` (`"Point"`, `"MultiPolygon"`, etc.), `srid` / `srid=`, `has_z?`, `has_m?`, `dimensions` (2, 3, or 4), `empty?`, `each_position`, `bbox` (`Saci::Geo::BBox?`, `nil` when empty), `==` and `hash` (structural comparison across type, SRID, dimensions, and coordinates).
- `Point`: `x`, `y`, `z`, `m`, `coordinates`.
- `LineString`: `points`, `closed?`.
- `Polygon`: `rings`, `exterior`, `holes`.
- `MultiPoint` (`points`), `MultiLineString` (`line_strings`), `MultiPolygon` (`polygons`), and `GeometryCollection`: `geometries`, `size`, `[]`, `each`. Setting `srid=` on a collection updates every member's SRID.

### Bounding boxes (`Saci::Geo::BBox`)

`Saci::Geo::BBox.new(min_x, min_y, max_x, max_y, srid = 4326)` represents an axis-aligned bounding box.

```crystal
bbox = Saci::Geo::BBox.new(-47.1, -23.0, -46.9, -22.8, 4326)
bbox.to_a       # => [-47.1, -23.0, -46.9, -22.8]
bbox.to_polygon # => Saci::Geo::Polygon (closed 5-vertex ring with same SRID)

# Parse a standard `?bbox=min_x,min_y,max_x,max_y` query parameter (returns nil if invalid):
viewport = Saci::Geo::BBox.parse?(params["bbox"]?, 4326)
```

## Parsing and serialization

| Method | Description |
| --- | --- |
| `geom.to_ewkb` | Little-endian PostGIS EWKB bytes (includes dimension flags and top-level SRID). |
| `geom.to_ewkb_hex` | Uppercase hex string of `to_ewkb` (PostGIS text representation). |
| `geom.to_wkb` | Little-endian ISO WKB bytes (dimension codes `1000`/`2000`/`3000`, no SRID). |
| `Saci::Geo::Geometry.from_wkb(bytes)` | Decodes WKB, ISO WKB, and EWKB in either little-endian or big-endian byte order. |
| `Saci::Geo::Geometry.from_hex(str)` | Decodes hex WKB/EWKB (accepts an optional `\x` prefix). |
| `geom.to_geojson` / `geom.to_json` | RFC 7946 GeoJSON geometry string (M values are omitted per the GeoJSON spec). |
| `geom.as_geojson` | Returns the GeoJSON geometry as a `JSON::Any`. |
| `Saci::Geo::Geometry.from_geojson(input, srid: 4326)` | Parses a GeoJSON geometry `String` or `JSON::Any` (also extracts the geometry from a GeoJSON `Feature` and reads an EPSG SRID from a legacy `crs` member if present). |
| `Saci::Geo::Geometry.from_json(str)` | Standard Crystal `JSON` deserializer (defaults to SRID 4326). |
| `geom.to_wkt` | ISO WKT string (for example `"POINT Z (1 2 3)"`, `"POINT EMPTY"`), without an `SRID=` prefix. |
| `geom.to_s` | EWKT string: prefixes `"SRID=<n>;"` when `srid` is set, otherwise identical to `to_wkt`. |

WKT output is write-only; use WKB/EWKB or GeoJSON to parse geometries back into `Saci::Geo::Geometry` values. Malformed WKB, hex, or GeoJSON input raises `Saci::Geo::ParseError`.

### GeoJSON features and feature collections

`Saci::Geo::Feature` and `Saci::Geo::FeatureCollection` read and write RFC 7946 GeoJSON documents:

```crystal
feature = Saci::Geo::Feature.new(
  Saci::Geo::Point.new(-46.99, -22.97, srid: 4326),
  {"name" => JSON::Any.new("Central Station")},
  id: 1,
)

collection = Saci::Geo::FeatureCollection.new([feature])
json = collection.to_geojson
parsed = Saci::Geo::FeatureCollection.from_geojson(json, srid: 4326)
```

Build a `FeatureCollection` directly from model records with `FeatureCollection.from_records`:

```crystal
fc = Saci::Geo::FeatureCollection.from_records(
  Zone.where(active: true),
  :geom,
  only: [:code, :name],
  id: true,
)
```

- `geometry` (default `:geom`): name of the geometry column.
- `only:` / `except:`: filter which non-geometry columns are included in `properties`.
- `id:` (default `true`): puts the record's primary key in the GeoJSON feature's top-level `id` field and omits it from `properties`.

## Spatial queries

All spatial helpers are available both as chainable `Saci::Record::Query` methods and as model class methods. They require PostgreSQL with PostGIS and raise `ArgumentError` on SQLite or MySQL.

```crystal
Zone.within(:geom, region_bbox)                        # ST_Within(geom, ST_MakeEnvelope(...))
Zone.intersects(:geom, road_line)                      # ST_Intersects(geom, ?)
Zone.in_bbox(:geom, -47.1, -23.0, -46.9, -22.8, 4326)  # geom && ST_MakeEnvelope(...)
Place.dwithin(:location, point, 500)                   # ST_DWithin(location::geography, ?::geography, 500)
Place.nearest(:location, point, 5)                     # ORDER BY location <-> '...' LIMIT 5

Zone.where(active: true).intersects(:geom, viewport).order(:code)
```

| Helper | SQL generated | Notes |
| --- | --- | --- |
| `within(col, area)` | `ST_Within(col, ...)` | `area` can be a `Saci::Geo::Geometry` or `Saci::Geo::BBox`. |
| `intersects(col, area)` | `ST_Intersects(col, ...)` | `area` can be a `Saci::Geo::Geometry` or `Saci::Geo::BBox`. |
| `in_bbox(col, bbox)` / `in_bbox(col, min_x, min_y, max_x, max_y, srid = 4326)` | `col && ST_MakeEnvelope(...)` | Fast bounding-box overlap check served by the GiST index alone; suited for map viewport filtering. |
| `dwithin(col, geom, distance, geography: true)` | `ST_DWithin(...)` | With `geography: true` (default), casts both sides to `geography` so `distance` is in meters for any lon/lat SRID. Pass `geography: false` to measure in the column's native units. |
| `nearest(col, geom, k)` | `ORDER BY col <-> '...' LIMIT k` | Returns the `k` closest rows, nearest first; index-assisted KNN search with a GiST index. |

Important details:

- Match the query geometry's SRID to the column's SRID; Saci does not implicitly wrap predicates in `ST_Transform`. `BBox` defaults to SRID `4326`.
- When using `dwithin` with `geography: true` on a `geometry` column, add a functional GiST index so PostgreSQL can use an index scan:

```crystal
add_index :places, "(location::geography)", using: :gist
```

See [Queries](queries.md) for combining spatial predicates with standard `where`, `joins`, `order`, and pagination.

## Vector tiles (MVT)

`Query#to_mvt` and `Model.to_mvt` generate a Mapbox Vector Tile in a single `ST_AsMVT` query. Scope conditions, joins, ordering, and limits are preserved. Rows are pre-filtered against `ST_TileEnvelope(z, x, y)` using `&&` (hitting the GiST index) and clipped with `ST_AsMVTGeom`.

```crystal
tile_bytes = Zone.where(active: true).to_mvt(
  12, 1513, 2316,
  geom: :geom,
  columns: [:code, :name],
  layer: "zones",
  srid: 4326,
)
```

### `to_mvt` and `mvt_sql` options

| Option | Default | Description |
| --- | --- | --- |
| `geom` | `:geom` | Spatial column name. |
| `columns` | `[] of String` | Non-geometry columns to include as MVT feature properties. |
| `layer` | Table name (without schema prefix) | Layer name inside the vector tile. |
| `extent` | `4096` | Tile coordinate extent passed to `ST_AsMVTGeom` and `ST_AsMVT`. |
| `buffer` | `64` | Clipping buffer in tile extent units passed to `ST_AsMVTGeom`. |
| `srid` | `nil` (auto-detected) | Column SRID. When `nil`, Saci looks up `ST_SRID` from a non-null row; passing `3857` skips `ST_Transform` altogether. |

Use `mvt_sql(z, x, y, ...)` to inspect the generated `{sql, bind_values}` tuple without executing it.

### Tile coordinates (`Saci::Geo::Tile`)

`Saci::Geo::Tile` validates Web Mercator XYZ tile coordinates (zoom `0..30`, raising `ArgumentError` if out of bounds):

```crystal
# Parse route parameters (accepts optional `.mvt` or `.pbf` suffix on y):
tile = Saci::Geo::Tile.parse?(params["z"]?, params["x"]?, params["y"]?)

# Find the tile containing a longitude/latitude at zoom 12:
tile = Saci::Geo::Tile.containing(-46.995, -22.995, 12)
tile.to_s         # => "12/1513/2316"
tile.bbox         # => Saci::Geo::BBox in EPSG:4326
tile.envelope_sql # => "ST_TileEnvelope(12, 1513, 2316)"
```

## Controller helpers

`saci/geo` adds `render_mvt` and `render_geojson` to `Saci::Controller`.

```crystal
class MapController < ApplicationController
  def tile
    tile = Saci::Geo::Tile.parse?(params["z"]?, params["x"]?, params["y"]?)
    return head(:not_found) unless tile

    bytes = Zone.to_mvt(tile.z, tile.x, tile.y, columns: [:code, :name], srid: 4326)
    render_mvt bytes, max_age: 1.day
  end

  def zones
    bbox = Saci::Geo::BBox.parse?(params["bbox"]?, 4326)
    scope = bbox ? Zone.in_bbox(:geom, bbox) : Zone.none
    render_geojson scope, geometry: :geom, only: [:code, :name]
  end
end
```

### `render_mvt` options

| Option | Default | Description |
| --- | --- | --- |
| `max_age` | `1.hour` | `max-age` duration for `Cache-Control` (ignored if `cache_control:` is set). |
| `public` | `true` | Sets `public` or `private` in `Cache-Control`. |
| `cache_control` | `nil` | Literal `Cache-Control` header string overriding `max_age:` and `public:`. |
| `etag` | `true` | Sends a weak `ETag` and responds with `304 Not Modified` when `If-None-Match` matches. |
| `empty_status` | `204` | Status code or symbol returned when `bytes` is empty. |

`render_mvt` sets `Content-Type: application/vnd.mapbox-vector-tile` and `Vary: Accept-Encoding`. When the client accepts `gzip`, uncompressed tiles are gzipped (and pre-gzipped bytes from a tile cache are sent as-is); when the client refuses `gzip`, pre-gzipped bytes are inflated. Because `Content-Encoding` is set directly, Saci's compression middleware does not double-compress the response.

### `render_geojson` options

`render_geojson` sends `Content-Type: application/geo+json`. It accepts either a `FeatureCollection` / `Feature` / `Geometry` (with `status: 200`), or any `Enumerable` of model records (such as a `Query` or `Array`) with the following options:

| Option | Default | Description |
| --- | --- | --- |
| `geometry` | `:geom` | Geometry column name on the records. |
| `only` | `nil` | Array of column names to include in feature `properties`. |
| `except` | `nil` | Array of column names to omit from feature `properties`. |
| `id` | `true` | Whether to populate each feature's top-level `id` from the primary key. |
| `status` | `200` | HTTP status code or symbol. |

## Map front end and Content Security Policy

If you render vector tiles or GeoJSON with MapLibre GL JS, two browser behaviors interact with Saci's default Content Security Policy (`default-src 'self'`). See [Security](security.md) for configuring CSP in Saci.

1. **Control icons use `data:` URIs**: MapLibre GL's navigation and attribution controls embed SVG icons as `data:` URLs. Allow them by adding `img-src 'self' data:` in `config/initializers/content_security_policy.cr`.
2. **Use the CSP worker build**: the default MapLibre GL bundle creates a Web Worker from a `blob:` URL and uses dynamic code evaluation, which strict nonce-based policies reject. Serve MapLibre's CSP build (`maplibre-gl-csp.js` and `maplibre-gl-csp-worker.js`) from your own assets or Vite bundle so the worker is same-origin, and configure the worker URL before creating a map:

```js
maplibregl.setWorkerUrl("/assets/maplibre-gl-csp-worker.js");
```

With the CSP build, your policy needs no `'unsafe-inline'`, `'unsafe-eval'`, or `blob:` sources:

```text
default-src 'self'; script-src 'self' 'nonce'; img-src 'self' data:; worker-src 'self'
```

Add external tile, glyph, sprite, or API origins to `connect-src` and `img-src` if you load map styles from third-party hosts. Vector tiles served by `render_mvt` and PMTiles hosted by your Saci app are same-origin.
