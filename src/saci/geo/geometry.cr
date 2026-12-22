require "json"

module Saci
  module Geo
    # One coordinate tuple: `[x, y]`, `[x, y, z]`, `[x, y, m]` or
    # `[x, y, z, m]` (longitude first for geographic SRIDs).
    alias Position = Array(Float64)

    # Raised when WKB, hex or GeoJSON input cannot be decoded.
    class ParseError < Exception
    end

    # Base class of every geometry. Values are compared structurally
    # (type, SRID, dimensions and coordinates).
    abstract class Geometry
      property srid : Int32?
      getter? has_z : Bool
      getter? has_m : Bool

      def initialize(@srid : Int32?, @has_z : Bool, @has_m : Bool)
      end

      # OGC type name (`"MultiPolygon"`), also used by GeoJSON.
      abstract def geometry_type : String
      abstract def empty? : Bool
      abstract def each_position(& : Position ->) : Nil

      # WKB type code without dimension flags (1 = Point ... 7 = GeometryCollection).
      abstract def wkb_code : UInt32

      # Number of ordinates per position.
      def dimensions : Int32
        2 + (has_z? ? 1 : 0) + (has_m? ? 1 : 0)
      end

      # Bounding box, or nil for an empty geometry.
      def bbox : BBox?
        min_x = min_y = Float64::INFINITY
        max_x = max_y = -Float64::INFINITY
        each_position do |pos|
          next if pos[0].nan?
          min_x = pos[0] if pos[0] < min_x
          max_x = pos[0] if pos[0] > max_x
          min_y = pos[1] if pos[1] < min_y
          max_y = pos[1] if pos[1] > max_y
        end
        return nil if min_x > max_x
        BBox.new(min_x, min_y, max_x, max_y, srid)
      end

      # Extended WKB (PostGIS flavor: dimension and SRID flags in the type
      # word), little-endian.
      def to_ewkb : Bytes
        WKB.encode(self, ewkb: true)
      end

      # ISO WKB (no SRID), little-endian.
      def to_wkb : Bytes
        WKB.encode(self, ewkb: false)
      end

      # Uppercase hex of `to_ewkb`, the text form PostGIS prints and parses.
      def to_ewkb_hex : String
        to_ewkb.hexstring.upcase
      end

      def to_geojson : String
        to_json
      end

      def as_geojson : JSON::Any
        JSON.parse(to_json)
      end

      def to_json(json : JSON::Builder) : Nil
        GeoJSON.write(json, self)
      end

      # Plain well-known text (WKT); `to_s` adds `SRID=n;` when the SRID is known.
      def to_wkt : String
        String.build { |io| WKT.write(io, self) }
      end

      # Well-known text prefixed with `SRID=n;` when the SRID is known.
      def to_s(io : IO) : Nil
        io << "SRID=" << srid << ';' if srid
        WKT.write(io, self)
      end

      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << ' '
        to_s(io)
        io << '>'
      end

      def ==(other : Geometry) : Bool
        to_ewkb == other.to_ewkb
      end

      def ==(other) : Bool
        false
      end

      def hash(hasher)
        to_ewkb.hash(hasher)
      end

      def self.from_wkb(bytes : Bytes) : Geometry
        WKB.decode(bytes)
      end

      def self.from_hex(hex : String) : Geometry
        WKB.decode_hex(hex)
      end

      def self.from_geojson(input : String | JSON::Any, srid : Int32? = 4326) : Geometry
        GeoJSON.parse_geometry(input, srid)
      end

      def self.new(pull : JSON::PullParser) : Geometry
        GeoJSON.parse_geometry(JSON::Any.new(pull), 4326)
      end

      # :nodoc:
      def self.infer_z(positions : Enumerable(Position), z : Bool?, m : Bool) : Bool
        return z unless z.nil?
        first = positions.first?
        return false unless first
        m ? first.size >= 4 : first.size >= 3
      end

      protected def check_position(pos : Position) : Position
        unless pos.size == dimensions
          raise ArgumentError.new("#{geometry_type}: position #{pos.inspect} has #{pos.size} ordinates, expected #{dimensions}")
        end
        pos
      end
    end

    class Point < Geometry
      getter coordinates : Position

      def initialize(x : Number, y : Number, z : Number? = nil, *, m : Number? = nil, srid : Int32? = nil)
        coords = [x.to_f64, y.to_f64]
        coords << z.to_f64 if z
        coords << m.to_f64 if m
        super(srid, !z.nil?, !m.nil?)
        @coordinates = coords
      end

      def initialize(coordinates : Position, *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false)
        super(srid, Geometry.infer_z([coordinates], z, m), m)
        @coordinates = coordinates.empty? ? coordinates : check_position(coordinates)
      end

      def self.empty(srid : Int32? = nil, z : Bool = false, m : Bool = false) : Point
        new([] of Float64, srid: srid, z: z, m: m)
      end

      def geometry_type : String
        "Point"
      end

      def wkb_code : UInt32
        1_u32
      end

      def empty? : Bool
        @coordinates.empty?
      end

      def x : Float64
        @coordinates[0]
      end

      def y : Float64
        @coordinates[1]
      end

      def z : Float64?
        has_z? ? @coordinates[2] : nil
      end

      def m : Float64?
        has_m? ? @coordinates[has_z? ? 3 : 2] : nil
      end

      def each_position(& : Position ->) : Nil
        yield @coordinates unless empty?
      end
    end

    class LineString < Geometry
      getter points : Array(Position)

      def initialize(@points : Array(Position), *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false)
        super(srid, Geometry.infer_z(@points, z, m), m)
        @points.each { |pos| check_position(pos) }
      end

      def geometry_type : String
        "LineString"
      end

      def wkb_code : UInt32
        2_u32
      end

      def empty? : Bool
        @points.empty?
      end

      def closed? : Bool
        !empty? && @points.first == @points.last
      end

      def each_position(& : Position ->) : Nil
        @points.each { |pos| yield pos }
      end
    end

    # A polygon is a list of linear rings: the exterior ring first, then
    # holes. Rings are expected to be closed (first position == last).
    class Polygon < Geometry
      getter rings : Array(Array(Position))

      def initialize(@rings : Array(Array(Position)), *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false)
        super(srid, Geometry.infer_z(@rings.first? || [] of Position, z, m), m)
        @rings.each { |ring| ring.each { |pos| check_position(pos) } }
      end

      def geometry_type : String
        "Polygon"
      end

      def wkb_code : UInt32
        3_u32
      end

      def empty? : Bool
        @rings.empty?
      end

      def exterior : Array(Position)?
        @rings.first?
      end

      def holes : Array(Array(Position))
        @rings.size > 1 ? @rings[1..] : [] of Array(Position)
      end

      def each_position(& : Position ->) : Nil
        @rings.each { |ring| ring.each { |pos| yield pos } }
      end
    end

    # Marks Multi* geometries and GeometryCollection.
    module Collection
    end

    # Shared body of Multi* geometries and GeometryCollection: a list of
    # *member* geometries that share the collection's SRID and dimensions.
    macro collection_of(member)
      include Collection

      getter geometries : Array({{member}})

      def initialize(@geometries : Array({{member}}), *, srid : Int32? = nil, z : Bool? = nil, m : Bool? = nil)
        first = @geometries.first?
        super(srid, z.nil? ? (first ? first.has_z? : false) : z, m.nil? ? (first ? first.has_m? : false) : m)
        @geometries.each do |child|
          if child.has_z? != has_z? || child.has_m? != has_m?
            raise ArgumentError.new("#{geometry_type}: every member must have the same dimensions")
          end
          child.srid = srid
        end
      end

      def srid=(value : Int32?)
        @srid = value
        @geometries.each { |child| child.srid = value }
        value
      end

      def size : Int32
        @geometries.size
      end

      def [](index : Int) : {{member}}
        @geometries[index]
      end

      def each(& : {{member}} ->) : Nil
        @geometries.each { |child| yield child }
      end

      def empty? : Bool
        @geometries.empty?
      end

      def each_position(& : Saci::Geo::Position ->) : Nil
        @geometries.each { |child| child.each_position { |pos| yield pos } }
      end
    end

    class MultiPoint < Geometry
      Geo.collection_of(Point)

      def self.new(positions : Array(Position), *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false) : MultiPoint
        has_z = Geometry.infer_z(positions, z, m)
        new(positions.map { |pos| Point.new(pos, z: has_z, m: m) }, srid: srid, z: has_z, m: m)
      end

      def geometry_type : String
        "MultiPoint"
      end

      def wkb_code : UInt32
        4_u32
      end

      def points : Array(Point)
        @geometries
      end
    end

    class MultiLineString < Geometry
      Geo.collection_of(LineString)

      def self.new(lines : Array(Array(Position)), *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false) : MultiLineString
        has_z = Geometry.infer_z(lines.first? || [] of Position, z, m)
        new(lines.map { |line| LineString.new(line, z: has_z, m: m) }, srid: srid, z: has_z, m: m)
      end

      def geometry_type : String
        "MultiLineString"
      end

      def wkb_code : UInt32
        5_u32
      end

      def line_strings : Array(LineString)
        @geometries
      end
    end

    class MultiPolygon < Geometry
      Geo.collection_of(Polygon)

      def self.new(polygons : Array(Array(Array(Position))), *, srid : Int32? = nil, z : Bool? = nil, m : Bool = false) : MultiPolygon
        has_z = Geometry.infer_z(polygons.first?.try(&.first?) || [] of Position, z, m)
        new(polygons.map { |rings| Polygon.new(rings, z: has_z, m: m) }, srid: srid, z: has_z, m: m)
      end

      def geometry_type : String
        "MultiPolygon"
      end

      def wkb_code : UInt32
        6_u32
      end

      def polygons : Array(Polygon)
        @geometries
      end
    end

    class GeometryCollection < Geometry
      Geo.collection_of(Geometry)

      def geometry_type : String
        "GeometryCollection"
      end

      def wkb_code : UInt32
        7_u32
      end
    end

    # Axis-aligned bounding box (`min_x, min_y, max_x, max_y`, in the units
    # of `srid`).
    struct BBox
      getter min_x : Float64
      getter min_y : Float64
      getter max_x : Float64
      getter max_y : Float64
      getter srid : Int32?

      def initialize(min_x : Number, min_y : Number, max_x : Number, max_y : Number, @srid : Int32? = 4326)
        @min_x, @min_y, @max_x, @max_y = min_x.to_f64, min_y.to_f64, max_x.to_f64, max_y.to_f64
        unless {@min_x, @min_y, @max_x, @max_y}.all?(&.finite?)
          raise ArgumentError.new("BBox: coordinates must be finite")
        end
        if @min_x > @max_x || @min_y > @max_y
          raise ArgumentError.new("BBox: min must not exceed max (#{to_a.join(",")})")
        end
      end

      # Parses `"min_x,min_y,max_x,max_y"` (the usual `?bbox=` parameter);
      # nil when malformed.
      def self.parse?(value : String?, srid : Int32? = 4326) : BBox?
        return nil unless value
        parts = value.split(',').map(&.strip.to_f64?)
        return nil unless parts.size == 4 && parts.all?
        nums = parts.map(&.not_nil!)
        new(nums[0], nums[1], nums[2], nums[3], srid)
      rescue ArgumentError
        nil
      end

      def to_a : Array(Float64)
        [@min_x, @min_y, @max_x, @max_y]
      end

      def to_polygon : Polygon
        Polygon.new([[[@min_x, @min_y], [@max_x, @min_y], [@max_x, @max_y], [@min_x, @max_y], [@min_x, @min_y]]], srid: @srid)
      end

      def to_json(json : JSON::Builder) : Nil
        to_a.to_json(json)
      end
    end
  end
end
