module Saci
  module Geo
    # Model column converters for `column geom : Saci::Geo::Geometry` (or a
    # concrete class such as `Saci::Geo::Point`). PostgreSQL receives hex
    # EWKB, which both `geometry` and `geography` columns parse, and returns
    # EWKB. Other adapters store EWKB in a BLOB, without spatial functions.
    # Column converters for geometry columns. Non-generic so requiring
    # `saci/geo` does not instantiate `Record::Type(T)` for every geometry
    # type unless a model actually uses one.
    module ColumnTypes
      abstract class Base < Saci::Record::TypeBase
        abstract def matches?(geom : Geometry) : Bool

        def db_type(adapter : Saci::Record::Adapter) : String
          Geo.column_db_type(adapter)
        end

        def to_db(value : Geometry, adapter : Saci::Record::Adapter) : Saci::Record::Value
          adapter == :postgres ? value.to_ewkb_hex : value.to_ewkb
        end

        def from_db(raw : Saci::Record::Value) : Geometry?
          geom = Geo.cast(raw)
          geom && matches?(geom) ? geom : nil
        end

        def read(rs : DB::ResultSet, adapter : Saci::Record::Adapter) : Geometry?
          raw = Saci::Record.read_generic(rs)
          raw.nil? ? nil : from_db(raw)
        end

        def read_value(rs : DB::ResultSet, adapter : Saci::Record::Adapter) : Saci::Record::Value
          value = read(rs, adapter)
          value.nil? ? nil : to_db(value, adapter)
        end

        def cast_value(raw : Saci::Record::Value, adapter : Saci::Record::Adapter = :sqlite) : Saci::Record::Value
          value = raw.nil? ? nil : from_db(raw)
          value.nil? ? nil : to_db(value, adapter)
        end

        def to_db_value(value : Object, adapter : Saci::Record::Adapter) : Saci::Record::Value
          if value.is_a?(Geometry)
            to_db(value, adapter)
          else
            raise ArgumentError.new("Cannot encode #{value.inspect} (#{value.class}) as Saci::Geo::Geometry")
          end
        end

        def accepts?(value : Object) : Bool
          value.is_a?(Geometry)
        end

        def from_db_value(raw : Saci::Record::Value)
          from_db(raw)
        end

        def json_for(value : Object) : JSON::Any
          if value.is_a?(Geometry)
            as_json(value)
          else
            JSON::Any.new(value.to_s)
          end
        end

        def as_json(value : Geometry) : JSON::Any
          value.as_geojson
        end
      end

      {% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
        class {{klass.id}}Type < Base
          def matches?(geom : Geometry) : Bool
            {% if klass == "Geometry" %}
              true
            {% else %}
              geom.is_a?(Saci::Geo::{{klass.id}})
            {% end %}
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
      parse?(value)
    end
  end
end

module Saci::Record
  def self.ensure_geo_column_type(name : String) : Nil
    {% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
      unless registered_type?(Saci::Geo::{{klass.id}}.name)
        register_builtin_type(Saci::Geo::{{klass.id}}.name, Saci::Geo::ColumnTypes::{{klass.id}}Type.new)
      end
    {% end %}
  end

  {% for klass in %w(Geometry Point LineString Polygon MultiPoint MultiLineString MultiPolygon GeometryCollection) %}
    def self.type_for(klass : Saci::Geo::{{klass.id}}.class) : Saci::Geo::ColumnTypes::{{klass.id}}Type
      ensure_geo_column_type(klass.name)
      type = registered_type?(klass.name) || raise ArgumentError.new(
        "No column type registered for #{klass}; call Saci::Record.register_type(#{klass}, ...) at boot")
      type.as(Saci::Geo::ColumnTypes::{{klass.id}}Type)
    end

    def self.cast_custom(klass : Saci::Geo::{{klass.id}}.class, value : Value) : Saci::Geo::{{klass.id}}?
      return nil if value.nil?
      converted = type_for(klass).from_db(value)
      converted.is_a?(Saci::Geo::{{klass.id}}) ? converted : nil
    end

    def self.encode_custom(klass : Saci::Geo::{{klass.id}}.class, value : Saci::Geo::{{klass.id}}?, adapter : Adapter) : Value
      return nil if value.nil?
      type_for(klass).to_db(value, adapter)
    end
  {% end %}
end
