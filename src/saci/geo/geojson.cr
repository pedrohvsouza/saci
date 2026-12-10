module Saci
  module Geo
    # GeoJSON (RFC 7946) reader and writer. GeoJSON carries no SRID: parsed
    # geometries get the `srid` argument (4326 by default) unless the
    # document has a legacy `crs` member naming an EPSG code. M values are
    # not part of GeoJSON and are dropped on output.
    module GeoJSON
      def self.write(json : JSON::Builder, geom : Geometry) : Nil
        json.object do
          json.field "type", geom.geometry_type
          if geom.is_a?(GeometryCollection)
            json.field "geometries" do
              json.array { geom.each { |child| write(json, child) } }
            end
          else
            json.field "coordinates" { coordinates(json, geom) }
          end
        end
      end

      private def self.coordinates(json : JSON::Builder, geom : Geometry) : Nil
        case geom
        when Point
          geom.empty? ? json.array { } : position(json, geom.coordinates, geom.has_z?)
        when LineString then positions(json, geom.points, geom.has_z?)
        when Polygon    then rings(json, geom.rings, geom.has_z?)
        when MultiPoint
          json.array { geom.each { |point| position(json, point.coordinates, geom.has_z?) } }
        when MultiLineString
          json.array { geom.each { |line| positions(json, line.points, geom.has_z?) } }
        when MultiPolygon
          json.array { geom.each { |poly| rings(json, poly.rings, geom.has_z?) } }
        end
      end

      private def self.rings(json : JSON::Builder, rings : Array(Array(Position)), z : Bool) : Nil
        json.array { rings.each { |ring| positions(json, ring, z) } }
      end

      private def self.positions(json : JSON::Builder, list : Array(Position), z : Bool) : Nil
        json.array { list.each { |pos| position(json, pos, z) } }
      end

      private def self.position(json : JSON::Builder, pos : Position, z : Bool) : Nil
        json.array do
          number(json, pos[0])
          number(json, pos[1])
          number(json, pos[2]) if z
        end
      end

      private def self.number(json : JSON::Builder, value : Float64) : Nil
        if value.finite? && value == value.trunc && value.abs < 1e15
          json.number(value.to_i64)
        else
          json.number(value)
        end
      end

      def self.parse_geometry(input : String | JSON::Any, srid : Int32? = 4326) : Geometry
        doc = input.is_a?(String) ? parse_json(input) : input
        srid = crs_srid(doc) || srid
        doc = doc["geometry"] if doc["type"]?.try(&.as_s?) == "Feature" && doc["geometry"]?
        geometry(doc, srid)
      end

      # The SRID named by a legacy `crs` member, if any.
      def self.crs_srid(doc : JSON::Any) : Int32?
        name = doc["crs"]?.try(&.["properties"]?).try(&.["name"]?).try(&.as_s?)
        return nil unless name
        return 4326 if name.ends_with?("CRS84")
        name.match(/EPSG:+(\d+)\z/).try(&.[1].to_i)
      end

      def self.parse_json(input : String) : JSON::Any
        JSON.parse(input)
      rescue ex : JSON::ParseException
        raise ParseError.new("GeoJSON: #{ex.message}")
      end

      private def self.geometry(doc : JSON::Any, srid : Int32?) : Geometry
        type = doc["type"]?.try(&.as_s?) || raise ParseError.new("GeoJSON: missing geometry type")
        if type == "GeometryCollection"
          list = doc["geometries"]?.try(&.as_a?) || raise ParseError.new("GeoJSON: GeometryCollection without geometries")
          children = list.map { |child| geometry(child, srid).as(Geometry) }
          return GeometryCollection.new(children, srid: srid)
        end
        coords = doc["coordinates"]? || raise ParseError.new("GeoJSON: #{type} without coordinates")
        case type
        when "Point"
          values = array(coords)
          values.empty? ? Point.empty(srid) : Point.new(position(coords), srid: srid)
        when "LineString"      then LineString.new(positions(coords), srid: srid)
        when "Polygon"         then Polygon.new(rings(coords), srid: srid)
        when "MultiPoint"      then MultiPoint.new(positions(coords), srid: srid)
        when "MultiLineString" then MultiLineString.new(rings(coords), srid: srid)
        when "MultiPolygon"    then MultiPolygon.new(array(coords).map { |poly| rings(poly) }, srid: srid)
        else                        raise ParseError.new("GeoJSON: unsupported geometry type #{type.inspect}")
        end
      rescue ex : ArgumentError
        raise ParseError.new("GeoJSON: #{ex.message}")
      end

      private def self.rings(value : JSON::Any) : Array(Array(Position))
        array(value).map { |ring| positions(ring) }
      end

      private def self.positions(value : JSON::Any) : Array(Position)
        array(value).map { |pos| position(pos) }
      end

      private def self.position(value : JSON::Any) : Position
        nums = array(value).map do |n|
          n.as_f? || n.as_i64?.try(&.to_f64) || raise ParseError.new("GeoJSON: non-numeric ordinate #{n.to_json}")
        end
        raise ParseError.new("GeoJSON: a position needs 2 or 3 numbers") unless 2 <= nums.size <= 3
        nums
      end

      private def self.array(value : JSON::Any) : Array(JSON::Any)
        value.as_a? || raise ParseError.new("GeoJSON: expected an array, got #{value.to_json}")
      end
    end

    # A GeoJSON Feature: a geometry plus properties and an optional id.
    class Feature
      property geometry : Geometry?
      property properties : Hash(String, JSON::Any)
      property id : JSON::Any?

      def initialize(@geometry : Geometry?, @properties : Hash(String, JSON::Any) = {} of String => JSON::Any, id : String | Int | JSON::Any | Nil = nil)
        @id = case id
              when Nil       then nil
              when JSON::Any then id
              when String    then JSON::Any.new(id)
              else                JSON::Any.new(id.to_i64)
              end
      end

      def self.from_geojson(input : String | JSON::Any, srid : Int32? = 4326) : Feature
        doc = input.is_a?(String) ? GeoJSON.parse_json(input) : input
        from_document(doc, GeoJSON.crs_srid(doc) || srid)
      end

      # :nodoc:
      def self.from_document(doc : JSON::Any, srid : Int32?) : Feature
        unless doc["type"]?.try(&.as_s?) == "Feature"
          raise ParseError.new("GeoJSON: expected a Feature")
        end
        geom = doc["geometry"]?
        geometry = geom.nil? || geom.raw.nil? ? nil : GeoJSON.parse_geometry(geom, srid)
        props = doc["properties"]?.try(&.as_h?) || {} of String => JSON::Any
        new(geometry, props, doc["id"]?)
      end

      def to_geojson : String
        to_json
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "type", "Feature"
          json.field "id", @id if @id
          json.field "geometry" { (g = @geometry) ? g.to_json(json) : json.null }
          json.field "properties", @properties
        end
      end
    end

    class FeatureCollection
      property features : Array(Feature)

      def initialize(@features : Array(Feature) = [] of Feature)
      end

      def <<(feature : Feature) : self
        @features << feature
        self
      end

      def size : Int32
        @features.size
      end

      def self.from_geojson(input : String | JSON::Any, srid : Int32? = 4326) : FeatureCollection
        doc = input.is_a?(String) ? GeoJSON.parse_json(input) : input
        unless doc["type"]?.try(&.as_s?) == "FeatureCollection"
          raise ParseError.new("GeoJSON: expected a FeatureCollection")
        end
        srid = GeoJSON.crs_srid(doc) || srid
        list = doc["features"]?.try(&.as_a?) || [] of JSON::Any
        new(list.map { |f| Feature.from_document(f, srid) })
      end

      # Builds features from model records: the geometry comes from the
      # *geometry* column, the id from the primary key and the properties
      # from the other columns (`only:` / `except:` narrow them).
      def self.from_records(records : Enumerable(T), geometry : Symbol | String = :geom, *, only : Array? = nil, except : Array? = nil, id : Bool = true) : FeatureCollection forall T
        geom_col = geometry.to_s
        keep = only.try(&.map(&.to_s))
        skip = except.try(&.map(&.to_s)) || [] of String
        collection = new
        records.each do |record|
          pk = record.class.primary_key_name
          props = {} of String => JSON::Any
          attrs = record.as_json
          attrs.each do |key, value|
            next if key == geom_col || (id && key == pk) || skip.includes?(key)
            next if keep && !keep.includes?(key)
            props[key] = value
          end
          feature_id = id ? attrs[pk]? : nil
          collection << Feature.new(Geo.cast(record.__saci_get_attr(geom_col)), props, feature_id)
        end
        collection
      end

      def to_geojson : String
        to_json
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "type", "FeatureCollection"
          json.field "features" do
            json.array { @features.each(&.to_json(json)) }
          end
        end
      end
    end
  end
end
