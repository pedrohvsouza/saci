module Saci
  module Geo
    # WKB / EWKB codec. Reads both byte orders, ISO dimension codes
    # (`1001` = Point Z) and PostGIS EWKB flags (Z, M, SRID); writes
    # little-endian, either EWKB (with SRID) or ISO WKB.
    module WKB
      Z_FLAG    = 0x80000000_u32
      M_FLAG    = 0x40000000_u32
      SRID_FLAG = 0x20000000_u32

      def self.encode(geom : Geometry, *, ewkb : Bool = true) : Bytes
        io = IO::Memory.new
        write(io, geom, ewkb, top: true)
        io.to_slice
      end

      def self.decode(bytes : Bytes) : Geometry
        reader = Reader.new(bytes)
        geom = reader.read_geometry(nil)
        raise ParseError.new("WKB: #{bytes.size - reader.pos} trailing bytes") unless reader.pos == bytes.size
        geom
      end

      def self.decode_hex(hex : String) : Geometry
        hex = hex.strip
        hex = hex[2..] if hex.starts_with?("\\x")
        bytes = hex.hexbytes?
        raise ParseError.new("WKB: invalid hex string") unless bytes
        decode(bytes)
      end

      private def self.write(io : IO, geom : Geometry, ewkb : Bool, top : Bool) : Nil
        io.write_byte(1_u8)
        type = geom.wkb_code
        srid = geom.srid
        if ewkb
          type |= Z_FLAG if geom.has_z?
          type |= M_FLAG if geom.has_m?
          type |= SRID_FLAG if top && srid
        else
          type += 1000 if geom.has_z?
          type += 2000 if geom.has_m?
        end
        io.write_bytes(type, IO::ByteFormat::LittleEndian)
        io.write_bytes(srid.not_nil!, IO::ByteFormat::LittleEndian) if ewkb && top && srid
        case geom
        when Point
          if geom.empty?
            geom.dimensions.times { io.write_bytes(Float64::NAN, IO::ByteFormat::LittleEndian) }
          else
            write_position(io, geom.coordinates)
          end
        when LineString
          write_positions(io, geom.points)
        when Polygon
          io.write_bytes(geom.rings.size.to_u32, IO::ByteFormat::LittleEndian)
          geom.rings.each { |ring| write_positions(io, ring) }
        when Collection
          io.write_bytes(geom.size.to_u32, IO::ByteFormat::LittleEndian)
          geom.each { |child| write(io, child, ewkb, top: false) }
        end
      end

      private def self.write_positions(io : IO, positions : Array(Position)) : Nil
        io.write_bytes(positions.size.to_u32, IO::ByteFormat::LittleEndian)
        positions.each { |pos| write_position(io, pos) }
      end

      private def self.write_position(io : IO, pos : Position) : Nil
        pos.each { |ordinate| io.write_bytes(ordinate, IO::ByteFormat::LittleEndian) }
      end

      # :nodoc:
      class Reader
        getter pos : Int32 = 0

        def initialize(@bytes : Bytes)
          @little = true
        end

        def read_geometry(parent_srid : Int32?) : Geometry
          order = read_byte
          @little = case order
                    when 0 then false
                    when 1 then true
                    else        raise ParseError.new("WKB: bad byte order marker #{order}")
                    end
          type = read_u32
          has_z = type & Z_FLAG != 0
          has_m = type & M_FLAG != 0
          srid = parent_srid
          srid = read_i32 if type & SRID_FLAG != 0
          code = type & 0x0FFFFFFF_u32
          if code >= 1000
            dims = code // 1000
            raise ParseError.new("WKB: unknown type code #{code}") if dims > 3
            has_z ||= dims == 1 || dims == 3
            has_m ||= dims == 2 || dims == 3
            code %= 1000
          end
          srid = nil if srid == 0 && parent_srid.nil?
          dims = 2 + (has_z ? 1 : 0) + (has_m ? 1 : 0)
          case code
          when 1
            pos = read_position(dims)
            pos.all?(&.nan?) ? Point.empty(srid, has_z, has_m) : Point.new(pos, srid: srid, z: has_z, m: has_m)
          when 2 then LineString.new(read_positions(dims), srid: srid, z: has_z, m: has_m)
          when 3
            rings = Array(Array(Position)).new(read_count(4)) { read_positions(dims) }
            Polygon.new(rings, srid: srid, z: has_z, m: has_m)
          when 4 then MultiPoint.new(read_members(Point, srid), srid: srid, z: has_z, m: has_m)
          when 5 then MultiLineString.new(read_members(LineString, srid), srid: srid, z: has_z, m: has_m)
          when 6 then MultiPolygon.new(read_members(Polygon, srid), srid: srid, z: has_z, m: has_m)
          when 7 then GeometryCollection.new(read_members(Geometry, srid), srid: srid, z: has_z, m: has_m)
          else        raise ParseError.new("WKB: unsupported geometry type #{code}")
          end
        end

        private def read_members(klass : T.class, srid : Int32?) : Array(T) forall T
          little = @little
          members = Array(T).new(read_count(9)) do
            member = read_geometry(srid)
            member.as?(T) || raise ParseError.new("WKB: unexpected #{member.geometry_type} member")
          end
          @little = little
          members
        end

        private def read_positions(dims : Int32) : Array(Position)
          Array(Position).new(read_count(dims * 8)) { read_position(dims) }
        end

        private def read_position(dims : Int32) : Position
          Position.new(dims) { read_f64 }
        end

        # Reads an element count and checks that the remaining input can
        # hold that many elements of at least *min_size* bytes each.
        private def read_count(min_size : Int32) : Int32
          count = read_u32
          if count.to_u64 * min_size > (@bytes.size - @pos)
            raise ParseError.new("WKB: element count #{count} exceeds the input size")
          end
          count.to_i32
        end

        private def read_byte : UInt8
          need(1)
          byte = @bytes[@pos]
          @pos += 1
          byte
        end

        private def read_u32 : UInt32
          need(4)
          slice = @bytes[@pos, 4]
          @pos += 4
          @little ? IO::ByteFormat::LittleEndian.decode(UInt32, slice) : IO::ByteFormat::BigEndian.decode(UInt32, slice)
        end

        private def read_i32 : Int32
          read_u32.to_i32!
        end

        private def read_f64 : Float64
          need(8)
          slice = @bytes[@pos, 8]
          @pos += 8
          @little ? IO::ByteFormat::LittleEndian.decode(Float64, slice) : IO::ByteFormat::BigEndian.decode(Float64, slice)
        end

        private def need(count : Int32) : Nil
          raise ParseError.new("WKB: unexpected end of input") if @pos + count > @bytes.size
        end
      end
    end

    # Well-known text writer (ISO dimension keywords: `POINT Z (1 2 3)`).
    module WKT
      def self.write(io : IO, geom : Geometry) : Nil
        io << geom.geometry_type.upcase
        if geom.has_z? || geom.has_m?
          io << ' ' << (geom.has_z? ? "Z" : "") << (geom.has_m? ? "M" : "")
        end
        if geom.empty?
          io << " EMPTY"
          return
        end
        io << ' ' if geom.has_z? || geom.has_m?
        body(io, geom)
      end

      private def self.body(io : IO, geom : Geometry) : Nil
        case geom
        when Point
          io << '('
          position(io, geom.coordinates)
          io << ')'
        when LineString then positions(io, geom.points)
        when Polygon    then rings(io, geom.rings)
        when MultiPoint
          io << '('
          geom.geometries.each_with_index { |point, i| io << ',' if i > 0; io << '('; position(io, point.coordinates); io << ')' }
          io << ')'
        when MultiLineString
          io << '('
          geom.geometries.each_with_index { |line, i| io << ',' if i > 0; positions(io, line.points) }
          io << ')'
        when MultiPolygon
          io << '('
          geom.geometries.each_with_index { |poly, i| io << ',' if i > 0; rings(io, poly.rings) }
          io << ')'
        when GeometryCollection
          io << '('
          geom.geometries.each_with_index { |child, i| io << ',' if i > 0; write(io, child) }
          io << ')'
        end
      end

      private def self.rings(io : IO, rings : Array(Array(Position))) : Nil
        io << '('
        rings.each_with_index { |ring, i| io << ',' if i > 0; positions(io, ring) }
        io << ')'
      end

      private def self.positions(io : IO, list : Array(Position)) : Nil
        io << '('
        list.each_with_index { |pos, i| io << ',' if i > 0; position(io, pos) }
        io << ')'
      end

      private def self.position(io : IO, pos : Position) : Nil
        pos.each_with_index do |ordinate, i|
          io << ' ' if i > 0
          number(io, ordinate)
        end
      end

      # :nodoc:
      def self.number(io : IO, value : Float64) : Nil
        if value.finite? && value == value.trunc && value.abs < 1e15
          io << value.to_i64
        else
          io << value
        end
      end
    end
  end
end
