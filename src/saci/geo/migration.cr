module Saci
  module Geo
    GEOMETRY_TYPE_NAMES = {
      geometry:            "Geometry",
      point:               "Point",
      line_string:         "LineString",
      polygon:             "Polygon",
      multi_point:         "MultiPoint",
      multi_line_string:   "MultiLineString",
      multi_polygon:       "MultiPolygon",
      geometry_collection: "GeometryCollection",
    }

    # Column SQL type in the form PostgreSQL prints it back
    # (`format_type`), so schema dumps reload exactly:
    # `geometry(MultiPolygon,4674)`, `geography(PointZ,4326)`, `geometry`.
    def self.column_sql_type(kind : String, type : Symbol, srid : Int32?, z : Bool, m : Bool) : String
      name = GEOMETRY_TYPE_NAMES[type]? || raise ArgumentError.new("Unknown geometry type #{type.inspect} (expected one of #{GEOMETRY_TYPE_NAMES.keys.join(", ")})")
      name += "Z" if z
      name += "M" if m
      return kind if type == :geometry && !z && !m && srid.nil?
      srid ? "#{kind}(#{name},#{srid})" : "#{kind}(#{name})"
    end
  end

  module Record
    class TableDefinition
      # PostGIS `geometry` column: `t.geometry :geom, type: :multi_polygon,
      # srid: 4674`. `z:` / `m:` add dimensions; without `type:` and
      # `srid:` the column accepts any geometry. PostgreSQL only (SQLite
      # raises `ArgumentError` when the table is created).
      def geometry(name : String | Symbol, *, type : Symbol = :geometry, srid : Int32? = nil, z : Bool = false, m : Bool = false, null : Bool = true)
        column(name, sql_type: Geo.column_sql_type("geometry", type, srid, z, m), null: null)
      end

      # PostGIS `geography` column (geodetic, distances in meters); the
      # SRID defaults to 4326.
      def geography(name : String | Symbol, *, type : Symbol = :geometry, srid : Int32 = 4326, z : Bool = false, m : Bool = false, null : Bool = true)
        column(name, sql_type: Geo.column_sql_type("geography", type, srid, z, m), null: null)
      end
    end

    class Migration
      # `add_column` for a `geometry` column (reversible in `change`).
      # PostgreSQL only, like `t.geometry`.
      def add_geometry_column(table : String | Symbol, name : String | Symbol, *, type : Symbol = :geometry, srid : Int32? = nil, z : Bool = false, m : Bool = false, null : Bool = true, if_not_exists : Bool = false) : Nil
        Geo.require_postgres!(Record.adapter_of(@db), "add_geometry_column")
        add_column(table, name, sql_type: Geo.column_sql_type("geometry", type, srid, z, m), null: null, if_not_exists: if_not_exists)
      end

      # `add_column` for a `geography` column (reversible in `change`).
      def add_geography_column(table : String | Symbol, name : String | Symbol, *, type : Symbol = :geometry, srid : Int32 = 4326, z : Bool = false, m : Bool = false, null : Bool = true, if_not_exists : Bool = false) : Nil
        Geo.require_postgres!(Record.adapter_of(@db), "add_geography_column")
        add_column(table, name, sql_type: Geo.column_sql_type("geography", type, srid, z, m), null: null, if_not_exists: if_not_exists)
      end
    end
  end
end
