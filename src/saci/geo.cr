# Optional PostGIS support. Not loaded by `require "saci"`; apps opt in:
#
# ```
# require "pg"
# require "saci"
# require "saci/geo"
# ```
#
# Adds geometry values with WKB/EWKB and GeoJSON codecs (`Saci::Geo`),
# the `Saci::Geo::Geometry` model column type, `t.geometry` /
# `t.geography` migration helpers, spatial query helpers (`within`,
# `intersects`, `in_bbox`, `dwithin`, `nearest`), vector tile queries
# (`to_mvt`) and the `render_mvt` / `render_geojson` controller helpers.
# See docs/guides/geo.md.
require "../saci"
require "./geo/geometry"
require "./geo/wkb"
require "./geo/geojson"
require "./geo/type"
require "./geo/migration"
require "./geo/mvt"
require "./geo/query"
require "./geo/controller"
