require "spec"
require "http/client"
require "file_utils"
require "../src/saci"

MIME_SPEC_ROOT = File.join(Dir.tempdir, "saci-mime-spec-#{Random::Secure.hex(4)}")
Dir.mkdir_p(File.join(MIME_SPEC_ROOT, "tiles"))
File.write(File.join(MIME_SPEC_ROOT, "city.geojson"), %({"type":"FeatureCollection","features":[]}))
File.write(File.join(MIME_SPEC_ROOT, "tiles", "0.mvt"), "tile")
File.write(File.join(MIME_SPEC_ROOT, "tiles", "city.pmtiles"), "PMTiles")
File.write(File.join(MIME_SPEC_ROOT, "tiles", "city-#{"a" * 64}.pmtiles"), "PMTiles")
File.write(File.join(MIME_SPEC_ROOT, "tiles", "roads-1a2b3c4d.pmtiles"), "PMTiles")

def mime_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get("/missing") { |ctx, _params| ctx.response.status_code = 404 }
  end
end

def mime_config : Saci::Configuration
  config = Saci::Configuration.new
  config.public_file_server.enabled = true
  config.public_file_server.root = MIME_SPEC_ROOT
  config.public_file_server.cache_control = "public, max-age=60"
  config
end

describe Saci::MimeTypes do
  it "knows map data types and falls back to Crystal's registry" do
    Saci::MimeTypes.from_filename("a.geojson").should eq("application/geo+json")
    Saci::MimeTypes.from_filename("a.MVT").should eq("application/vnd.mapbox-vector-tile")
    Saci::MimeTypes.from_filename("a.pmtiles").should eq("application/vnd.pmtiles")
    Saci::MimeTypes.from_filename("a.css").should contain("text/css")
    Saci::MimeTypes.from_filename("a.unknownext").should eq("application/octet-stream")
    Saci::MimeTypes.from_filename("noext", "text/plain").should eq("text/plain")
  end

  it "registers app types" do
    Saci::MimeTypes.register(".fgb", "application/vnd.flatgeobuf")
    Saci::MimeTypes.from_filename("roads.fgb").should eq("application/vnd.flatgeobuf")
    expect_raises(ArgumentError) { Saci::MimeTypes.register("fgb", "x/y") }
  end
end

describe "map data serving" do
  it "serves map files with their content types" do
    Saci::TestSession.serve(mime_router, config: mime_config) do |app|
      app.get("/city.geojson").headers["Content-Type"].should eq("application/geo+json")
      app.get("/tiles/0.mvt").headers["Content-Type"].should eq("application/vnd.mapbox-vector-tile")
      app.get("/tiles/city.pmtiles").headers["Content-Type"].should eq("application/vnd.pmtiles")
    end
  end

  it "compresses GeoJSON and vector tiles by default" do
    settings = Saci::Middleware::Compression::Settings.new
    settings.content_types.should contain("application/geo+json")
    settings.content_types.should contain("application/vnd.mapbox-vector-tile")
  end

  it "caches fingerprinted files as immutable, with a configurable pattern" do
    Saci::TestSession.serve(mime_router, config: mime_config) do |app|
      app.get("/tiles/city-#{"a" * 64}.pmtiles").headers["Cache-Control"].should eq("public, max-age=31536000, immutable")
      app.get("/tiles/city.pmtiles").headers["Cache-Control"].should eq("public, max-age=60")
      app.get("/tiles/roads-1a2b3c4d.pmtiles").headers["Cache-Control"].should eq("public, max-age=60")
    end

    config = mime_config
    config.public_file_server.digest_pattern = /-[0-9a-f]{8,}\.pmtiles\z/
    Saci::TestSession.serve(mime_router, config: config) do |app|
      app.get("/tiles/roads-1a2b3c4d.pmtiles").headers["Cache-Control"].should eq("public, max-age=31536000, immutable")
      app.get("/tiles/city.pmtiles").headers["Cache-Control"].should eq("public, max-age=60")
    end
  end
end
