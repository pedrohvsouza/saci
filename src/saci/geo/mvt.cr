require "compress/gzip"

module Saci
  module Geo
    # MIME type of Mapbox Vector Tiles.
    MVT_CONTENT_TYPE = "application/vnd.mapbox-vector-tile"

    # GeoJSON MIME type (RFC 7946).
    GEOJSON_CONTENT_TYPE = "application/geo+json"

    # A web-mercator (XYZ) tile address. Raises `ArgumentError` when *x* or
    # *y* is outside the zoom level's grid.
    struct Tile
      MAX_ZOOM = 30

      getter z : Int32
      getter x : Int32
      getter y : Int32

      def initialize(z : Int, x : Int, y : Int)
        unless 0 <= z <= MAX_ZOOM
          raise ArgumentError.new("Tile zoom #{z} is out of range (0..#{MAX_ZOOM})")
        end
        size = 1_i64 << z
        unless 0 <= x < size && 0 <= y < size
          raise ArgumentError.new("Tile #{z}/#{x}/#{y} is outside the grid (0..#{size - 1})")
        end
        @z, @x, @y = z.to_i32, x.to_i32, y.to_i32
      end

      # Parses route parameters (`"12"`, `"1517"`, `"2323.mvt"`); nil when
      # any is missing, not a number or out of range.
      def self.parse?(z : String?, x : String?, y : String?) : Tile?
        zi = z.try(&.to_i?)
        xi = x.try(&.to_i?)
        yi = y.try { |v| v.sub(/\.(mvt|pbf)\z/, "").to_i? }
        return nil unless zi && xi && yi
        new(zi, xi, yi)
      rescue ArgumentError
        nil
      end

      # The tile at zoom *z* that contains longitude/latitude *lon*, *lat*.
      def self.containing(lon : Number, lat : Number, z : Int) : Tile
        n = 1_i64 << z
        rad = lat.to_f64 * Math::PI / 180.0
        x = ((lon.to_f64 + 180.0) / 360.0 * n).floor.to_i64.clamp(0_i64, n - 1)
        y = ((1.0 - Math.log(Math.tan(rad) + 1.0 / Math.cos(rad)) / Math::PI) / 2.0 * n).floor.to_i64.clamp(0_i64, n - 1)
        new(z, x, y)
      end

      # `ST_TileEnvelope(z, x, y)`, the tile bounds in EPSG:3857.
      def envelope_sql : String
        "ST_TileEnvelope(#{@z}, #{@x}, #{@y})"
      end

      # Tile bounds in longitude/latitude (EPSG:4326).
      def bbox : BBox
        n = 1_i64 << @z
        west = @x / n * 360.0 - 180.0
        east = (@x + 1) / n * 360.0 - 180.0
        north = Math.atan(Math.sinh(Math::PI * (1 - 2 * @y / n))) * 180.0 / Math::PI
        south = Math.atan(Math.sinh(Math::PI * (1 - 2 * (@y + 1) / n))) * 180.0 / Math::PI
        BBox.new(west, south, east, north, 4326)
      end

      def to_s(io : IO) : Nil
        io << @z << '/' << @x << '/' << @y
      end
    end

    # :nodoc:
    def self.gzipped?(bytes : Bytes) : Bool
      bytes.size >= 2 && bytes[0] == 0x1f_u8 && bytes[1] == 0x8b_u8
    end

    # :nodoc:
    def self.gzip(bytes : Bytes) : Bytes
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz.write(bytes) }
      io.to_slice
    end

    # :nodoc:
    def self.gunzip(bytes : Bytes) : Bytes
      Compress::Gzip::Reader.open(IO::Memory.new(bytes)) { |gz| gz.getb_to_end }
    end
  end
end
