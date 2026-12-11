module Saci
  module Geo
    # SQL literal for a finite number (inlined, never user text).
    def self.number_sql(value : Number) : String
      f = value.to_f64
      raise ArgumentError.new("Expected a finite number, got #{value}") unless f.finite?
      f == f.trunc && f.abs < 1e15 ? f.to_i64.to_s : f.to_s
    end

    # `ST_MakeEnvelope(...)` for a bounding box.
    def self.envelope_sql(bbox : BBox) : String
      coords = bbox.to_a.map { |v| number_sql(v) }.join(", ")
      bbox.srid ? "ST_MakeEnvelope(#{coords}, #{bbox.srid})" : "ST_MakeEnvelope(#{coords})"
    end

    # A geometry as an untyped SQL literal (hex EWKB contains only
    # `[0-9A-F]`); PostgreSQL resolves it as `geometry` or `geography`
    # from the other operand.
    def self.literal_sql(geom : Geometry) : String
      "'#{geom.to_ewkb_hex}'"
    end
  end

  module Record
    class Query(T)
      # Rows whose *column* lies inside *area* (`ST_Within`; a `BBox`
      # becomes `ST_MakeEnvelope`).
      def within(column : Symbol | String, area : Geo::Geometry | Geo::BBox) : Query(T)
        spatial_predicate("ST_Within", "within", column, area)
      end

      # Rows whose *column* intersects *area* (`ST_Intersects`).
      def intersects(column : Symbol | String, area : Geo::Geometry | Geo::BBox) : Query(T)
        spatial_predicate("ST_Intersects", "intersects", column, area)
      end

      # Rows whose *column* bounding box overlaps *bbox* (`&&`, answered by
      # the GiST index alone; the usual map viewport filter).
      def in_bbox(column : Symbol | String, bbox : Geo::BBox) : Query(T)
        Geo.require_postgres!(adapter, "in_bbox")
        where("#{qualified(column)} && #{Geo.envelope_sql(bbox)}")
      end

      def in_bbox(column : Symbol | String, min_x : Number, min_y : Number, max_x : Number, max_y : Number, srid : Int32? = 4326) : Query(T)
        in_bbox(column, Geo::BBox.new(min_x, min_y, max_x, max_y, srid))
      end

      # Rows within *distance* of *geom*. By default both sides are cast to
      # `geography`, so the distance is in meters whatever the SRID (an
      # index needs to be on `(column::geography)` for this to use it).
      # `geography: false` compares in the column's own units instead.
      def dwithin(column : Symbol | String, geom : Geo::Geometry, distance : Number, *, geography : Bool = true) : Query(T)
        Geo.require_postgres!(adapter, "dwithin")
        meters = Geo.number_sql(distance)
        if geography
          where("ST_DWithin(#{qualified(column)}::geography, ?::geography, #{meters})", [geom.to_ewkb_hex] of Value)
        else
          where("ST_DWithin(#{qualified(column)}, ?, #{meters})", [geom.to_ewkb_hex] of Value)
        end
      end

      # The *k* rows closest to *geom*, nearest first (KNN `<->`, served by
      # the GiST index).
      def nearest(column : Symbol | String, geom : Geo::Geometry, k : Int) : Query(T)
        Geo.require_postgres!(adapter, "nearest")
        order_raw("#{qualified(column)} <-> #{Geo.literal_sql(geom)}").limit(k)
      end

      # Builds the `ST_AsMVT` query for tile *z*/*x*/*y* over this scope:
      # returns the SQL and its bind values (see `to_mvt`).
      def mvt_sql(z : Int, x : Int, y : Int, *, geom : Symbol | String = :geom, columns : Array = [] of String, layer : String? = nil, extent : Int32 = 4096, buffer : Int32 = 64, srid : Int32? = nil) : Tuple(String, Array(Value))
        tile = Geo::Tile.new(z, x, y)
        ad = :postgres
        geom_sql = qualified(geom)
        envelope = tile.envelope_sql
        source_srid = srid ? srid.to_s : "(SELECT ST_SRID(#{Record.quote(geom.to_s, ad)}) FROM #{from_sql(ad)} WHERE #{Record.quote(geom.to_s, ad)} IS NOT NULL LIMIT 1)"
        projected = srid == 3857 ? "#{geom_sql}::geometry" : "ST_Transform(#{geom_sql}::geometry, 3857)"
        bounds = srid == 3857 ? envelope : "ST_Transform(#{envelope}, #{source_srid})"
        props = columns.map { |c| ", #{qualified(c)}" }.join
        conditions = @conditions + ["#{geom_sql} && #{bounds}"]
        inner = "SELECT ST_AsMVTGeom(#{projected}, #{envelope}, #{extent}, #{buffer}, true) AS mvt_geom#{props} " \
                "FROM #{from_sql(ad)}#{joins_sql} WHERE #{conditions.join(" AND ")}#{order_sql}#{limit_sql(ad)}"
        name = (layer || @klass.table_name.split('.').last).gsub("'", "''")
        sql = "#{annotation_sql}SELECT ST_AsMVT(mvt, '#{name}', #{extent}, 'mvt_geom') FROM (#{inner}) AS mvt"
        {sql, @params.dup}
      end

      # Mapbox Vector Tile bytes for tile *z*/*x*/*y*: the rows of this
      # scope whose *geom* touches the tile, with *columns* as feature
      # properties (render them with `render_mvt`). *srid* is the column's
      # SRID (looked up from the table when omitted). The layer is named
      # after the table unless *layer* is given.
      def to_mvt(z : Int, x : Int, y : Int, *, geom : Symbol | String = :geom, columns : Array = [] of String, layer : String? = nil, extent : Int32 = 4096, buffer : Int32 = 64, srid : Int32? = nil) : Bytes
        Geo.require_postgres!(adapter, "to_mvt")
        return Bytes.empty if @none_flag
        sql, args = mvt_sql(z, x, y, geom: geom, columns: columns, layer: layer, extent: extent, buffer: buffer, srid: srid)
        case value = Record.select_value(sql, args, db: @klass.connection)
        when Bytes then value
        else            Bytes.empty
        end
      end

      private def spatial_predicate(function : String, helper : String, column : Symbol | String, area : Geo::Geometry | Geo::BBox) : Query(T)
        Geo.require_postgres!(adapter, helper)
        case area
        when Geo::BBox then where("#{function}(#{qualified(column)}, #{Geo.envelope_sql(area)})")
        else                where("#{function}(#{qualified(column)}, ?)", [area.to_ewkb_hex] of Value)
        end
      end
    end

    class Base
      def self.within(column : Symbol | String, area : Geo::Geometry | Geo::BBox) : Query(self)
        all.within(column, area)
      end

      def self.intersects(column : Symbol | String, area : Geo::Geometry | Geo::BBox) : Query(self)
        all.intersects(column, area)
      end

      def self.in_bbox(column : Symbol | String, bbox : Geo::BBox) : Query(self)
        all.in_bbox(column, bbox)
      end

      def self.in_bbox(column : Symbol | String, min_x : Number, min_y : Number, max_x : Number, max_y : Number, srid : Int32? = 4326) : Query(self)
        all.in_bbox(column, min_x, min_y, max_x, max_y, srid)
      end

      def self.dwithin(column : Symbol | String, geom : Geo::Geometry, distance : Number, *, geography : Bool = true) : Query(self)
        all.dwithin(column, geom, distance, geography: geography)
      end

      def self.nearest(column : Symbol | String, geom : Geo::Geometry, k : Int) : Query(self)
        all.nearest(column, geom, k)
      end

      def self.to_mvt(z : Int, x : Int, y : Int, *, geom : Symbol | String = :geom, columns : Array = [] of String, layer : String? = nil, extent : Int32 = 4096, buffer : Int32 = 64, srid : Int32? = nil) : Bytes
        all.to_mvt(z, x, y, geom: geom, columns: columns, layer: layer, extent: extent, buffer: buffer, srid: srid)
      end
    end
  end
end
