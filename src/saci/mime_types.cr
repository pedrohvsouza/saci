require "mime"

module Saci
  # Content types by file extension for files Saci serves (static files and
  # `send_file`). Extends Crystal's `MIME` registry with types it lacks;
  # `register` adds or overrides one for the app.
  #
  # ```
  # Saci::MimeTypes.register(".fgb", "application/vnd.flatgeobuf")
  # Saci::MimeTypes.from_filename("city.pmtiles") # => "application/vnd.pmtiles"
  # ```
  module MimeTypes
    DEFAULTS = {
      ".geojson" => "application/geo+json",
      ".mvt"     => "application/vnd.mapbox-vector-tile",
      ".pmtiles" => "application/vnd.pmtiles",
    }

    @@types : Hash(String, String) = DEFAULTS.dup

    def self.register(extension : String, type : String) : Nil
      raise ArgumentError.new("Extension does not start with a dot: #{extension.inspect}") unless extension.starts_with?('.')
      @@types[extension.downcase] = type
    end

    def self.from_extension?(extension : String) : String?
      @@types[extension.downcase]? || MIME.from_extension?(extension)
    end

    def self.from_filename(filename : String | Path, default : String = "application/octet-stream") : String
      extension = File.extname(filename.to_s)
      return default if extension.empty?
      from_extension?(extension) || default
    end
  end
end
