module Saci
  module Geo
    # Model column converters for `column geom : Saci::Geo::Geometry` (or a
    # concrete class such as `Saci::Geo::Point`). PostgreSQL receives hex
    # EWKB, which both `geometry` and `geography` columns parse, and returns
    # EWKB. Other adapters store EWKB in a BLOB, without spatial functions.
    module ColumnTypes
      {% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
        class {{klass.id}}Type < Saci::Record::Type(Saci::Geo::{{klass.id}})
          def db_type(adapter : Saci::Record::Adapter) : String
            Geo.column_db_type(adapter)
          end

          def to_db(value : Saci::Geo::{{klass.id}}, adapter : Saci::Record::Adapter) : Saci::Record::Value
            adapter == :postgres ? value.to_ewkb_hex : value.to_ewkb
          end

          def from_db(raw : Saci::Record::Value) : Saci::Geo::{{klass.id}}?
            Geo.cast(raw).try(&.as?(Saci::Geo::{{klass.id}}))
          end

          def as_json(value : Saci::Geo::{{klass.id}}) : JSON::Any
            value.as_geojson
          end
        end
      {% end %}
    end

    # Storage type of a geometry attribute when a migration asks for it by
    # logical type.
    def self.column_db_type(adapter : Saci::Record::Adapter) : String
      case adapter
      when :postgres then "geometry"
      when :mysql    then "LONGBLOB"
      else                "BLOB"
      end
    end

    # :nodoc:
    def self.require_postgres!(adapter : Saci::Record::Adapter, helper : String) : Nil
      return if adapter == :postgres
      raise ArgumentError.new("#{helper} needs PostgreSQL with PostGIS (the database is #{adapter})")
    end

    # Decodes a stored or user-supplied value: EWKB/WKB bytes, hex EWKB
    # (optionally `\x`-prefixed) or a GeoJSON string. Nil when it cannot.
    def self.parse?(raw : Saci::Record::Value) : Geometry?
      case raw
      when Bytes
        WKB.decode(raw)
      when String
        text = raw.strip
        return nil if text.empty?
        text.starts_with?('{') ? GeoJSON.parse_geometry(text) : WKB.decode_hex(text)
      else
        nil
      end
    rescue ParseError
      nil
    end

    # The geometry held by an attribute value (`record.__saci_get_attr`,
    # `read_attribute`), whatever geometry class the column declares.
    def self.cast(value : Saci::Record::Value) : Geometry?
      return parse?(value) unless value.is_a?(Saci::Record::CustomValue)
      {% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
        return value.value if value.is_a?(Saci::Record::TypedValue(Saci::Geo::{{klass.id}}))
      {% end %}
      nil
    end
  end
end

{% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
  Saci::Record.register_type(Saci::Geo::{{klass.id}}, Saci::Geo::ColumnTypes::{{klass.id}}Type.new)
{% end %}
