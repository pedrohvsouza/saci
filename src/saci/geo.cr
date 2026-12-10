# Optional PostGIS support. Not loaded by `require "saci"`; apps opt in:
#
# ```
# require "pg"
# require "saci"
# require "saci/geo"
# ```
#
# Adds geometry values with WKB/EWKB and GeoJSON codecs (`Saci::Geo`),
# the `Saci::Geo::Geometry` model column type and `t.geometry` /
# `t.geography` migration helpers.
require "../saci"
require "./geo/geometry"
require "./geo/wkb"
require "./geo/geojson"
require "./geo/type"
require "./geo/migration"
