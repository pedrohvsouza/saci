require "mime"

module Saci
  # Content types by file extension for files Saci serves (static files and
  # `send_file`). Extends Crystal's `MIME` registry; `register` adds or
  # overrides one for the app.
  #
  # ```
  # Saci::MimeTypes.register(".fgb", "application/vnd.flatgeobuf")
  # ```
  module MimeTypes
    DEFAULTS = {
      ".geojson" => "application/geo+json",
      ".mvt"     => "application/vnd.mapbox-vector-tile",
      ".pmtiles" => "application/vnd.pmtiles",
    }

    @@types : Hash(String, String)? = nil

    private def self.custom_types : Hash(String, String)
      @@types ||= DEFAULTS.dup
    end

    def self.register(extension : String, type : String) : Nil
      raise ArgumentError.new("Extension does not start with a dot: #{extension.inspect}") unless extension.starts_with?('.')
      custom_types[extension.downcase] = type
    end

    def self.from_extension?(extension : String) : String?
      lower = extension.downcase
      if types = @@types
        return types[lower] if types.has_key?(lower)
      else
        case lower
        when ".geojson" then return "application/geo+json"
        when ".mvt"     then return "application/vnd.mapbox-vector-tile"
        when ".pmtiles" then return "application/vnd.pmtiles"
        end
      end
      MIME.from_extension?(extension)
    end

    def self.from_filename(filename : String | Path, default : String = "application/octet-stream") : String
      extension = File.extname(filename.to_s)
      return default if extension.empty?
      from_extension?(extension) || default
    end
  end
end
